require "digest"

class CArray
  module JIT

    # Emits C for a typed kernel body.
    #
    # The output is meant to be read: real indentation, the same variable
    # names the block used, and casts only where a type actually changes.
    # `CARRAY_JIT_DUMP=1` prints it.
    #
    # Every kernel has the same C signature, so one function shape serves
    # all of them; the per-kernel detail is unpacked into named locals
    # at the top of the body, where it also reads better.
    class CGenerator

      STORAGE_C_TYPES = {
        "float64" => "double",
        "float32" => "float",
        "int64"   => "int64_t",
        "int32"   => "int32_t",
        "int16"   => "int16_t",
        "int8"    => "int8_t",
        "uint64"  => "uint64_t",
        "uint32"  => "uint32_t",
        "uint16"  => "uint16_t",
        "uint8"   => "uint8_t",
        "boolean" => "uint8_t",
        # C99 lays a complex out as two reals in order, which is what CArray
        # stores, so a cell is read in place rather than assembled.
        "cmplx64"  => "float _Complex",
        "cmplx128" => "double _Complex",
      }.freeze

      COMPUTATION_C_TYPES = {
        :double  => "double",
        :float   => "float",
        :int64   => "int64_t",
        :uint64  => "uint64_t",
        :complex => "double _Complex",
        :float_complex => "float _Complex",
        :boolean => "int",
      }.freeze

      # How far each numeric type has to be widened to reach another, taken
      # from the order they widen in.  Only widening is ever emitted: nothing
      # narrows a complex back to a real without the block having asked for
      # it by name.
      NUMERIC_RANK =
        TypeAssignment::NUMERIC_TYPES.each_with_index.to_h.freeze

      FUNCTION_NAME = "carray_jit_kernel"

      # The frame's own entry point.  Same signature, same statements, and
      # the reads carry the border rule; the caller walks it over the boxes
      # the interior left, so nothing here has to know which cell is which.
      BORDER_NAME = "carray_jit_border"

      # `functions` carries the address of each C function the block called,
      # beside the captured scalars: the kernel is not linked against them, so
      # a compiled kernel does not depend on where they came from.
      # `functions` carries the address of each C function the block called and
      # `data` the address of each array it handed to one whole.  Both sit
      # beside the captured scalars for the same reason: they do not vary with
      # the cell, and the kernel is not linked against either.
      SIGNATURE =
        "(char **pointers, int64_t *strides, int64_t *bounds, " \
        "double *reals, int64_t *integers, void **functions, void **data, " \
        "char **mask_pointers, int64_t *mask_strides, int32_t *error)".freeze

      # Names an index may not take, because the C it becomes is written with
      # them: the kernel's own parameters above, and the words C keeps for
      # itself.  A name from either list compiles to something else or to
      # nothing, and the compiler's complaint is about a source the block's
      # author did not write.
      RESERVED_NAMES =
        (SIGNATURE.scan(/\*?(\w+)[,)]/).flatten +
         %w[auto break case char const continue default do double else enum
            extern float for goto if inline int long register restrict return
            short signed sizeof static struct switch typedef union unsigned
            void volatile while]).map(&:to_sym).freeze

      ARGUMENTS =
        "pointers, strides, bounds, reals, integers, functions, data, " \
        "mask_pointers, mask_strides, error".freeze

      # Higher binds tighter.  Used to parenthesize only where C would
      # otherwise regroup the expression.
      # C's precedence, not Ruby's: the tree comes from Prism, and what this
      # table decides is where the parentheses go on the way out.
      PRECEDENCE = {
        :*    => 80, :/ => 80,
        :+    => 70, :- => 70,
        :<<   => 65, :>> => 65,
        :<    => 60, :<= => 60, :> => 60, :>= => 60,
        :==   => 55, :!= => 55,
        :&    => 52,
        :^    => 50,
        :|    => 48,
        :"&&" => 40,
        :"||" => 35,
      }.freeze

      LEAF_PRECEDENCE  = 100
      UNARY_PRECEDENCE = 90

      # cmplx64's helpers are the same helpers in the narrower width, so they
      # are written once and spelled twice rather than kept in step by hand.
      # The substitution is textual and the order matters -- `double _Complex`
      # before `double` -- which is why it is a list and not a hash.
      NARROW_COMPLEX_SPELLING = [
        ["double _Complex", "float _Complex"],
        ["carray_jit_", "carray_jit_f_"],
        ["creal", "crealf"], ["cimag", "cimagf"],
        ["CMPLX(", "CMPLXF("], ["fabs(", "fabsf("],
        ["double", "float"], ["1.0", "1.0f"], ["0.0", "0.0f"],
      ].freeze

      def self.narrowed_complex_helper (text)
        NARROW_COMPLEX_SPELLING.reduce(text) { |source, (wide, narrow)|
          source.gsub(wide, narrow)
        }
      end

      # The complex operations Ruby does not compute the way C's operators
      # would.  Only the ones a kernel actually uses are emitted, and the
      # reason each exists is at emit_complex_binary.
      COMPLEX_HELPERS = {
        "complex_finite" => <<~C,
          /* Complex#finite? is both parts finite, which is what Ruby asks
             and is not what isfinite of a complex would mean. */
          static inline int
          carray_jit_complex_finite (double _Complex z)
          {
            return isfinite(creal(z)) && isfinite(cimag(z));
          }
        C
        "complex_add_real" => <<~C,
          /* Ruby leaves the imaginary part of `z + x` exactly as it was,
             rather than adding the real operand's zero to it. */
          static inline double _Complex
          carray_jit_complex_add_real (double _Complex z, double x)
          {
            return CMPLX(creal(z) + x, cimag(z));
          }
        C
        "real_add_complex" => <<~C,
          /* And the same the other way round: `x + z` leaves it alone too. */
          static inline double _Complex
          carray_jit_real_add_complex (double x, double _Complex z)
          {
            return CMPLX(x + creal(z), cimag(z));
          }
        C
        "complex_add_imaginary" => <<~C,
          /* `z + 2i` adds to one part and leaves the other, for the same
             reason: the literal's real part is an exact zero. */
          static inline double _Complex
          carray_jit_complex_add_imaginary (double _Complex z, double y)
          {
            return CMPLX(creal(z), cimag(z) + y);
          }
        C
        "imaginary_add_complex" => <<~C,
          static inline double _Complex
          carray_jit_imaginary_add_complex (double y, double _Complex z)
          {
            return CMPLX(creal(z), y + cimag(z));
          }
        C
        "safe_multiply" => <<~C,
          /* complex.c's safe_mul, which every part of a Ruby complex product
             goes through: a zero against a number that is not a zero or a
             NaN meets only that number's sign, so a zero times an infinity is
             a signed zero rather than C's NaN.  C's own complex `*` recovers
             from infinities by Annex G's rules instead, which are not these. */
          static inline double
          carray_jit_safe_multiply (double a, double b)
          {
            if ( a != 0 && b == 0 && ! isnan(a) ) a = signbit(a) ? -1.0 : 1.0;
            else if ( b != 0 && a == 0 && ! isnan(b) ) b = signbit(b) ? -1.0 : 1.0;
            return a * b;
          }
        C
        "complex_multiply" => <<~C,
          /* Ruby's `a * b` for two Complex numbers, part by part in
             complex.c's order: comp_mul.  safe_mul differs from a plain
             product only for a zero against an infinity, which a plain
             product answers NaN -- so the plain parts are the answer unless
             one of them is a NaN, and only then is it worked out again the
             safe way.  C's own `*` takes the same shape, and costs the same. */
          static inline double _Complex
          carray_jit_complex_multiply (double _Complex a, double _Complex b)
          {
            double are = creal(a), aim = cimag(a);
            double bre = creal(b), bim = cimag(b);
            double re = are * bre - aim * bim, im = are * bim + aim * bre;
            if ( isnan(re) || isnan(im) ) {
              re = carray_jit_safe_multiply(are, bre) - carray_jit_safe_multiply(aim, bim);
              im = carray_jit_safe_multiply(are, bim) + carray_jit_safe_multiply(aim, bre);
            }
            return CMPLX(re, im);
          }
        C
        "real_multiply_complex" => <<~C,
          /* `x * z` coerces x to a Complex whose imaginary part is an exact
             zero, and multiplies in full.  That zero meets safe_mul as any
             zero does, so it is written as 0.0 here and gives the same parts;
             only an addition treats an exact zero differently, and here the
             zeros are multiplied first. */
          static inline double _Complex
          carray_jit_real_multiply_complex (double x, double _Complex b)
          {
            double bre = creal(b), bim = cimag(b);
            double re = x * bre - 0.0 * bim, im = x * bim + 0.0 * bre;
            if ( isnan(re) || isnan(im) ) {
              re = carray_jit_safe_multiply(x, bre) - carray_jit_safe_multiply(0.0, bim);
              im = carray_jit_safe_multiply(x, bim) + carray_jit_safe_multiply(0.0, bre);
            }
            return CMPLX(re, im);
          }
        C
        "complex_mul_real" => <<~C,
          /* `z * x` scales each part, with no safe_mul: Ruby's Complex#*
             takes a real operand apart and multiplies each part by it. */
          static inline double _Complex
          carray_jit_complex_mul_real (double _Complex z, double x)
          {
            return CMPLX(creal(z) * x, cimag(z) * x);
          }
        C
        "complex_div_real" => <<~C,
          static inline double _Complex
          carray_jit_complex_div_real (double _Complex z, double x)
          {
            return CMPLX(creal(z) / x, cimag(z) / x);
          }
        C
        "complex_divide" => <<~C,
          /* Ruby divides one Complex by another with Smith's method, and so
             does this -- in the order complex.c writes it, because the last
             bit of the answer depends on that order and the C library's own
             __divdc3 arrives at a different one. */
          static inline double _Complex
          carray_jit_complex_divide (double _Complex a, double _Complex b)
          {
            double are = creal(a), aim = cimag(a);
            double bre = creal(b), bim = cimag(b);
            double r, n;
            if ( fabs(bre) > fabs(bim) ) {
              r = bim / bre;
              n = bre * (1.0 + r * r);
              return CMPLX((are + aim * r) / n, (aim - are * r) / n);
            }
            r = bre / bim;
            n = bim * (1.0 + r * r);
            return CMPLX((are * r + aim) / n, (aim * r - are) / n);
          }
        C
        "real_divide_complex" => <<~C,
          /* The same method for a real numerator, which Ruby coerces to a
             Complex whose imaginary part is an exact Integer zero.  That
             zero multiplies like a float -- `0 * r` carries r's sign -- but
             adds like an exact one, which f_add returns the other operand
             for.  So `+ 0.0 * r` appears on one branch and not on the other,
             and the signs of the zeros in the answer depend on it. */
          static inline double _Complex
          carray_jit_real_divide_complex (double a, double _Complex b)
          {
            double bre = creal(b), bim = cimag(b);
            double r, n;
            if ( fabs(bre) > fabs(bim) ) {
              r = bim / bre;
              n = bre * (1.0 + r * r);
              return CMPLX((a + 0.0 * r) / n, (0.0 - a * r) / n);
            }
            r = bre / bim;
            n = bim * (1.0 + r * r);
            return CMPLX(a * r / n, (0.0 * r - a) / n);
          }
        C
      }.freeze

      # What an accumulator starts from, per computation type.  A complex sum
      # starts from a complex zero: CMPLX carries the sign of both zeros,
      # which a plain 0.0 widened to complex would not.
      ZEROES = {
        :int64   => "INT64_C(0)",
        :float   => "0.0f",
        :uint64  => "UINT64_C(0)",
        :double  => "0.0",
        :complex => "CMPLX(0.0, 0.0)",
        :float_complex => "CMPLXF(0.0f, 0.0f)",
      }.freeze

      # What a product accumulator starts from, for the same reason.
      ONES = {
        :int64   => "INT64_C(1)",
        :float   => "1.0f",
        :uint64  => "UINT64_C(1)",
        :double  => "1.0",
        :complex => "CMPLX(1.0, 0.0)",
        :float_complex => "CMPLXF(1.0f, 0.0f)",
      }.freeze

      # How many partial accumulators a licensed reduction runs.  A serial
      # accumulator is one dependent chain of additions and waits out the
      # latency of each; eight of them fill it.  Measured over row sums and a
      # matrix multiply, eight is where the gain stops growing.
      #
      # The number is here, and the order it implies is written into the C,
      # rather than left to the compiler's unroller: this gem compiles on the
      # machine it runs on, so a schedule chosen by the compiler would vary
      # with the machine and with nothing in the source saying so.
      PARTIAL_ACCUMULATORS = 8

      BORDER_RULES = [:zero, :clamp, :wrap].freeze

      def initialize (analyzer, storage_types, scalar_types, c_functions: {},
                      randoms: {},
                      masked: false, reassociate: false, vector_math: false,
                      steps: nil, origin: nil, block_source: nil, border: nil,
                      scalar_parameters: [])
        @masked = masked
        # What a window read gets where it falls off the array.  Nil for every
        # kernel but a stencil's, and for a stencil whose border is the frame
        # rather than a rule -- `:mask` and `:skip` are cells the loop never
        # reaches, and a cell not reached needs no C.
        @border = border
        # True while the border body is being emitted, which is the same
        # statements as the interior with the rule woven into the reads.
        @bordering = false
        @reassociate = reassociate
        # Whether the math.h functions are declared with their vector forms,
        # which lets a loop that calls one be vectorised -- see VectorMath.
        # The other half of `fastmath`, beside the split accumulator above.
        @vector_math = vector_math
        @steps = steps || Array.new(analyzer.rank, 1)
        @analyzer = analyzer
        @storage_types = storage_types
        @scalar_types = scalar_types
        @arrays = analyzer.arrays_used.sort
        # Arrays no longer share a rank, so each one's strides start where the
        # previous one's left off.
        @stride_offsets = {}
        position = 0
        @arrays.each do |array|
          @stride_offsets[array] = position
          position += analyzer.array_ranks.fetch(array, analyzer.rank)
        end
        @array_ranks = analyzer.array_ranks
        # A compiled function's scalars are the parameters of its own C
        # signature: they arrive by the ABI, in whatever type the declaration
        # named, so no buffer carries them and they take no bus.  Set aside
        # here, which leaves the check below about captures -- what it was
        # always about.
        carried_names = analyzer.scalar_names - scalar_parameters
        @reals = carried_names.select { |name| scalar_types[name] == :double }.sort
        @integers = carried_names.select { |name| scalar_types[name] == :int64 }.sort
        # A captured Complex rides in the reals buffer as its two parts, so
        # that the kernel signature stays the one shape every kernel has.
        @complexes = carried_names.select { |name| scalar_types[name] == :complex }.sort
        # And a captured uint64 rides in the integers buffer, which is the
        # same eight bytes read the other way: the caller packs the value's
        # bits and the kernel casts the slot back, so nothing is lost and the
        # signature keeps its three buffers.  Behind the signed ones, in the
        # order the caller packs them.
        @unsigned_integers =
          carried_names.select { |name| scalar_types[name] == :uint64 }.sort
        # A captured Integer that rides as int64 but meets a uint64, where it
        # takes that width.  A negative one has none to take; the caller
        # refuses it, as CArray refuses the same operand (see Kernel).
        @unsigned_captures = []
        # Three buffers and no fourth: a capture whose type rides in none of
        # them would be packed into nothing and read as whatever the slot
        # held, so it is caught here rather than at the cell it computes
        # wrongly.
        carried = @reals.size + @integers.size + @complexes.size +
                  @unsigned_integers.size
        unless carried == carried_names.size
          missing = carried_names - @reals - @integers - @complexes -
                    @unsigned_integers
          raise Error,
                "captured #{missing.join(", ")} travel in none of the kernel's " \
                "scalar buffers; a computation type was added without a " \
                "way to hand a value of it to the C"
        end
        # Only the ones the block actually called, in a fixed order, because
        # the caller packs the addresses into `functions` by this order.
        @c_functions = analyzer.c_function_names.sort.to_h { |name| [name, c_functions.fetch(name)] }
        # The generators the block drew from, by the name it drew through.
        # Unlike a C function, one takes no slot in any buffer: its C is
        # pasted and its state is an address array, so what is kept here is
        # only which generator each name is -- the kind, to paste, and the
        # symbol to call.
        @randoms = analyzer.random_names.to_h { |name| [name, randoms.fetch(name)] }
        # A function written here is pasted into this kernel and called by its
        # symbol; a borrowed one arrives as an address.  Only the second kind
        # takes a slot in `functions`, so it is that hash the caller packs by.
        pasted, addressed = @c_functions.partition { |_, function| function.pasted? }
        @pasted_functions = pasted.to_h
        @address_functions = addressed.to_h
        # Arrays handed to a C function whole, in a fixed order, because the
        # caller packs their addresses into `data` by this order.
        @address_arrays = analyzer.address_arrays.sort
        @address_parameters = analyzer.address_parameters
        @rank = analyzer.rank
        # Every axis some array is read at a computed index.  Each needs its
        # extent inside the kernel, to check the index against as it is
        # reached; they ride in after the captured integers.
        @extent_slots = @arrays.flat_map { |array|
          axes = analyzer.dynamic_axes(array)
          # A border rule is applied against the extent, so a windowed array
          # needs every one of its axes here -- the same slots a computed
          # subscript already rides in, asked for by a different question.
          if @border && analyzer.windows.include?(array)
            axes |= (0...array_rank_of(analyzer, array)).to_a
          end
          axes.sort.map { |axis| [array, axis] }
        }
        @uses_index_check = false
        @body_reports = false
        @uses_clamp = false
        @uses_wrap = false
        @uses_real_arg = false
        @uses_real_power_complex = false
        @clamp_types = []
        @store_types = []
        @gamma_types = []
        @complex_helpers = []
        @uses_floor_divide = false
        @uses_floor_modulo = false
        @uses_shift = false
        @uses_integer_power = false
        @uses_integer_abs = false
        @uses_whole_number = false
        @uses_unsigned_divide = false
        @uses_unsigned_modulo = false
        @uses_unsigned_power = false
        @uses_floor_modulo_float = false
        @contiguous = false
        @in_function = false
        @uses_error_flag = false
        @error_parameter = false
        @masked_flag = nil
        @carried_masks = []
        # What `raise` in the block said, by the code a cell writes into the
        # error slot to say which one it was -- and what the bodies pasted in
        # here can say, since their codes come back through the same slot and
        # this kernel is what answers for them.  The codes agree because they
        # are taken from the messages, not counted off.
        @raise_messages = {}
        pasted_closure.each do |function|
          (function.raise_messages || {}).each do |code, message|
            register_raise(code, message)
          end
        end
        # The intrinsic helpers the body asked for, as [name, storage, cells]
        # -- a list used as a set, the way @clamp_types is.  A pasted body's
        # are merged into it by #preamble.
        @intrinsic_needs = []
        # Whether some body pasted into this file clears an array of its own.
        @pasted_clears_a_local_array = false
        @position_temporaries = {}.compare_by_identity
        # The positions a write is being guarded by, by axis, while its body
        # is emitted.
        @guarded_axes = {}.compare_by_identity
        @origin = origin
        @block_source = block_source
        refuse_generated_indices
      end

      attr_reader :arrays, :reals, :integers, :complexes, :unsigned_integers,
                  :unsigned_captures,
                  :masked, :extent_slots,
                  :c_functions, :pasted_functions, :address_functions,
                  :address_arrays, :address_parameters,
                  # The messages `raise` in the block gave, by the code a cell
                  # writes into the error slot to say which one it was.
                  :raise_messages

      # Whether the compiled function reports through the flag, so the caller
      # knows whether to look the symbol up.
      def uses_error_flag?
        @uses_error_flag
      end

      # Whether some array the body made is one of the zeroed spellings, which
      # is what `<string.h>` is included for.  A pasted function's body is
      # emitted into this file too, and when a function body may make one of
      # its own this has to ask the pasted ones as well.
      def clears_a_local_array?
        @analyzer.clears_a_local_array? || @pasted_clears_a_local_array
      end

      def generate
        strided = build_body(false)
        contiguous = build_body(true)
        # The frame is walked strided, whatever the operands are: it is a
        # handful of boxes cut out of the array, and the innermost of them is
        # not the run of cells the contiguous path is for.
        border = @border ? bordered_body : nil
        preamble +
          "static void\ncarray_jit_strided #{SIGNATURE}\n" + strided + "\n" +
          "static void\ncarray_jit_contiguous #{SIGNATURE}\n" + contiguous + "\n" +
          dispatcher +
          (border ? "\nvoid\n#{BORDER_NAME} #{SIGNATURE}\n" + border : "")
      end

      # The same tree a third time.  `generate` already emits it twice, for
      # the contiguous and strided ways of reaching a cell; the border is the
      # third way, and differs only in what a read that falls off the array
      # gives.  Nothing about the loop changes -- the caller says which cells.
      def bordered_body
        @bordering = true
        build_body(false)
      ensure
        @bordering = false
      end

      # A scalar C function: no buffers, no loop, no dispatcher.  The body is
      # the same statements the kernel path emits -- what differs is only what
      # surrounds them, which is why the expression emitter below is shared
      # rather than written twice.
      # `error_parameter` generates the form a kernel pastes: the flag arrives
      # as a trailing `int32_t *` rather than standing in the file, so the body
      # reports into whatever the caller is watching.  The standalone object
      # keeps the other form -- it is what `CFunction#call` reads, and what a
      # library handed the address calls without knowing about any of this.
      def generate_function (name, parameter_names, parameter_c_types,
                             return_c_type, return_type, error_parameter: false)
        # Standing alone, a body that turns out to be able to fail is lent
        # under a wrapper (see #lending_wrapper), and the body itself goes
        # under a name of its own.  Whether it can fail is known only once it
        # has been emitted, so a recursive call is written to that name from
        # the start and put back to `name` below where no wrapper came.
        body_symbol = "#{name}#{BODY_SUFFIX}"
        @own_symbol = error_parameter ? name : body_symbol
        @in_function = true
        @error_parameter = error_parameter
        @body_reports = false
        @contiguous = true
        @temporary_count = 0
        @carried_masks = []
        statements = @analyzer.body.statements
        # A `void` body has no last expression to return: every statement in
        # it is a statement, and what it did is where its pointers pointed.
        @returns_nothing = return_type.nil?
        held = @returns_nothing ? statements : statements[0..-2]
        lines = held.map { |statement| emit_statement(statement, "  ") }.join
        lines = local_declarations(@analyzer.body, "  ") + lines
        value = @returns_nothing ? nil : emit(statements.last, return_type)
        parameter_names = parameter_names.map { |parameter| parameter_c_name(parameter) }
        parameters = parameter_names.zip(parameter_c_types)
                       .map { |parameter, type| type.declare(parameter) }
        # Passed whether or not the body turned out to use it, so that a
        # recursive call emitted before the first division still passes the
        # same argument list the definition ends up declaring.
        parameters << "int32_t *#{ERROR_FLAG}" if error_parameter
        parameters = ["void"] if parameters.empty?
        wrapped = @uses_error_flag && !error_parameter
        unless wrapped || error_parameter
          lines = lines.gsub("#{body_symbol}(", "#{name}(")
          value = value&.gsub("#{body_symbol}(", "#{name}(")
        end
        flag = if wrapped
                 error_flag_declaration + error_hook_declaration +
                   error_standin_declaration + error_state_accessor(name)
               else
                 ""
               end
        # Kept apart from the file it is compiled in: the definition alone is
        # what a kernel pastes into its own translation unit, where the
        # includes are already written and the helpers are shared.
        opening = "#{return_c_type}\n#{name} (#{parameters.join(', ')})\n{\n"
        body = lines + (@returns_nothing ? "}\n" : "  return #{value};\n}\n")
        @function_definition = opening + body
        return preamble + flag + opening + body unless wrapped
        preamble + flag +
          "static #{return_c_type}\n#{body_symbol} (#{parameters.join(', ')})\n{\n" +
          standing_gate + body + "\n" +
          lending_wrapper(name, body_symbol, parameter_names, parameters,
                          return_c_type)
      end

      # What the body is defined under when a wrapper is lent in its place.
      # Static, so the object still exports one function.
      BODY_SUFFIX = "_body".freeze

      # The hook `CFunction#on_error` sets: a C function of one `void *`,
      # and the pointer it is handed.  Beside the flag, and only where the
      # flag is, since a body that cannot fail has nothing to call it for.
      ERROR_HOOK = "carray_jit_on_error".freeze
      ERROR_HOOK_DATA = "carray_jit_on_error_data".freeze

      def error_hook_declaration
        "/* Called once, by the call whose body put the flag up -- so a\n" \
        "   library that goes on calling can be told to stop (NLopt's\n" \
        "   nlopt_force_stop) rather than be handed stand-ins until it is\n" \
        "   done.  Set by CFunction#on_error; null until then.  Per thread,\n" \
        "   for the reason the flag beside it is. */\n" \
        "static #{THREAD_LOCAL}void (*#{ERROR_HOOK}) (void *) = 0;\n" \
        "static #{THREAD_LOCAL}void *#{ERROR_HOOK_DATA} = 0;\n\n"
      end

      # What a failed call answers C with.  Set by the window through
      # `stand_in:`, and 0 until then, which is what this always was.
      ERROR_STANDIN = "carray_jit_standin".freeze

      def error_standin_declaration
        "/* What a call answers with once the flag stands -- cast to whatever\n" \
        "   this body returns.  A caller that reads the flag never looks at\n" \
        "   it; one that reads the return value as a status does, and only\n" \
        "   the caller knows which it is, so the window sets it.  0 until a\n" \
        "   window says otherwise, which is what it always answered. */\n" \
        "static #{THREAD_LOCAL}int64_t #{ERROR_STANDIN} = 0;\n\n"
      end

      # Where a thread's copy of the four above stands.  A thread-local has
      # no address the loader can hand out -- `dlsym` answers for the symbol,
      # not for any one thread's copy of it -- so Ruby asks the object itself,
      # from the thread whose window it is.
      #
      # It is the only one of the five that is exported, and it wears the
      # body's own name, so that this file can be linked beside another one
      # generated the same way.  One object per body is what the cache makes
      # and what these names once assumed; carray-jit-aot takes the C and
      # links several into one library, where a fixed name is a duplicate
      # symbol and the link fails.  The four it answers for are `static` for
      # the same reason -- nothing outside this file reaches them by name,
      # Ruby included, which is what this function is for.
      ERROR_STATE_SUFFIX = "_error_state".freeze

      # What Ruby looks the accessor up under, for a body compiled as
      # `symbol`.
      def self.error_state_name (symbol)
        "#{symbol}#{ERROR_STATE_SUFFIX}"
      end

      def error_state_accessor (name)
        "/* The four above, for the calling thread, in that order.  Called\n" \
        "   from Ruby once per thread that opens a window on this body. */\n" \
        "void\n#{CGenerator.error_state_name(name)} (void **out)\n{\n" \
        "  out[0] = (void *) &#{ERROR_FLAG};\n" \
        "  out[1] = (void *) &#{ERROR_HOOK};\n" \
        "  out[2] = (void *) &#{ERROR_HOOK_DATA};\n" \
        "  out[3] = (void *) &#{ERROR_STANDIN};\n}\n\n"
      end

      # The entry point the address is, for a body that can fail.  It turns
      # a call away while the flag stands, as the body's own gate does, and
      # calls the hook when this call is the one that raised it -- which is
      # once, since every call after it is turned away at the top.  The hook
      # is outside the body so that each way the flag can go up, a `raise`
      # that leaves early or a division that runs on to the end, is the same
      # one test afterwards.
      #
      # It is also the one place that says what a failed call answers C with.
      # The body has several ways of ending -- a `raise` returns early, a
      # division that had no divisor runs on to the end and returns whatever
      # the zero the helper handed back added up to -- and a caller reading
      # the return value as a status cannot be given a different answer
      # depending on which.  So the gates inside the body go on returning
      # zero to their own caller, which is this function or the body itself
      # recursing, and what C is told is decided here, once, from the flag.
      def lending_wrapper (name, body_symbol, parameter_names, parameters,
                           return_c_type)
        arguments = parameter_names.join(", ")
        if @returns_nothing
          "#{return_c_type}\n#{name} (#{parameters.join(', ')})\n{\n" \
          "  if ( #{ERROR_FLAG} ) return;\n" \
          "  #{body_symbol}(#{arguments});\n" \
          "  if ( #{ERROR_FLAG} && #{ERROR_HOOK} ) " \
          "#{ERROR_HOOK}(#{ERROR_HOOK_DATA});\n}\n"
        else
          standin = "(#{return_c_type}) #{ERROR_STANDIN}"
          "#{return_c_type}\n#{name} (#{parameters.join(', ')})\n{\n" \
          "  if ( #{ERROR_FLAG} ) return #{standin};\n" \
          "  #{return_c_type} value = #{body_symbol}(#{arguments});\n" \
          "  if ( #{ERROR_FLAG} ) {\n" \
          "    if ( #{ERROR_HOOK} ) #{ERROR_HOOK}(#{ERROR_HOOK_DATA});\n" \
          "    return #{standin};\n" \
          "  }\n" \
          "  return value;\n}\n"
        end
      end

      attr_reader :function_definition

      # A body standing on its own does no more work once its flag stands.
      #
      # The `!ERROR_FLAG` at each `raise` keeps a later report from overwriting
      # an earlier one, and that is enough for a caller that stops: a kernel
      # ends its loop, and `CFunction#call` was one call to begin with.  A
      # library handed the address does not stop.  It calls again, and without
      # this the body skips the report it has already made and answers as
      # though nothing had happened -- so an adaptive routine converges on
      # values that are fiction, which is worse than a wrong answer because it
      # looks like a right one.
      #
      # What the gate says is that the body does no more work.  It does not
      # say what the call is worth: the flag is the contract, and the zero
      # goes to this body's own caller -- the lending wrapper, or the body
      # itself recursing -- rather than to C, which is told whatever the
      # window chose.  A `void` body has no zero to offer and leaves its
      # out-parameters alone, which is the same refusal to work.
      #
      # It goes in the file and not in the definition, so that the form a
      # kernel pastes cannot pick it up whichever way the two forms are
      # generated.  A kernel reads its slot once, after a loop it stopped
      # itself, and has no use for it.
      def standing_gate
        return "" unless @uses_error_flag && !@error_parameter
        "  if ( #{ERROR_FLAG} ) #{@returns_nothing ? "return;" : "return 0;"}\n\n"
      end

      # What the body took from the preamble, so that a definition pasted
      # somewhere else can be given the same helpers.  Only the ones a pasted
      # function can want are here: the rest -- the index check, the two
      # flooring helpers -- report through the error flag, and a function that
      # touches the flag is not pasted at all.
      def helper_needs
        { :intrinsics => @intrinsic_needs.dup,
          :clears_a_local_array => clears_a_local_array?,
          :integer_power => @uses_integer_power,
          :integer_abs => @uses_integer_abs,
          :whole_number => @uses_whole_number,
          :unsigned_divide => @uses_unsigned_divide,
          :unsigned_modulo => @uses_unsigned_modulo,
          :unsigned_power => @uses_unsigned_power,
          :floor_modulo_float => @uses_floor_modulo_float,
          :real_arg => @uses_real_arg,
          :real_power_complex => @uses_real_power_complex,
          :math_call => @uses_math_call,
          :clamp => @clamp_types.dup,
          :store => @store_types.dup,
          :gamma => @gamma_types.dup,
          :complex => @complex_helpers.dup,
          :index_check => @uses_index_check,
          :floor_divide => @uses_floor_divide,
          :floor_modulo => @uses_floor_modulo,
          :shift => @uses_shift }
      end

      # Per compiled object and per thread, and zeroed by whoever is about
      # to look -- the same discipline the kernel's own error slot keeps.  It
      # is written only where the value returned is already a stand-in, so a
      # caller that never looks is no worse off than C leaves it.
      #
      # `_Thread_local` because a window is one thread's: the object is shared
      # whether or not anybody meant to share it -- two blocks with the same
      # text compile to one body -- and a single flag between two threads is a
      # window neither of them can read.  It costs about half a nanosecond a
      # call, measured, and only a body that can fail has one at all.
      def error_flag_declaration
        "/* Standing at 1 when a division had no divisor, and at the code of\n" \
        "   a `raise` in the body where one was reached -- the numbers a\n" \
        "   kernel reports through its own slot, with the same meanings.  A\n" \
        "   subscript on a pointer parameter is not checked here and does not\n" \
        "   appear: it is the caller's business, as it is in C. */\n" \
        "static #{THREAD_LOCAL}int32_t #{ERROR_FLAG} = 0;\n\n"
      end

      # The same kernel, wrapped so carray can drive it.
      #
      # `ca_call_cslab_N` hands a callback one chunk at a time -- base and
      # stride per operand and a cell count -- which is what this kernel's
      # first three arguments already are, with the bounds of a flat sweep.
      # So the wrapper is a call, not a second code generator: the loop, the
      # arithmetic and the contiguous/strided split are the ones above.
      #
      # The mask is carray's here.  It ORs the inputs' masks, propagates the
      # result to the output, and hands the chunk's slice over -- which this
      # ignores, computing every cell as the kernel does anyway, because the
      # bytes under a mask are out of contract and a branchless loop is the
      # point.  What carray cannot express is a body that *asks* about a
      # mask, so those do not come this way.
      SLAB_SIGNATURE =
        "(char **base, int64_t *stride, int64_t n, " \
        "const uint8_t *m0, void *userdata)".freeze

      def generate_slab (name)
        generate + <<~C

          /* What the sweep cannot carry: the captured values, the C functions
             and the arrays handed to one whole.  carray passes one pointer
             through untouched, so they travel behind it. */
          struct carray_jit_slab_context {
            double  *reals;
            int64_t *integers;
            void   **functions;
            void   **data;
            char   **mask_pointers;
            int64_t *mask_strides;
            int32_t *error;
          };

          void
          #{name} #{SLAB_SIGNATURE}
          {
            const struct carray_jit_slab_context *const context = userdata;
            int64_t bounds[3];
            (void) m0;
            bounds[0] = 0;
            bounds[1] = n;
            bounds[2] = 1;
            #{FUNCTION_NAME}(base, stride, bounds,
                             context->reals, context->integers,
                             context->functions, context->data,
                             context->mask_pointers, context->mask_strides,
                             context->error);
          }
        C
      end

      # Where this came from.  A generated file that says only what it does is
      # hard to place months later; the block it was written from is short, so
      # it goes in whole, above the C it turned into.
      def provenance
        return "" unless @origin || @block_source
        text = +"/*\n *  Generated by carray-jit #{VERSION}.\n"
        text << " *\n *  #{@origin}\n" if @origin
        if @block_source
          text << " *\n"
          @block_source.lines.each { |line| text << " *    #{line.rstrip}\n" }
        end
        text << " */\n\n"
        text
      end

      private

      def preamble
        # A pasted body wants the same helpers here that it had in its own
        # file, and it is emitted below them, so this is asked before any of
        # them is written out.
        pasted_closure.each do |function|
          needs = function.helpers || {}
          @uses_integer_power ||= needs[:integer_power]
          @uses_integer_abs ||= needs[:integer_abs]
          @uses_whole_number ||= needs[:whole_number]
          @uses_unsigned_divide ||= needs[:unsigned_divide]
          @uses_unsigned_modulo ||= needs[:unsigned_modulo]
          @uses_unsigned_power ||= needs[:unsigned_power]
          @uses_floor_modulo_float ||= needs[:floor_modulo_float]
          @uses_real_arg ||= needs[:real_arg]
          @uses_real_power_complex ||= needs[:real_power_complex]
          @uses_math_call ||= needs[:math_call]
          @clamp_types |= needs[:clamp] || []
          @store_types |= needs[:store] || []
          @gamma_types |= needs[:gamma] || []
          @complex_helpers |= needs[:complex] || []
          @uses_index_check ||= needs[:index_check]
          @uses_floor_divide ||= needs[:floor_divide]
          @uses_floor_modulo ||= needs[:floor_modulo]
          @uses_shift ||= needs[:shift]
          # A union rather than an or: two bodies may want a `sort` of one
          # type and length and a `sum` of another, and the preamble owes one
          # helper for each.  The same shape `:clamp` and `:gamma` take.
          @intrinsic_needs |= needs[:intrinsics] || []
          # And whether anything anywhere in this file clears an array of its
          # own, which is what `<string.h>` is included for.  A pasted body's
          # `memset` is in this translation unit, so it is this file's header.
          @pasted_clears_a_local_array ||= !!needs[:clears_a_local_array]
        end
        # `stddef.h` is here for the signature's sake rather than the body's:
        # a declaration may be written with `size_t` or `ptrdiff_t`, and that
        # is the header those come from.  `stdio.h` happens to declare
        # `size_t` as well, which is why the omission went unnoticed until
        # `ptrdiff_t` was written down.
        text = +"#include <stdint.h>\n#include <stddef.h>\n" \
                "#include <math.h>\n#include <complex.h>\n" \
                "#include <stdio.h>\n"
        # The vector forms, for a file that calls a math.h function and was
        # given `fastmath`.  A file that calls none is the same text with
        # the licence and without it, and is compiled once.
        text << VectorMath.declarations if @vector_math && @uses_math_call
        # `memset`, and only where a body clears an array of its own.  A
        # kernel that clears nothing generates what it always did.
        text << "#include <string.h>\n" if clears_a_local_array?
        # malloc and free, for the arrays this kernel allocates.  libc, the
        # same ground `memset` above stands on: it needs no GVL and touches
        # no Ruby value, which is what kept `ALLOCV` out of here.
        text << "#include <stdlib.h>\n" unless heap_arrays.empty?
        text << "\n"
        unless @address_functions.empty?
          if @in_function
            # A body standing on its own calls a borrowed function by its
            # name, so what it needs is that function's own declaration --
            # the one its author wrote -- and a linker.
            text << "/* Declared where they are called from, and resolved " \
                    "by the linker\n   or the loader. */\n"
            @address_functions.each_value do |function|
              text << "#{function.prototype};\n"
            end
          else
            text << "/* The C functions the block called.  They arrive as\n" \
                    "   addresses rather than by linkage, so nothing here says\n" \
                    "   which library they came from. */\n"
            @address_functions.each_key do |name|
              text << @address_functions.fetch(name).c_declaration(c_function_type_name(name)) << "\n"
            end
          end
          text << "\n"
        end
        if @masked
          text << <<~C
            /* A plain CArray has no mask at all -- one is created only when a
               cell is actually marked -- so an unmasked operand is pointed at
               this single zero byte with a stride of zero.  Reading it costs
               a load the compiler hoists, and saves a branch per cell. */
            static const uint8_t carray_jit_present = 0;

          C
        end
        if @uses_floor_modulo_float
          text << <<~C
            /* The float twin of carray_jit_floor_modulo_real.  Going through
               the double one and rounding back would not give the same answer:
               a remainder is the tail of a subtraction, so it is exactly where
               computing wide and narrowing afterwards stops agreeing with
               computing narrow. */
            static inline float
            carray_jit_floor_modulo_float (float numerator, float denominator, int32_t *error)
            {
              if ( denominator == 0 ) {
                if ( error ) *error = 1;
                return 0;
              }
              float remainder = fmodf(numerator, denominator);
              if ( remainder != 0 && (remainder < 0) != (denominator < 0) ) {
                remainder += denominator;
              }
              return remainder;
            }

          C
        end
        if @uses_unsigned_power
          text << <<~C
            /* The unsigned twin of carray_jit_integer_power.  Squaring in
               uint64_t keeps the wrap CArray's own uint64 operators have,
               where int64_t would take the value through a signed type it
               may not fit. */
            static inline uint64_t
            carray_jit_unsigned_power (uint64_t base, uint64_t exponent)
            {
              uint64_t result = 1;
              while ( exponent ) {
                if ( exponent & 1 ) result *= base;
                base *= base;
                exponent >>= 1;
              }
              return result;
            }

          C
        end
        if @uses_unsigned_divide
          text << <<~C
            /* An unsigned operand cannot be negative, so C's truncation
               already floors and there is no quotient to correct -- what is
               left of carray_jit_floor_divide is the zero divisor, which is
               reported through *error the same way. */
            static inline uint64_t
            carray_jit_unsigned_divide (uint64_t numerator, uint64_t denominator, int32_t *error)
            {
              if ( denominator == 0 ) {
                if ( error ) *error = 1;
                return 0;
              }
              return numerator / denominator;
            }

          C
        end
        if @uses_unsigned_modulo
          text << <<~C
            /* Likewise the remainder: with no sign to disagree about, Ruby's
               floored `%` and C's are the same operation. */
            static inline uint64_t
            carray_jit_unsigned_modulo (uint64_t numerator, uint64_t denominator, int32_t *error)
            {
              if ( denominator == 0 ) {
                if ( error ) *error = 1;
                return 0;
              }
              return numerator % denominator;
            }

          C
        end
        if @uses_integer_power
          text << <<~C
            /* Exponentiation by squaring, so that an integer power is the
               exact integer Ruby would give rather than pow's double.  The
               exponent is known non-negative: a negative one gives a Rational
               in Ruby, and is refused. */
            static inline int64_t
            carray_jit_integer_power (int64_t base, int64_t exponent)
            {
              int64_t result = 1;
              while ( exponent > 0 ) {
                if ( exponent & 1 ) result *= base;
                base *= base;
                exponent >>= 1;
              }
              return result;
            }

          C
        end
        if @uses_whole_number
          text << <<~C
            /* `floor`, `ceil`, `round` and `truncate` on a Float answer an
               Integer in Ruby, and a NaN or an infinity has none to answer:
               Ruby raises FloatDomainError.  A number past int64 has one, but
               not in an int64_t, where the cast is undefined -- CArray raises
               RangeError storing such an Integer, and so does this.  The real
               one is for a value that stays a number: 1e20.floor into a
               float64 cell is 1e20 in Ruby, and does not pass through int64.
               Adding zero clears the sign of a zero: (-0.3).ceil is the
               Integer 0, which has none, where ceil(-0.3) is -0.0. */
            static inline double
            carray_jit_whole_real (double value, int32_t *error)
            {
              if ( isnan(value) ) {
                if ( error ) *error = #{FLOAT_NAN_CODE};
              }
              else if ( isinf(value) ) {
                if ( error ) *error = value > 0 ? #{FLOAT_INFINITY_CODE} : #{FLOAT_NEGATIVE_INFINITY_CODE};
              }
              return value + 0.0;
            }

            static inline int64_t
            carray_jit_whole_int64 (double value, int32_t *error)
            {
              if ( ! ( value >= -9223372036854775808.0 && value < 9223372036854775808.0 ) ) {
                carray_jit_whole_real(value, error);
                if ( error && ! isnan(value) && ! isinf(value) ) *error = #{INTEGER_RANGE_CODE};
                return 0;
              }
              return (int64_t) value;
            }

          C
        end
        if @uses_integer_abs
          text << <<~C
            /* An integer's magnitude, without llabs: that is <stdlib.h>'s,
               which a kernel includes only when it allocates, and it leaves
               INT64_MIN undefined.  Negated through uint64_t, INT64_MIN
               wraps to itself -- the wrap an int64 cell has everywhere else. */
            static inline int64_t
            carray_jit_integer_abs (int64_t value)
            {
              return value < 0 ? (int64_t) (0 - (uint64_t) value) : value;
            }

          C
        end
        COMPLEX_HELPERS.each do |name, definition|
          [false, true].each do |narrow|
            next unless @complex_helpers.include?([name, narrow])
            text << (narrow ? self.class.narrowed_complex_helper(definition)
                            : definition) << "\n"
          end
        end
        @gamma_types.each do |type|
          suffix, c_type, gamma, modf = GAMMA_C_TYPES.fetch(type)
          table = (1..GAMMA_TABLE_LIMIT).map { |whole|
            format_float(Math.gamma(whole.to_f), type)
          }
          text << <<~C
            /* `Math.gamma` is tgamma with Ruby's two answers around it: a
               whole number up to #{GAMMA_TABLE_LIMIT} is answered from the table Ruby
               answers it from, and a negative whole number -- where tgamma
               gives a NaN -- is the domain error Ruby raises.  The values
               are the ones the Ruby that compiled this holds. */
            static const #{c_type} carray_jit_gamma_table_#{suffix}[#{GAMMA_TABLE_LIMIT}] = {
              #{table.each_slice(4).map { |row| row.join(", ") }.join(",\n  ")}
            };

            static inline #{c_type}
            carray_jit_gamma_#{suffix} (#{c_type} x, int32_t *error)
            {
              if ( isinf(x) ) {
                if ( signbit(x) ) {
                  if ( error ) *error = 5;
                  return 0;
                }
                return x;
              }
              #{c_type} whole;
              if ( #{modf}(x, &whole) == 0 ) {
                if ( whole < 0 ) {
                  if ( error ) *error = 5;
                  return 0;
                }
                if ( 0 < whole && whole <= #{GAMMA_TABLE_LIMIT} ) {
                  return carray_jit_gamma_table_#{suffix}[(int)whole - 1];
                }
              }
              return #{gamma}(x);
            }

          C
        end
        text << intrinsic_helpers
        @store_types.each do |storage|
          low, high = STORE_BOUNDS.fetch(storage)
          c_type = storage_c_type(storage)
          text << <<~C
            /* A real number stored into an #{storage} cell keeps its integer
               part, as CArray's store does.  One with no #{storage} to keep --
               a NaN, an infinity, a number past the range -- is refused as
               CArray refuses it: C leaves that conversion undefined, and the
               machines answer it differently. */
            static inline #{c_type}
            carray_jit_store_#{storage} (double value, int32_t *error)
            {
              if ( value > #{low} && value < #{high} ) {
                return (#{c_type}) value;
              }
              if ( error ) {
                *error = isnan(value) ? #{FLOAT_NAN_CODE} :
                         isinf(value) ? ( value > 0 ? #{FLOAT_INFINITY_CODE} : #{FLOAT_NEGATIVE_INFINITY_CODE} ) :
                         #{STORE_RANGE_CODES.fetch(storage)};
              }
              return 0;
            }

          C
        end
        @clamp_types.each do |type|
          suffix, c_type, has_nan = CLAMP_C_TYPES.fetch(type)
          refusal = lambda { |test, code|
            "  if ( #{test} ) {\n" \
            "    if ( error ) *error = #{code};\n" \
            "    return value;\n" \
            "  }\n"
          }
          tests = +""
          tests << refusal.call("isnan(low) || isnan(high)", 4) if has_nan
          tests << refusal.call("low > high", 3)
          tests << refusal.call("isnan(value)", 4) if has_nan
          text << <<~C
            /* `x.clamp(low, high)`, and the two things Ruby raises
               ArgumentError for: bounds the wrong way round, and a
               comparison that cannot be made because a NaN is in it.  The
               order is Ruby's -- the bounds are ordered against each other
               before the value is looked at. */
            static inline #{c_type}
            carray_jit_clamp_#{suffix} (#{c_type} value, #{c_type} low, #{c_type} high, int32_t *error)
            {
            #{tests.chomp}
              if ( value < low ) return low;
              if ( value > high ) return high;
              return value;
            }

          C
        end
        if @uses_real_arg
          text << <<~C
            /* The argument of a real number, which Ruby reads off the sign
               bit rather than from a comparison: `-0.0.arg` is pi, where
               `-0.0 < 0` is false.  A NaN is its own argument. */
            static inline double
            carray_jit_real_arg (double x)
            {
              if ( isnan(x) ) return x;
              return signbit(x) ? M_PI : 0.0;
            }

          C
        end
        if @uses_real_power_complex
          text << <<~C
            /* A real power read as complex.  Ruby answers a negative base
               raised to a power that is not an integer with a Complex, in
               polar form: (-x)**y at the angle y*pi, exact on the axes.
               Anything else is the real power. */
            static double _Complex
            carray_jit_real_power_complex (double x, double y)
            {
              double fi, fr, a;
              if ( ! ( x < 0.0 ) || y == round(y) ) return CMPLX(pow(x, y), 0.0);
              a  = pow(-x, y);
              fr = modf(y, &fi);
              if ( fr == 0.5 || fr == -0.5 ) {
                int up = ( fr == 0.5 );
                if ( ( modf(fi / 2.0, &fi) != fr ) ^ up ) a = -a;
                return CMPLX(0.0, a);
              }
            #if defined(__APPLE__)
              return CMPLX(a * __cospi(y), a * __sinpi(y));
            #else
              return CMPLX(a * cos(y * M_PI), a * sin(y * M_PI));
            #endif
            }

          C
        end
        if @uses_clamp
          text << <<~C
            /* A window that falls off the array reads the nearest cell it
               has: `border: :clamp`.  Written as two comparisons rather
               than min/max of a difference, because the extent is what
               decides and it is right there. */
            static inline int64_t
            carray_jit_clamp (int64_t position, int64_t extent)
            {
              if ( position < 0 ) return 0;
              if ( position >= extent ) return extent - 1;
              return position;
            }

          C
        end
        if @uses_wrap
          text << <<~C
            /* A window that falls off the array comes back on the other
               side: `border: :wrap`.  C's `%` truncates toward zero, so a
               negative position needs the extent added back -- the same
               correction the flooring helpers make, for the same reason. */
            static inline int64_t
            carray_jit_wrap (int64_t position, int64_t extent)
            {
              int64_t folded = position % extent;
              return folded < 0 ? folded + extent : folded;
            }

          C
        end
        if @uses_index_check
          text << <<~C
            /* A subscript the kernel computes is checked as it is reached --
               the one thing about a kernel that cannot be settled before it
               runs.  Out of range it reports through *error, which the Ruby
               side turns into the IndexError CArray would have raised, and
               reads cell 0 so that nothing is read outside the array in the
               meantime. */
            static inline int64_t
            carray_jit_index (int64_t position, int64_t extent, int32_t *error)
            {
              if ( position < 0 || position >= extent ) {
                if ( error ) *error = 2;
                return 0;
              }
              return position;
            }

          C
        end
        if @uses_floor_modulo
          text << <<~C
            /* Ruby's `%` floors with its division: the remainder carries the
               sign of the divisor, where C's `%` and fmod carry the sign of
               the dividend.  So add the divisor back when the remainder is
               non-zero and disagrees with it in sign.  A zero remainder keeps
               fmod's sign, the dividend's, as Ruby's Float#% does: -4.0 % 2.0
               is -0.0.  (CArray's own `%` gives it the divisor's sign instead;
               a block means what it means in Ruby.)

               A zero divisor is Ruby's rather than CArray's: `3.0 % 0.0` raises
               ZeroDivisionError in Ruby, a float divisor as much as an integer
               one, where fmod and CArray answer NaN.  `3.0 / 0.0` is not that
               case -- an infinity in Ruby as in C -- and is left alone. */
            static inline int64_t
            carray_jit_floor_modulo (int64_t numerator, int64_t denominator, int32_t *error)
            {
              if ( denominator == 0 ) {
                if ( error ) *error = 1;
                return 0;
              }
              if ( denominator == -1 ) return 0;
              int64_t remainder = numerator % denominator;
              if ( remainder != 0 && ((remainder < 0) != (denominator < 0)) ) {
                remainder += denominator;
              }
              return remainder;
            }

            static inline double
            carray_jit_floor_modulo_real (double numerator, double denominator, int32_t *error)
            {
              if ( denominator == 0 ) {
                if ( error ) *error = 1;
                return 0;
              }
              double remainder = fmod(numerator, denominator);
              if ( remainder != 0 && (remainder < 0) != (denominator < 0) ) {
                remainder += denominator;
              }
              return remainder;
            }

          C
        end
        if @uses_shift
          text << <<~C
            /* Integer#<< and #>>: a negative count shifts the other way, and a
               count of 64 or more shifts every bit out -- to 0, or to -1 for a
               negative value shifted right.  C leaves both undefined, and a
               left shift of a negative value too, so the left shift is made in
               uint64_t.  A count held unsigned is brought into int64_t range
               first; past 64 they all mean the same. */
            static inline int64_t
            carray_jit_shift_count (uint64_t count)
            {
              return count > 64 ? 64 : (int64_t) count;
            }

            static inline int64_t
            carray_jit_shift_left (int64_t value, int64_t count)
            {
              if ( count >= 64 )  return 0;
              if ( count <= -64 ) return value < 0 ? -1 : 0;
              if ( count < 0 )    return value >> -count;
              return (int64_t) ((uint64_t) value << count);
            }

            static inline int64_t
            carray_jit_shift_right (int64_t value, int64_t count)
            {
              if ( count >= 64 )  return value < 0 ? -1 : 0;
              if ( count <= -64 ) return 0;
              if ( count < 0 )    return (int64_t) ((uint64_t) value << -count);
              return value >> count;
            }

            static inline uint64_t
            carray_jit_unsigned_shift_left (uint64_t value, int64_t count)
            {
              if ( count >= 64 || count <= -64 ) return 0;
              return count < 0 ? value >> -count : value << count;
            }

            static inline uint64_t
            carray_jit_unsigned_shift_right (uint64_t value, int64_t count)
            {
              if ( count >= 64 || count <= -64 ) return 0;
              return count < 0 ? value << -count : value >> count;
            }

          C
        end
        if @uses_floor_divide
          text << <<~C
            /* Ruby and CArray floor integer division and give the remainder the
               sign of the divisor; C truncates toward zero.  Correct the C
               quotient by one when the division is inexact and the operands
               disagree in sign.  Division by zero cannot raise from here, so it
               is reported through *error and checked on the Ruby side. */
            static inline int64_t
            carray_jit_floor_divide (int64_t numerator, int64_t denominator, int32_t *error)
            {
              if ( denominator == 0 ) {
                /* error is null when the cell being written is masked: the
                   value there is out of contract, so a zero that only ever
                   feeds a masked cell is not a division by zero the caller
                   asked about. */
                if ( error ) *error = 1;
                return 0;
              }
              /* INT64_MIN / -1 does not fit, and x86 traps on it: the
                 quotient is the negation wrapped, as CArray answers it. */
              if ( denominator == -1 ) return (int64_t) (0 - (uint64_t) numerator);
              int64_t quotient = numerator / denominator;
              if ( numerator % denominator != 0 && ((numerator < 0) != (denominator < 0)) ) {
                quotient -= 1;
              }
              return quotient;
            }

          C
        end
        text << random_source
        text << pasted_definitions
      end

      # The generators the block drew from, as CArray wrote them.
      #
      # This is the COMPLEX_HELPERS path and not the pasted-body one: what
      # CArray hands over is a run of `static inline` functions, not one
      # definition to be given a `static` and a name.  It goes in verbatim --
      # reading it here to check it would be this gem deciding what CArray's
      # generator is, which is the drift the shared text exists to prevent.
      #
      # Only when a draw was written, and once however many generators drew:
      # two CArray::Rng of the same kind are the same C over different
      # state.
      def random_source
        kinds = @analyzer.random_names.map { |name|
          @randoms.fetch(name).generator
        }.uniq.sort
        return "" if kinds.empty?
        # What every generator's text wants beside it and none of them owns.
        # Once, ahead of them: two generators in this file would otherwise
        # define it twice.
        text = +"/* What a draw needs beside a generator, from\n" \
                "   CArray::Rng::COMMON_SOURCE. */\n" +
               CArray::Rng::COMMON_SOURCE + "\n"
        text + kinds.map { |kind|
          "/* #{kind}, from CArray::Rng::SOURCE -- the same text CArray\n" \
          "   compiled, so a kernel continues the sequence `random!` left\n" \
          "   off at rather than agreeing with it by construction. */\n" +
          CArray::Rng::SOURCE.fetch(kind) + "\n"
        }.join
      end

      # The bodies of the functions written with `jit_function`, put in this
      # translation unit as statics and called by name.  An address the
      # compiler cannot see through is a call it cannot inline, and the loop
      # around it is one it will not vectorise -- so a function the block
      # named is compiled into the kernel as if the expression had been
      # written out where it is called.
      #
      # `static` because the symbol belongs to this kernel: the same body may
      # already stand in its own object, and in another kernel beside this
      # one.  The name carries the digest of the body, so two of them are the
      # same function, and one is pasted once however many names the block
      # reached it by.
      # Every function whose definition ends up in this file: the ones the
      # block named, and the ones those call.  Helpers and raise messages
      # are asked of all of them, since a body pasted three deep reports
      # through the same slot and wants the same preamble.
      def pasted_closure
        found = {}
        walk = lambda do |function|
          # A borrowed function has no definition to paste; it is declared.
          next unless function.pasted?
          next if found[function.symbol]
          found[function.symbol] = function
          (function.dependencies || []).each { |called| walk.call(called) }
        end
        @pasted_functions.each_value { |function| walk.call(function) }
        found.values
      end

      # A pasted body may itself call a function compiled here, which it
      # reaches by symbol -- so that one is pasted too, and ahead of it, or
      # the call would be to a name this file has not defined yet.  The same
      # `seen` covers both: one definition per symbol however many ways it
      # was reached.
      def pasted_definitions
        seen = {}
        text = +""
        @pasted_functions.each_value do |function|
          text << paste_definition(function, seen)
        end
        text
      end

      def paste_definition (function, seen)
        return "" unless function.pasted?
        return "" if seen[function.symbol]
        seen[function.symbol] = true
        text = +""
        (function.dependencies || []).each do |called|
          text << paste_definition(called, seen)
        end
        text << "/* #{function} */\n" \
                "static #{function.definition}\n"
      end

      # One compiled object holds both loops and picks between them once,
      # outside the loop.  The contiguous form indexes a typed pointer along
      # the innermost axis, which the compiler can vectorise; the strided form
      # cannot be, and is what lets a view run without being copied first.
      def dispatcher
        tests = @arrays.map { |array|
          "strides[#{@stride_offsets.fetch(array) + array_rank(array) - 1}] == " \
          "(int64_t) sizeof(#{storage_c_type(array_storage(array))})"
        }
        # A kernel reaching no array cell has nothing to be contiguous about
        # -- it can only be one whose work is a call, the arrays it touches
        # arriving whole as addresses.  There is one loop then, and asking
        # which to take would be an `if` with nothing in it.
        if tests.empty?
          return <<~C
            void
            #{FUNCTION_NAME} #{SIGNATURE}
            {
              carray_jit_contiguous(#{ARGUMENTS});
            }
          C
        end
        <<~C
          void
          #{FUNCTION_NAME} #{SIGNATURE}
          {
            if ( #{tests.join("\n         && ")} ) {
              carray_jit_contiguous(#{ARGUMENTS});
            } else {
              carray_jit_strided(#{ARGUMENTS});
            }
          }
        C
      end

      def build_body (contiguous)
        @contiguous = contiguous
        @temporary_count = 0
        @carried_masks = []
        # Whether this body has a way to report -- asked of the statements
        # themselves rather than of what rides in beside them.  A windowed
        # kernel carries every extent of its arrays so the border rule has
        # them, which says nothing about whether a cell can fail.
        @body_reports = false
        indent = "  " + "  " * @rank
        statements = @analyzer.body.statements.map { |statement|
          emit_statement(statement, indent)
        }.join
        "{\n" + declarations + heap_prologue + loop_open +
          local_declarations(@analyzer.body, indent) + statements +
          loop_close + heap_epilogue + "}\n"
      end

      # The arrays this kernel allocates, in the order the block declared
      # them, as [C name, storage, shape].
      #
      # Gathered from every scope rather than from the one being emitted: the
      # allocation is at the function's entry, outside the cell loop, so a
      # pointer declared for an array the block made inside an inner loop
      # still stands at the top of the function.  Two sibling loops that each
      # write `w` are two bindings and so two pointers, which is what keeps
      # them the two arrays Ruby says they are.
      def heap_arrays
        @heap_arrays ||= begin
          found = []
          walk = lambda do |node|
            if node.respond_to?(:array_declarations) && node.array_declarations
              node.array_declarations.each do |name, binding, storage, shape, heap|
                next unless heap
                entry = [local_c_name(name, binding), storage, shape]
                found << entry unless found.include?(entry)
              end
            end
            node.children.each { |child| walk.call(child) if child.is_a?(Node) }
          end
          walk.call(@analyzer.body)
          found
        end
      end

      # One allocation per array at the entry, before the loop: the cells,
      # and the shadow beside them where the kernel carries masks.
      #
      # The lengths come first and stand in `const int64_t` of their own,
      # because each is read three times over -- to check it, to size the
      # allocation, and at every subscript on that axis -- and the expression
      # behind it may be anything the block wrote.  A length that is not a
      # whole number of cells above zero is reported rather than allocated,
      # which is what the same shape written as a number is refused for as
      # the block is read.  So is a length whose cells would not fit in a
      # `size_t`: the multiplication into `malloc` would wrap, and a small
      # allocation answered for a huge one is the worst of the outcomes.
      #
      # That is asked of the lengths before they are multiplied, one axis at
      # a time against what the axes before it leave of the limit.  Asked of
      # the product, it came too late: two lengths of 2**32 multiply to a
      # number that has already wrapped to zero, which fits, and every
      # subscript was then checked against its own axis and let through
      # into an allocation of nothing.  The limit is `int64_t` as well as
      # `size_t`, since that is what the cells are counted in.
      def heap_prologue
        return "" if heap_arrays.empty?
        lines = +""
        heap_arrays.each do |variable, storage, shape|
          shape.each_with_index do |extent, axis|
            next if extent.is_a?(Integer)
            lines << "  const int64_t #{heap_extent_name(variable, axis)} = " \
                     "#{emit(extent.node, :int64)};\n"
          end
          room = "(uint64_t) (SIZE_MAX / sizeof(#{storage_c_type(storage)}))"
          lines << "  const uint64_t #{heap_limit_name(variable)} =\n" \
                   "    #{room} < (uint64_t) INT64_MAX ? #{room} : (uint64_t) INT64_MAX;\n"
          lengths = heap_extent_texts(variable, shape)
          tests = shape.each_with_index.filter_map { |extent, axis|
            next if extent.is_a?(Integer)
            "#{heap_extent_name(variable, axis)} >= 1"
          } + lengths.each_index.map { |axis|
            left = [heap_limit_name(variable)] +
                   lengths.first(axis).map { |length| "(uint64_t) #{length}" }
            "(uint64_t) #{lengths[axis]} <= #{left.join(' / ')}"
          }
          lines << "  const int #{heap_fits_name(variable)} =\n" \
                   "    #{tests.join("\n    && ")};\n"
          next if literal_shape?(shape)
          lines << "  const int64_t #{heap_cells_name(variable)} = " \
                   "#{heap_fits_name(variable)} ? #{lengths.join(' * ')} : 0;\n"
        end
        heap_arrays.each do |variable, storage, _shape|
          lines << "  #{storage_c_type(storage)} *#{variable} = NULL;\n"
          lines << "  uint8_t *#{local_mask_name(variable)} = NULL;\n" if @masked
        end
        unfit = heap_arrays.map { |variable, _storage, _shape|
          "!#{heap_fits_name(variable)}"
        }
        lines << "  if ( #{unfit.join(' || ')} ) {\n" \
                 "    if ( error ) *error = #{SHAPE_CODE};\n" \
                 "    return;\n" \
                 "  }\n"
        heap_arrays.each do |variable, storage, shape|
          cells = local_array_cells_text(variable, shape)
          lines << "  #{variable} = malloc(sizeof(#{storage_c_type(storage)}) " \
                   "* (size_t) #{cells});\n"
          next unless @masked
          lines << "  #{local_mask_name(variable)} = malloc((size_t) #{cells});\n"
        end
        held = heap_arrays.flat_map { |variable, _storage, _shape|
          [variable] + (@masked ? [local_mask_name(variable)] : [])
        }
        lines << "  if ( #{held.map { |name| "!#{name}" }.join(' || ')} ) {\n"
        held.each { |name| lines << "    free(#{name});\n" }
        lines << "    if ( error ) *error = #{MEMORY_CODE};\n" \
                 "    return;\n" \
                 "  }\n\n"
        lines
      end

      # Every way out of a kernel that allocated: the fall-through at the end
      # of the loop, and the one `return` a `raise` emits, which stands
      # inside it.  Counted rather than assumed -- a leak here is a leak per
      # call, and the sweep calls once per chunk.
      def heap_epilogue
        heap_release("  ")
      end

      def heap_release (indent)
        return "" if heap_arrays.empty?
        heap_arrays.map { |variable, _storage, _shape|
          "#{indent}free(#{variable});\n" +
            (@masked ? "#{indent}free(#{local_mask_name(variable)});\n" : "")
        }.join
      end

      def heap_extent_name (variable, axis)
        "#{variable}__extent#{axis}"
      end

      def heap_cells_name (variable)
        "#{variable}__cells"
      end

      def heap_limit_name (variable)
        "#{variable}__limit"
      end

      def heap_fits_name (variable)
        "#{variable}__fits"
      end

      def heap_extent_texts (variable, shape)
        shape.each_with_index.map { |extent, axis|
          extent.is_a?(Integer) ? extent.to_s : heap_extent_name(variable, axis)
        }
      end

      def literal_shape? (shape)
        shape.all? { |extent| extent.is_a?(Integer) }
      end

      # The locals a scope holds, declared at the head of its block with no
      # value: every assignment below is a plain one, wherever it stands --
      # inside a `while` or an arm of an `if` included -- and nothing is read
      # before it is written, which the typing has already made sure of.
      def local_declarations (scope, indent)
        scope.declarations.map { |name, binding, type|
          variable = local_c_name(name, binding)
          "#{indent}#{COMPUTATION_C_TYPES.fetch(type)} #{variable};\n" +
            (@masked ? "#{indent}uint8_t #{local_mask_name(variable)};\n" : "")
        }.join + local_array_declarations(scope, indent)
      end

      # The arrays a scope holds, declared at the head of its block beside the
      # locals.  The length is the one the block wrote, so the C array is a
      # real one -- a fixed-size automatic object, not a pointer into
      # anything -- and its cells are addressed by constants.
      #
      # What clears the zeroed ones is emitted where the statement stands
      # rather than here: in Ruby a fresh array is made at that line each time
      # it runs, so a loop's body starts from cleared cells on every pass.
      def local_array_declarations (scope, indent)
        scope.array_declarations.map { |name, binding, storage, shape, heap|
          # One the kernel allocates is a pointer standing at the top of the
          # function, declared and freed with the allocation (see
          # #heap_prologue), so the scope it belongs to declares nothing.
          next "" if heap
          # One flat run of cells, whatever the rank: the subscripts are
          # folded to a row-major offset with the strides baked in (see
          # #local_array_reference), and a flat array is also what a C
          # function's pointer parameter is handed.  `double m[3][4]` would
          # be the same bytes and a second spelling to keep in step.
          variable = local_c_name(name, binding)
          cells = shape.inject(1, :*)
          # Where the kernel carries masks, a shadow of one byte a cell
          # beside the cells -- the same arrangement a scalar local has, one
          # byte beside its value, spread over the cells.  A cell of a local
          # array then reads like a cell of a captured one: the value, and
          # whether it is there.
          "#{indent}#{storage_c_type(storage)} #{variable}[#{cells}];\n" +
            (@masked ?
               "#{indent}uint8_t #{local_mask_name(variable)}[#{cells}];\n" : "")
        }.join
      end

      def array_rank (array)
        @array_ranks.fetch(array, @rank)
      end

      def array_rank_of (analyzer, array)
        analyzer.array_ranks.fetch(array, analyzer.rank)
      end

      def declarations
        lines = []
        @arrays.each_with_index do |array, index|
          base = @stride_offsets.fetch(array)
          lines << "  char *const #{pointer_name(array)} = pointers[#{index}];\n"
          array_rank(array).times do |axis|
            lines << "  const int64_t #{stride_name(array, axis)} = " \
                     "strides[#{base + axis}];\n"
          end
          next unless @masked
          given = "mask_pointers[#{index}]"
          if @analyzer.written_arrays.include?(array)
            # An array the kernel writes always has a mask by the time it gets
            # here: the caller creates one when any operand carries one.
            lines << "  uint8_t *const #{mask_pointer_name(array)} = " \
                     "(uint8_t *) #{given};\n"
            array_rank(array).times do |axis|
              lines << "  const int64_t #{mask_stride_name(array, axis)} = " \
                       "mask_strides[#{base + axis}];\n"
            end
          else
            lines << "  const uint8_t *const #{mask_pointer_name(array)} = " \
                     "#{given} ? (const uint8_t *) #{given} : &carray_jit_present;\n"
            array_rank(array).times do |axis|
              lines << "  const int64_t #{mask_stride_name(array, axis)} = " \
                       "#{given} ? mask_strides[#{base + axis}] : 0;\n"
            end
          end
        end
        @reals.each_with_index do |name, index|
          lines << "  const double #{bare_name(name)} = reals[#{index}];\n"
        end
        @complexes.each_with_index do |name, index|
          slot = @reals.size + 2 * index
          lines << "  const double _Complex #{bare_name(name)} = " \
                   "CMPLX(reals[#{slot}], reals[#{slot + 1}]);\n"
        end
        @integers.each_with_index do |name, index|
          lines << "  const int64_t #{bare_name(name)} = integers[#{index}];\n"
        end
        # The cast is the whole of how a uint64 capture travels: the caller
        # packed the value's bits into the slot, and reading them as what they
        # are is what puts the value back.
        @unsigned_integers.each_with_index do |name, index|
          lines << "  const uint64_t #{bare_name(name)} = " \
                   "(uint64_t) integers[#{@integers.size + index}];\n"
        end
        @extent_slots.each_with_index do |(array, axis), slot|
          lines << "  const int64_t #{extent_name(array, axis)} = " \
                   "integers[#{@integers.size + @unsigned_integers.size + slot}];\n"
        end
        @address_functions.each_key.with_index do |name, index|
          lines << "  const #{c_function_type_name(name)} #{bare_name(name)} = " \
                   "(#{c_function_type_name(name)}) functions[#{index}];\n"
        end
        @address_arrays.each_with_index do |array, index|
          # Typed by the array rather than by the parameter it will be passed
          # to: the caller has already checked that the two agree, and the
          # array is the one that owns the memory.
          storage = storage_c_type(array_storage(array))
          lines << "  #{storage} *const #{bare_name(array)} = " \
                   "(#{storage} *) data[#{index}];\n"
        end
        lines.empty? ? "" : lines.join + "\n"
      end

      # Which way each axis runs is the extent's step, and the loop runs that
      # order; nothing here checks it against the cells the body reads.
      # Each axis carries a start, a limit and a step.  The step is a compiled
      # constant when it is one, because `i++` is what lets the loop vectorise
      # and that is the case nearly every kernel is in.
      #
      # The limit and a step that is not a constant are read into locals
      # before the loop, not out of `bounds` at each test.  `bounds` is an
      # `int64_t *`, and so is an int64 array the body writes: the compiler
      # cannot tell that a store into the array leaves the limit alone, reads
      # it again after every cell, and having no trip count does not vectorise
      # the loop at all.  A kernel writing a float64 or int32 array never met
      # this, which is why it went unseen; test_vectorization.rb keeps it seen.
      def loop_open
        @rank.times.map { |axis|
          indent = "  " + "  " * axis
          index = @analyzer.index_names[axis]
          # A kernel that can fail at a cell -- a computed index off the
          # end, a division with no divisor, a `raise` -- stops there, as the
          # Ruby loop it stands for does.  So each loop leaves as soon as one
          # has: the flag is already in cache, and a kernel whose body has no
          # way to report does not pay for the test at all.
          guard = @body_reports ? "#{indent}  if ( *error ) break;\n" : ""
          start = "bounds[#{3 * axis}]"
          limit = "#{index}__limit"
          step = @steps[axis]
          locals = "#{index} = #{start}, #{limit} = bounds[#{3 * axis + 1}]"
          if step && step.abs == 1
            advance = step == -1 ? "#{index}--" : "#{index}++"
          else
            locals += ", #{index}__step = bounds[#{3 * axis + 2}]"
            advance = "#{index} += #{index}__step"
          end
          comparison = ( step and step.negative? ) ? ">" : "<"
          "#{indent}for (int64_t #{locals}; #{index} #{comparison} #{limit}; " \
          "#{advance}) {\n#{guard}"
        }.join
      end

      def loop_close
        @rank.downto(1).map { |depth| "  " + "  " * (depth - 1) + "}\n" }.join
      end

      def emit_statement (statement, indent)
        case statement
        when Assignment    then emit_assignment(statement, indent)
        when ParallelAssignment then
          # The values, and then the writes.  They are ordinary statements by
          # the time they reach here -- the analyzer made them so -- and the
          # order they are in is the whole of what a parallel assignment
          # means.
          statement.statements.map { |inner|
            emit_statement(inner, indent)
          }.join
        when IntrinsicStatement then emit_intrinsic_statement(statement, indent)
        when LocalArrayDeclaration then emit_local_array_clearing(statement, indent)
        when LocalArrayWrite then guarded(statement, indent) { |inner|
                                  emit_local_array_write(statement, inner) }
        when LocalArrayMaskWrite then guarded(statement, indent) { |inner|
                                  emit_local_array_mask_write(statement, inner) }
        when ElementWrite  then guarded(statement, indent) { |inner|
                                  emit_element_write(statement, inner) }
        when MaskWrite     then guarded(statement, indent) { |inner|
                                  emit_mask_only_write(statement, inner) }
        when PointerWrite  then
          "#{indent}#{statement.name}[#{emit(statement.index, :int64)}] = " \
          "#{emit(statement.expression, statement.type)};\n"
        when InnerLoop     then emit_inner_loop(statement, indent)
        when While         then emit_while(statement, indent)
        when Branch        then emit_branch(statement, indent)
        when CallStatement then emit_call_statement(statement, indent)
        when Print         then emit_print(statement, indent)
        when Raise         then emit_raise(statement, indent)
        when LoopSkip      then "#{indent}continue;\n"
        when LoopStop      then "#{indent}break;\n"
        else
          raise Error, "code generation reached #{statement.class}"
        end
      end

      # 1 and 2 are the divisor that was not there and the subscript that ran
      # off its array.  A `raise` in the block takes a code from here up.
      # What a kernel says when it could not start: a shape it worked out
      # that is no shape, and an allocation that failed.  Negative, because
      # the positive codes from RAISE_CODE_FLOOR up are a digest of a
      # `raise` message and a fixed one among them could collide; nothing
      # reaches for a negative code, so the fixed ones are kept down here,
      # the kernel's own.
      SHAPE_CODE = -1
      MEMORY_CODE = -2

      # And what a rounding reports where Ruby has no Integer to answer, or
      # has one an int64 cannot hold.  Negative for the same reason: fixed
      # codes, which a `raise` digest must not land on.
      FLOAT_NAN_CODE = -3
      FLOAT_INFINITY_CODE = -4
      FLOAT_NEGATIVE_INFINITY_CODE = -5
      INTEGER_RANGE_CODE = -6

      # And what a real number stored into an integer cell reports where the
      # cell's type has no integer for it, one code for each type, so the
      # message can name the type as CArray's own store does.
      STORE_RANGE_CODES = {
        "int8"  => -7,  "int16"  => -8,  "int32"  => -9,  "int64"  => -10,
        "uint8" => -11, "uint16" => -12, "uint32" => -13, "uint64" => -14,
      }.freeze

      # The fixed failures a body reports, as the exception each one raises.
      # A kernel and a compiled function both look here, so the two say the
      # same thing for the same cell.
      FIXED_FAILURES = {
        FLOAT_NAN_CODE => [FloatDomainError, "NaN"],
        FLOAT_INFINITY_CODE => [FloatDomainError, "Infinity"],
        FLOAT_NEGATIVE_INFINITY_CODE => [FloatDomainError, "-Infinity"],
        INTEGER_RANGE_CODE => [RangeError, "a rounded Float is past the range of int64"],
        **STORE_RANGE_CODES.to_h { |storage, code|
          [code, [RangeError, "a Float is out of range for #{storage}"]]
        },
      }.freeze

      # The bounds a real number has to fall strictly between for its integer
      # part to be a value of the type, written as doubles, which hold every
      # one of them exactly.  CArray's store keeps the integer part, so -0.5
      # goes into a uint8 cell as 0, and 255.9 as 255.
      STORE_BOUNDS = {
        "int8"   => ["-129.0", "128.0"],
        "int16"  => ["-32769.0", "32768.0"],
        "int32"  => ["-2147483649.0", "2147483648.0"],
        "int64"  => ["-9223372036854777856.0", "9223372036854775808.0"],
        "uint8"  => ["-1.0", "256.0"],
        "uint16" => ["-1.0", "65536.0"],
        "uint32" => ["-1.0", "4294967296.0"],
        "uint64" => ["-1.0", "18446744073709551616.0"],
      }.freeze

      RAISE_CODE_FLOOR = 3

      # The code is taken from the message rather than counted off as messages
      # are met.  Counting would number the same block differently depending
      # on what else had been compiled, and a kernel is cached on disk under
      # the C it generated: a number that means one string today and another
      # tomorrow would raise the wrong message, quietly, out of a cache hit.
      # From the message, one string is one code in every process.
      def raise_code (message)
        span = 2**31 - RAISE_CODE_FLOOR
        RAISE_CODE_FLOOR +
          Digest::SHA256.hexdigest(message)[0, 16].to_i(16) % span
      end

      # The cell reports and the loop stops; the Ruby side raises when it has
      # control back.  Stopping is what `raise` means -- the cells after this
      # one are not computed, and neither is the rest of this one.
      #
      # Nothing is reported from a cell that is missing.  `raise "x" if a < 0`
      # under a mask was decided by bytes that mean nothing -- the rule an
      # `if` in a masked kernel already keeps for what it writes -- so the
      # masks carried in gate the report, and a null error slot gates it
      # again where the raise stands inside a masked write.
      #
      # The first report wins.  A sweep hands the kernel one chunk at a time,
      # so a later chunk still runs after a cell has raised in this one.
      def emit_raise (node, indent)
        code = raise_code(node.message)
        register_raise(code, node.message)
        slot = error_argument
        tests = []
        unless @carried_masks.empty?
          mask = combine_masks(@carried_masks)
          tests << "!#{mask}" unless mask == "0"
        end
        # A body standing on its own reports into the flag beside it, which is
        # there to be reported into: there is nothing to ask about, and asking
        # would read as though there were.
        if @in_function && !@error_parameter
          tests << "!#{ERROR_FLAG}"
          report = "#{ERROR_FLAG} = #{code};"
        else
          tests << "#{slot} && !*#{slot}"
          report = "*#{slot} = #{code};"
        end
        # A function returns whatever it returns, whatever happened -- the
        # arrangement its C caller is left with, and the one the division
        # helper already keeps by returning zero from a divide it refused.
        # The value is not the answer; the flag says so.  For a body lent
        # out, this zero reaches the wrapper rather than C, and the wrapper
        # answers C with what the window chose.
        leaving = @in_function && !@returns_nothing ? "return 0;" : "return;"
        "#{indent}if ( #{tests.join(' && ')} ) {\n" \
        "#{indent}  #{report}\n" +
        heap_release("#{indent}  ") +
        "#{indent}  #{leaving}\n" \
        "#{indent}}\n"
      end

      # One message per code.  Two that collided would be one string raised
      # where the other was written, so it is worth the check even though the
      # code is 64 bits of digest folded down and this cannot really happen.
      def register_raise (code, message)
        held = @raise_messages[code]
        if held && held != message
          raise Error, "two raise messages share a code: " \
                       "#{held.inspect} and #{message.inspect}"
        end
        @raise_messages[code] = message
      end

      # A conversion as Ruby writes it: flags, width, precision, and the
      # letter that says what is being printed.
      CONVERSION = /%([-+ 0#]*)(\d*)((?:\.\d+)?)([a-zA-Z%])/

      INTEGER_CONVERSIONS = %w[d i u x X o].freeze
      REAL_CONVERSIONS    = %w[e E f F g G a A].freeze

      # The format is rewritten rather than passed through, because the same
      # directive does not mean the same thing in both languages: Ruby's `%d`
      # takes any Integer, and C's takes an `int`, which is not what a cell
      # holds.  What each argument is, is known here, so the directive is
      # settled here too.
      # A call whose value is dropped.  The cast says the dropping was meant,
      # which is what a reader of the generated C would want to know and what
      # a compiler warning would otherwise ask about.
      #
      # Under a mask the call does not happen at all.  Every other statement
      # can run on bytes that mean nothing and mark what it wrote; a call
      # cannot be taken back, so this follows `raise` rather than the
      # arithmetic: a cell whose arguments are missing is a cell the function
      # is not told about.
      def emit_call_statement (statement, indent)
        text = emit_raw(statement.call).first
        return "#{indent}(void) #{text};\n" unless @masked
        mask = combine_masks(@carried_masks + [emit_mask(statement.call)])
        return "#{indent}(void) #{text};\n" if mask == "0"
        "#{indent}if ( ! #{mask} ) {\n" \
        "#{indent}  (void) #{text};\n" \
        "#{indent}}\n"
      end

      def emit_print (print, indent)
        arguments = print.arguments.dup
        text = +""
        rest = print.template
        until rest.empty?
          match = CONVERSION.match(rest)
          unless match
            text << c_string(rest)
            break
          end
          text << c_string(match.pre_match)
          rest = match.post_match
          if match[4] == "%"
            text << "%%"
            next
          end
          argument = arguments.shift
          unless argument
            raise Unsupported.new(
              "printf's format asks for more values than were given",
              print.location)
          end
          text << conversion_for(argument, match, print)
        end
        unless arguments.empty?
          raise Unsupported.new(
            "printf was given more values than its format asks for",
            print.location)
        end
        values = print.arguments.flat_map { |argument| printed_values(argument) }
        # Flushed at once: C's buffer is not Ruby's, so without this the
        # kernel's output arrives after everything the program printed
        # around it, which is no use for seeing where you are.
        "#{indent}printf(\"#{text}\"#{values.map { |v| ", #{v}" }.join});\n" \
        "#{indent}fflush(stdout);\n"
      end

      def conversion_for (argument, match, print)
        flags, width, precision, letter = match[1], match[2], match[3], match[4]
        case argument.type
        when :int64
          unless INTEGER_CONVERSIONS.include?(letter)
            raise Unsupported.new(
              "this value is an integer, so `%#{letter}` does not print it; " \
              "write `%d`",
              argument.location || print.location)
          end
          # `l`, because a cell holds an int64_t and C's `%d` is an int.
          "%#{flags}#{width}#{precision}l#{letter}"
        when :uint64
          unless INTEGER_CONVERSIONS.include?(letter)
            raise Unsupported.new(
              "this value is an integer, so `%#{letter}` does not print it; " \
              "write `%d`",
              argument.location || print.location)
          end
          # `%d` of a uint64_t above 2**63 would print a negative number, and
          # the value Ruby prints is the one the cell holds -- so the signed
          # conversions become their unsigned twin.  The rest (`%x`, `%o`) are
          # unsigned already.
          "%#{flags}#{width}#{precision}l#{letter == "i" ? "u" : letter.sub("d", "u")}"
        when :double
          unless REAL_CONVERSIONS.include?(letter)
            raise Unsupported.new(
              "this value is a real, so `%#{letter}` does not print it; " \
              "write `%g`",
              argument.location || print.location)
          end
          "%#{flags}#{width}#{precision}#{letter}"
        when :complex
          # C has no directive for a complex, so it is printed as the two
          # numbers it is, with the sign of the imaginary part always shown.
          unless REAL_CONVERSIONS.include?(letter)
            raise Unsupported.new(
              "this value is complex, so `%#{letter}` does not print it; " \
              "write `%g`",
              argument.location || print.location)
          end
          "%#{flags}#{width}#{precision}#{letter}" \
          "%+#{width}#{precision}#{letter}i"
        when :boolean
          "%#{flags}#{width}#{precision}d"
        else
          raise Unsupported.new("printf cannot print this value",
                                argument.location || print.location)
        end
      end

      def printed_values (argument)
        case argument.type
        when :complex
          ["creal(#{emit(argument, :complex)})", "cimag(#{emit(argument, :complex)})"]
        when :boolean
          ["(int) (#{emit(argument, :boolean)})"]
        else
          [emit(argument, argument.type)]
        end
      end

      # The literal parts of the format, spelled the way C spells a string.
      def c_string (text)
        text.gsub(/[\\"\n\t\r\e\0]/,
                  "\\" => "\\\\", "\"" => "\\\"", "\n" => "\\n",
                  "\t" => "\\t", "\r" => "\\r", "\e" => "\\033",
                  "\0" => "\\0")
      end

      # Reading outside an array can be made harmless -- read cell zero and
      # report -- but writing outside it cannot: the report would arrive after
      # the damage.  So a scatter works its positions out first, and writes
      # only if every one of them is inside.
      #
      # Each position carries the text of the extent it is tested against
      # rather than an array and an axis to look one up from.  An operand's
      # extent is a variable the kernel was handed, and there are extents that
      # are not one of those; what the test needs is the text either way.
      def guarded (write, indent)
        positions = scattered_positions(write)
        return yield(indent) if positions.empty?

        lines = "#{indent}{\n"
        # Held by axis as well as by node: an axis whose length the kernel
        # works out is tested here even where the position is an index, and
        # an index is not a node the reference can look itself up by.
        held = {}
        positions.each_with_index do |(temporary, node, _extent), axis|
          lines << "#{indent}  const int64_t #{temporary} = #{emit(node, :int64)};\n"
          @position_temporaries[node] = temporary
          held[positions_axis(write, axis)] = temporary
        end
        @guarded_axes[write] = held
        test = positions.map { |temporary, _node, extent|
          "#{temporary} >= 0 && #{temporary} < #{extent}"
        }.join(" && ")
        lines << "#{indent}  if ( #{test} ) {\n"
        lines << yield("#{indent}    ")
        lines << "#{indent}  } else {\n"
        lines << "#{indent}    if ( #{error_argument} ) *#{error_argument} = 2;\n"
        lines << "#{indent}  }\n"
        lines << "#{indent}}\n"
        positions.each { |_, node, _| @position_temporaries.delete(node) }
        @guarded_axes.delete(write)
        lines
      end

      # Which axis the nth guarded position belongs to.
      def positions_axis (write, nth)
        guarded_axes_of(write).fetch(nth)
      end

      def guarded_axes_of (write)
        write_subscripts(write).each_with_index.filter_map { |(index, offset), axis|
          axis if guarded_axis?(write, index, offset, axis)
        }
      end

      # [temporary, position, extent text] for each axis of a write that is
      # addressed at a position only the running kernel knows.
      def scattered_positions (write)
        subscripts = write_subscripts(write)
        subscripts.each_with_index.filter_map { |(index, offset), axis|
          # An axis whose length the kernel works out has nothing that was
          # settled as the block was read -- a number, an index, an index
          # with an offset, all of them -- so every write onto one works its
          # position out here and is tested before it lands.
          next unless guarded_axis?(write, index, offset, axis)
          position = if index.nil? && offset.is_a?(Node) then offset
                     elsif index.nil? then IntegerLiteral.new(offset)
                     elsif offset.is_a?(Node) then offset
                     else index_position_node(index, offset)
                     end
          [next_temporary("position"), position, write_extent(write, axis)]
        }
      end

      # `k`, `k + 1`: the position an index and its offset stand for, as a
      # node, so that a write onto an axis the kernel sized can work it out
      # into a temporary and test it the way a scatter does.
      def index_position_node (index, offset)
        read = IndexVariable.new(index, 0)
        read.type = :int64
        return read if offset.zero?
        built = BinaryOperation.new(offset.negative? ? :- : :+, read,
                                    IntegerLiteral.new(offset.abs))
        built.type = :int64
        built
      end

      def sized_at_runtime? (write, axis)
        write.respond_to?(:shape) && !write.shape.fetch(axis).is_a?(Integer)
      end

      def guarded_axis? (write, index, offset, axis)
        return true if sized_at_runtime?(write, axis)
        index.nil? && offset.is_a?(Node) && !Analyzer.fixed_subscript?(offset)
      end

      # The extent an axis of a write is tested against.  An operand's is a
      # variable the kernel was handed; an array the body made carries the
      # length the block wrote, and there is no variable to name.
      def write_extent (write, axis)
        case write
        when LocalArrayWrite, LocalArrayMaskWrite
          local_array_extent_text(write, axis)
        else extent_name(write.array, axis)
        end
      end

      # `out[i] = UNDEF` marks the cell missing.  The bytes underneath are out
      # of contract, so there is nothing to store into them.
      def emit_mask_only_write (write, indent)
        "#{indent}#{cell_reference(write.array, write_subscripts(write), :mask)} = 1;\n"
      end

      # The loop a reduction runs in, inside one cell of the outer loops.
      #
      # A failure that reports and carries on -- a division handed back a
      # zero, a computed index handed back cell 0 -- is stopped here, at the
      # head of the next pass, in a function as in a kernel.  The flag is
      # spelled three ways: a kernel's slot, the flag standing in a function's
      # own object, and the pointer a pasted body is handed, which a kernel
      # passes as null under a masked cell and so is asked about first.
      #
      # Called once the loop's body is emitted, since the body is what says
      # whether there is anything to report.
      def inner_loop_guard (indent)
        return "" unless @body_reports
        flag = if !@in_function then "*error"
               elsif @error_parameter then "#{ERROR_FLAG} && *#{ERROR_FLAG}"
               else ERROR_FLAG
               end
        "#{indent}  if ( #{flag} ) break;\n"
      end

      # The same shape the bounded loop gets, minus the counter -- including
      # the guard, so a `raise` inside a `while` stops it at the pass that
      # raised rather than running the condition once more.
      def emit_while (loop_node, indent)
        # A loop entered on a value read from a missing cell is in the same
        # position a branch taken on one is: it was decided by bytes that mean
        # nothing, so what it writes inherits that.  The carrying is the
        # branch's, spelled the same way, because it is the same rule.
        #
        # What is not the same is what running on those bytes can cost.  A
        # branch on garbage takes the wrong arm and finishes; a `while` on
        # garbage can fail to finish at all, since the garbage is what decides
        # how many passes there are.  Skipping the loop instead was the other
        # candidate and is worse: the locals would keep their pre-loop values
        # and a write after the loop carries no mask, so a missing cell would
        # buy a wrong answer quietly rather than a slow one loudly.  A kernel
        # over masked data whose loop bound comes from a cell should say so --
        # `if a[i] == UNDEF` -- which is the same advice masked arithmetic
        # already gets.
        outer = @carried_masks
        @carried_masks =
          @masked ? (outer + [emit_mask(loop_node.condition)]).uniq : outer

        condition = emit(loop_node.condition, :boolean)
        body = loop_node.statements.map { |statement|
          emit_statement(statement, indent + "  ")
        }.join
        @carried_masks = outer
        "#{indent}while (#{condition}) {\n" + inner_loop_guard(indent) +
          body + "#{indent}}\n"
      end

      def emit_inner_loop (loop_node, indent)
        accumulation = reduction_accumulation(loop_node)
        return emit_split_reduction(loop_node, accumulation, indent) if accumulation

        index = loop_node.index
        step = loop_node.step
        inner = indent + "  "
        prelude, from, trips = loop_trips(loop_node, inner)
        count = "#{index}__t"
        body = local_declarations(loop_node, inner + "  ") +
               loop_node.statements.map { |statement|
                 emit_statement(statement, inner + "  ")
               }.join
        "#{indent}{\n" + prelude +
          "#{inner}for (uint64_t #{count} = 0; #{count} < #{trips}; #{count}++) {\n" \
          "#{inner}  int64_t #{index} = (int64_t) ((uint64_t) #{from} + " \
          "#{count} * (uint64_t) INT64_C(#{step}));\n" +
          inner_loop_guard(inner) + body + "#{inner}}\n" + "#{indent}}\n"
      end

      # How many passes a loop makes, counted before it starts and in uint64.
      # Counting by comparing the index with the end overflows at the ends of
      # int64: an inclusive range ends at its last index plus one, and
      # `(MAX-2..MAX).each` ended at MAX + 1, which is no int64 at all.  The
      # analyzer writes an inclusive end, and a `step` loop's end, as that
      # plus or minus one; read back here, the last index is used as it is.
      #
      # Returns [the C declaring the first index, the end and the count,
      # the first index's C name, the count's C name].
      def loop_trips (loop_node, inner)
        index = loop_node.index
        step = loop_node.step
        stride = step.abs
        to = loop_node.to
        last = to.is_a?(BinaryOperation) &&
               to.operator == (step.positive? ? :+ : :-) &&
               to.right.is_a?(IntegerLiteral) && to.right.value == 1 ? to.left : nil
        from_name, end_name, trips_name = "#{index}__from", "#{index}__end", "#{index}__trips"
        ahead = step.positive? ? "(uint64_t) #{end_name} - (uint64_t) #{from_name}" :
                                 "(uint64_t) #{from_name} - (uint64_t) #{end_name}"
        trips =
          if last
            reached = step.positive? ? "#{from_name} <= #{end_name}" : "#{from_name} >= #{end_name}"
            "(#{reached}) ? (#{ahead}) / #{stride}u + 1 : 0"
          else
            reached = step.positive? ? "#{from_name} < #{end_name}" : "#{from_name} > #{end_name}"
            "(#{reached}) ? (#{ahead} - 1) / #{stride}u + 1 : 0"
          end
        prelude =
          "#{inner}const int64_t #{from_name} = #{emit(loop_node.from, :int64)};\n" \
          "#{inner}const int64_t #{end_name} = #{emit(last || to, :int64)};\n" \
          "#{inner}const uint64_t #{trips_name} = #{trips};\n"
        [prelude, from_name, trips_name]
      end

      # The loop is a reduction when its whole body is one local folding a
      # term into itself with an associative operator, and that local was
      # already live when the loop began.  Anything else -- a second
      # statement, a branch, a term that reads the accumulator twice -- is not
      # a fold and keeps the serial loop.
      #
      # Returns [accumulator, operator, term], or nil.
      def reduction_accumulation (loop_node)
        return nil unless @reassociate
        # A masked accumulator carries a mask beside its value, and a partial
        # sum would need one each.  Left out rather than half-done.
        return nil if @masked
        # The split walks the index a round at a time from one end, so it is
        # written for a loop that counts by one.  A stride or a downward
        # sweep keeps the serial loop -- which costs nothing that was there
        # before, those loops having been unwritable until now.
        return nil unless loop_node.step == 1
        return nil unless loop_node.statements.size == 1

        assignment = loop_node.statements.first
        return nil unless assignment.is_a?(Assignment)
        local = assignment.local
        # Live when this loop was entered, at this type and binding, so the
        # fold continues a value rather than starting one.
        return nil unless loop_node.entering&.[](assignment.name) ==
                          [assignment.type, assignment.binding]

        expression = assignment.expression
        return nil unless expression.is_a?(BinaryOperation)
        operator = expression.operator
        return nil unless licensed_fold?(operator, assignment.type)

        # Short of one full round the chains never run, and their setup is
        # all the loop would pay for them.  Where the extent is written out,
        # that is known here and costs nothing to act on; where it is a value
        # the kernel is handed, it is not, and a runtime test for it was
        # measured and bought less than it cost.
        return nil if literal_extent(loop_node)&.<(PARTIAL_ACCUMULATORS)

        left, right = expression.left, expression.right
        if accumulator?(left, local) && !mentions_local?(right, local)
          [assignment, operator]
        elsif accumulator?(right, local) && !mentions_local?(left, local)
          [assignment, operator]
        end
      end

      def literal_extent (loop_node)
        from, to = loop_node.from, loop_node.to
        return nil unless from.is_a?(IntegerLiteral) && to.is_a?(IntegerLiteral)
        to.value - from.value
      end

      # Addition is taken in double and in complex; a complex sum is
      # componentwise in both Ruby and C, so partial sums add the same way.
      # Multiplication is taken in double only -- Ruby multiplies two
      # Complexes its own way, and combining partial products would have to
      # go through that rather than through C's operator.
      def licensed_fold? (operator, type)
        case operator
        when :+ then type == :double || type == :complex
        when :* then type == :double
        end
      end

      # `local` is [name, binding]: the variable, not how it is spelled.
      def accumulator? (node, local)
        node.is_a?(LocalRead) && node.local == local
      end

      def mentions_local? (node, local)
        return true if accumulator?(node, local)
        node.children.any? { |child| mentions_local?(child, local) }
      end

      # The fold, run as PARTIAL_ACCUMULATORS chains instead of one, with the
      # cells that do not fill a round left to a serial tail.
      #
      # The incoming value rides in the first chain and the rest start from
      # the operator's identity, so it is folded in exactly once.  Each chain
      # keeps the term's own operand order -- what is licensed here is the
      # order the *iterations* are grouped in, not the order within one.
      # `k++`, `k--`, or the stride written out.
      def stride_step (index, step)
        case step
        when 1  then "#{index}++"
        when -1 then "#{index}--"
        else step.positive? ? "#{index} += #{step}" : "#{index} -= #{-step}"
        end
      end

      def emit_split_reduction (loop_node, accumulation, indent)
        assignment, operator = accumulation
        name  = local_c_name(assignment.name, assignment.binding)
        type  = assignment.type
        index = loop_node.index
        base  = "#{index}__base"
        # A lane belongs to the accumulator, so its C name comes the way every
        # local's does.
        lanes = (0...PARTIAL_ACCUMULATORS).map { |lane|
          local_c_name(assignment.name, assignment.binding, lane)
        }
        identity = (operator == :* ? ONES : ZEROES).fetch(type)

        inner = indent + "  "
        prelude, from, trips = loop_trips(loop_node, inner)
        text  = "#{indent}{\n" + prelude
        text += "#{inner}uint64_t #{base} = 0;\n"
        text += "#{inner}#{COMPUTATION_C_TYPES.fetch(type)} #{lanes.first} = #{name}" +
                lanes.drop(1).map { |lane| ", #{lane} = #{identity}" }.join + ";\n"
        rounds = lanes.each_with_index.map { |lane, offset|
          term = lane_expression(assignment.expression, assignment.local, offset)
          "#{inner}  {\n" \
          "#{inner}    const int64_t #{index} = (int64_t) ((uint64_t) #{from} + #{base} + #{offset});\n" \
          "#{inner}    #{lane} = #{emit(term, type)};\n" \
          "#{inner}  }\n"
        }.join
        text += "#{inner}for (; #{trips} - #{base} >= #{PARTIAL_ACCUMULATORS}; " \
                "#{base} += #{PARTIAL_ACCUMULATORS}) {\n"
        text += inner_loop_guard(inner) + rounds
        text += "#{inner}}\n"
        text += "#{inner}#{name} = #{combine_partials(lanes, operator)};\n"
        tail = emit_statement(assignment, inner + "    ")
        text += "#{inner}for (; #{base} < #{trips}; #{base}++) {\n"
        text += "#{inner}  const int64_t #{index} = (int64_t) ((uint64_t) #{from} + #{base});\n"
        text += inner_loop_guard(inner) + tail
        text += "#{inner}}\n"
        text + "#{indent}}\n"
      end

      # The same term, folding into one chain instead of into the
      # accumulator.  The accumulator appears once and at the top, which is
      # what reduction_accumulation checked, so only that operand moves.
      def lane_expression (expression, local, lane)
        operands = [expression.left, expression.right].map { |operand|
          next operand unless accumulator?(operand, local)
          read = LocalRead.new(operand.name, operand.location)
          read.binding = operand.binding
          read.lane = lane
          read.type = operand.type
          read
        }
        term = BinaryOperation.new(expression.operator, *operands,
                                   expression.location)
        term.type = expression.type
        term
      end

      # Pairwise, so that the chains meet in a tree rather than in a line.
      def combine_partials (lanes, operator)
        terms = lanes
        while terms.size > 1
          terms = terms.each_slice(2).map { |left, right|
            right ? "(#{left} #{operator} #{right})" : left
          }
        end
        terms.first
      end

      # `if` in statement position.  A branch not taken writes nothing, so the
      # cell keeps both its value and its mask -- which is what the same `if`
      # would do in Ruby.
      def emit_branch (branch, indent)
        # A branch taken on a value read from a missing cell was decided by
        # bytes that mean nothing, so what it writes inherits that.  A branch
        # taken on `a[i] == UNDEF` was not.
        outer = @carried_masks
        @carried_masks = @masked ? (outer + [emit_mask(branch.condition)]).uniq : outer

        text = "#{indent}if ( #{emit(branch.condition, :boolean)} ) {\n"
        text += branch.consequent.map { |statement|
          emit_statement(statement, indent + "  ")
        }.join
        unless branch.alternative.empty?
          text += "#{indent}} else {\n"
          text += branch.alternative.map { |statement|
            emit_statement(statement, indent + "  ")
          }.join
        end
        @carried_masks = outer
        text + "#{indent}}\n"
      end

      def emit_assignment (assignment, indent)
        name = local_c_name(assignment.name, assignment.binding)
        type = assignment.type

        # A local carries a mask alongside its value, so that reading it later
        # is the same as reading what it was computed from -- and, as a cell
        # written here would, the masks of the branches this assignment stands
        # in.  An `if` or a `while` taken on a missing cell was decided by
        # bytes that mean nothing, so what it writes means nothing either,
        # wherever it writes it.  Without this the rule held for
        # `out[i] = 1.0` and not for `v = 1.0; out[i] = v`, which is the
        # spelling a search over a row takes.
        mask = if @masked
                 "#{indent}#{local_mask_name(name)} = " \
                 "#{combine_masks(@carried_masks + [emit_mask(assignment.expression)])};\n"
               else
                 ""
               end

        if assignment.expression.is_a?(Conditional)
          emit_conditional_statement(assignment.expression, name, type, indent) + mask
        else
          "#{indent}#{name} = #{emit(assignment.expression, type)};\n" + mask
        end
      end

      # Masked data is out of contract -- a kernel may compute anything into a
      # masked cell -- so the value is computed for every cell and only the
      # mask is reconciled.  That is what lets the loop stay branchless.
      #
      # The one thing that cannot simply be computed and discarded is an
      # integer division by zero, which would be reported even though the
      # cell it feeds is masked.  So the mask is settled first and gates the
      # report.
      # Where a write lands.  Normally the cell the outer indices are on; a
      # contraction into a fixed cell says so with a constant subscript.
      def write_subscripts (write)
        subscripts = write.subscripts if write.respond_to?(:subscripts)
        subscripts || @analyzer.index_names.map { |name| [name, 0] }
      end

      # `sum(w)` / `min(w)` / `max(w)`: a call to a helper in the preamble.
      #
      # A call rather than a loop unrolled at the statement, because these
      # stand in expressions -- `max(w) - min(w)` is one line with two of them
      # -- and an expression has nowhere to put a loop.  What it costs is
      # nothing: the helper is `static inline` and the length is a literal, so
      # the compiler has the same code in front of it either way.
      def intrinsic_reference (node)
        need(node.intrinsic, node.storage, nil)
        "#{intrinsic_helper_name(node.intrinsic, node.storage)}" \
        "(#{local_c_name(node.name, node.binding)}, " \
        "#{local_array_extent_text(node, 0)})"
      end

      # A length the kernel works out cannot choose a network -- the choice
      # is made as the C is written and a network is a fixed run of
      # comparators -- so it sorts by the helper that takes its length as an
      # argument, which is the insertion sort.
      def emit_intrinsic_statement (statement, indent)
        cells = statement.shape.first
        name = local_c_name(statement.name, statement.binding)
        # One cell is in order already, and a network of no comparators is
        # nothing to call.
        return "" if cells == 1
        unless cells.is_a?(Integer)
          need(:sort, statement.storage, nil)
          return "#{indent}#{intrinsic_helper_name(:sort, statement.storage)}" \
                 "(#{name}, #{local_array_extent_text(statement, 0)});\n"
        end
        if SortingNetworks.covers?(cells)
          need(:sort, statement.storage, cells)
          "#{indent}#{intrinsic_helper_name(:sort, statement.storage)}" \
          "_#{cells}(#{name});\n"
        else
          need(:sort, statement.storage, nil)
          "#{indent}#{intrinsic_helper_name(:sort, statement.storage)}" \
          "(#{name}, #{cells});\n"
        end
      end

      def intrinsic_helper_name (intrinsic, storage)
        "carray_jit_#{intrinsic}_#{storage}"
      end

      # What the preamble has to write out.  A list used as a set, the way
      # `@clamp_types` and `@gamma_types` are, so that two sorts of one type
      # and length are one helper.
      def need (intrinsic, storage, cells)
        entry = [intrinsic, storage, cells]
        @intrinsic_needs << entry unless @intrinsic_needs.include?(entry)
      end

      # `w = CArray.float64(9)` where the statement stands.  The declaration is
      # at the head of the block; what is left here is what Ruby does at this
      # line, which for the zeroed spellings is a fresh array of zeros.
      #
      # `sizeof` rather than a byte count written out: the length is already
      # in the declaration, and one place for it is one place to be wrong.
      # The shadow is cleared with the cells, and a cleared shadow byte is
      # "not missing": a fresh array in Ruby holds zeros, which are values
      # that are there.  The `empty` spelling says nothing about either, so
      # its shadow is whatever the stack held -- the same bargain its cells
      # are under, and the same promise the block made by writing `empty`.
      def emit_local_array_clearing (declaration, indent)
        return "" unless declaration.zeroed
        name = local_c_name(declaration.name, declaration.binding)
        # `sizeof` answers for an array and not for a pointer, so one the
        # kernel allocated is cleared by the count it was allocated with.
        if declaration.heap
          cells = local_array_cells_text(name, declaration.shape)
          bytes = "sizeof(#{storage_c_type(declaration.storage)}) * " \
                  "(size_t) #{cells}"
          return "#{indent}memset(#{name}, 0, #{bytes});\n" +
            (@masked ?
               "#{indent}memset(#{local_mask_name(name)}, 0, " \
               "(size_t) #{cells});\n" : "")
        end
        "#{indent}memset(#{name}, 0, sizeof #{name});\n" +
          (@masked ?
             "#{indent}memset(#{local_mask_name(name)}, 0, " \
             "sizeof #{local_mask_name(name)});\n" : "")
      end

      # `w[k] = UNDEF`: the shadow byte alone.  The cell's bytes are out of
      # contract once it is marked, so there is nothing to store into them.
      def emit_local_array_mask_write (write, indent)
        "#{indent}#{local_array_reference(write, :mask)} = 1;\n"
      end

      def emit_local_array_write (write, indent)
        target = local_array_reference(write)
        expression = write.expression
        # A cell of a local array carries a mask beside it the way a scalar
        # local carries one beside its value, and by the same rule: what the
        # expression written into it carried, and the branches the write
        # stands in.  A write reached because a missing cell said so was
        # reached for no reason, whichever of the three it writes.
        masked = @masked ? combine_masks(@carried_masks + [emit_mask(write.expression)]) : nil
        mask = if @masked
                 "#{indent}#{local_array_reference(write, :mask)} = #{masked};\n"
               else
                 ""
               end
        if expression.is_a?(Conditional)
          temporary = next_temporary
          type = expression.type
          "#{indent}#{COMPUTATION_C_TYPES.fetch(type)} #{temporary};\n" +
            emit_conditional_statement(expression, temporary, type, indent) +
            "#{indent}#{target} = " \
            "#{cast_to_storage(temporary, type, write.storage, masked: masked)};\n" + mask
        else
          type = complex_storage_of_power(expression, write.storage) || expression.type
          value = cast_to_storage(emit(expression, type), type, write.storage, masked: masked)
          "#{indent}#{target} = #{value};\n" + mask
        end
      end

      # `w[(k) + 1]`, and for a rank above one the row-major offset with the
      # strides folded in -- the shape is written in the block, so they are
      # constants rather than numbers the kernel is handed.
      # `:mask` asks for the shadow byte beside the cell rather than the
      # cell: the same position, in the array beside it.  It reports no index
      # of its own, for the reason a captured array's mask read does not --
      # the value's read asks the same question a moment later, and one
      # report is the one the cell deserves.
      def local_array_reference (node, kind = :data)
        name = local_c_name(node.name, node.binding)
        name = local_mask_name(name) if kind == :mask
        terms = node.subscripts.each_with_index.map { |(index, offset), axis|
          position = local_array_position(node, index, offset, axis,
                                          reporting: kind != :mask)
          stride = local_array_stride_text(node, axis)
          stride == "1" ? position : "(#{position}) * #{stride}"
        }
        "#{name}[#{terms.join(' + ')}]"
      end

      # How long an axis of a local array is, as the C says it: the number
      # the block wrote, or the name the kernel worked the length out into.
      def local_array_extent_text (node, axis)
        extent = node.shape.fetch(axis)
        return extent.to_s if extent.is_a?(Integer)
        heap_extent_name(local_c_name(node.name, node.binding), axis)
      end

      # And how many cells it has altogether, for the allocation and the
      # clearing.
      def local_array_cells_text (variable, shape)
        return shape.inject(1, :*).to_s if literal_shape?(shape)
        heap_cells_name(variable)
      end

      # How far one step along an axis moves: the cells of every axis inside
      # it, which are numbers where the block wrote numbers and the lengths
      # the kernel worked out where it did not.
      def local_array_stride_text (node, axis)
        inner = node.shape[(axis + 1)..]
        return inner.inject(1, :*).to_s if literal_shape?(inner)
        inner.each_with_index.map { |extent, offset|
          extent.is_a?(Integer) ? extent.to_s :
            heap_extent_name(local_c_name(node.name, node.binding),
                             axis + 1 + offset)
        }.join(" * ")
      end

      # An axis the analyzer settled carries an index and a literal offset,
      # and the C says so with nothing around it.  One it could not settle
      # carries the expression, and the check is here.
      def local_array_position (node, index, offset, axis, reporting: true)
        settled = node.shape.fetch(axis).is_a?(Integer)
        # The write around this has already worked the position out and
        # tested it.
        guarded = @guarded_axes[node]
        return guarded.fetch(axis) if guarded&.key?(axis)
        if index.nil?
          return offset.to_s unless offset.is_a?(Node)
          # A position that is a number is settled against a length that is
          # one.  Against a length the kernel works out it is not: 3 is
          # inside an array of 4 cells and outside one of 2, so it is checked
          # where the cell is reached like any other.
          return emit(offset, :int64) if settled &&
                                         Analyzer.fixed_subscript?(offset)
          # A write has already worked this position out and tested it.
          held = @position_temporaries[offset]
          return held if held
          @uses_index_check = true
          return "carray_jit_index(#{emit(offset, :int64)}, " \
                 "#{local_array_extent_text(node, axis)}, " \
                 "#{reporting ? error_argument : '(int32_t *) 0'})"
        end
        # An index on an axis whose length the kernel works out was not
        # settled either: (a) had no number to compare the loop's reach
        # against, so the reach is tested here.
        unless settled
          @uses_index_check = true
          position = if offset.zero? then index.to_s
                     elsif offset.negative? then "#{index} - #{-offset}"
                     else "#{index} + #{offset}"
                     end
          return "carray_jit_index(#{position}, " \
                 "#{local_array_extent_text(node, axis)}, " \
                 "#{reporting ? error_argument : '(int32_t *) 0'})"
        end
        return index.to_s if offset.zero?
        offset.negative? ? "#{index} - #{-offset}" : "#{index} + #{offset}"
      end

      def emit_element_write (write, indent)
        unless @masked
          @masked_flag = nil
          return emit_value_write(write, indent)
        end

        flag = next_temporary("masked")
        lines = "#{indent}const uint8_t #{flag} = " \
                "#{combine_masks(@carried_masks + [emit_mask(write.expression)])};\n"
        lines += "#{indent}#{cell_reference(write.array, write_subscripts(write), :mask)} = " \
                 "#{flag};\n"
        @masked_flag = flag
        lines += emit_value_write(write, indent)
        @masked_flag = nil
        lines
      end

      # The mask of an expression, built the same shape as the expression.
      #
      # A flat union of everything the expression touches would be wrong for a
      # conditional: `cond ? 0.0 : a[i]` does not read `a[i]` when the
      # condition holds, and Ruby's answer there is not missing.  So the
      # conditional's mask is conditional too.
      def emit_mask (node)
        case node
        when ElementRead
          cell_reference(node.array, node.subscripts, :mask)
        when LocalRead
          local_mask_name(local_c_name(node.name, node.binding, node.lane))
        when LocalArrayRead
          local_array_reference(node, :mask)
        when Conditional
          branches = "#{emit(node.condition, :boolean)} ? " \
                     "#{emit_mask(node.consequent)} : #{emit_mask(node.alternative)}"
          combine_masks([emit_mask(node.condition), "(#{branches})"])
        when IntegerLiteral, FloatLiteral, IndexVariable, CaptureRead, MaskTest,
             LocalArrayMaskTest, PointerTest, BoundsValue, ZeroLike
          "0"
        else
          combine_masks(node.children.map { |child| emit_mask(child) })
        end
      end

      def combine_masks (parts)
        present = parts.reject { |part| part == "0" }.uniq
        return "0" if present.empty?
        present.size == 1 ? present.first : "(#{present.join(' | ')})"
      end

      def local_mask_name (name)
        "#{name}__mask"
      end

      def emit_value_write (write, indent)
        target = cell_reference(write.array, write_subscripts(write))
        expression = write.expression
        if expression.is_a?(Conditional)
          temporary = next_temporary
          type = expression.type
          "#{indent}#{COMPUTATION_C_TYPES.fetch(type)} #{temporary};\n" +
            emit_conditional_statement(expression, temporary, type, indent) +
            "#{indent}#{target} = " \
            "#{cast_to_storage(temporary, type, array_storage(write.array))};\n"
        else
          storage = array_storage(write.array)
          real = REAL_STORAGE_TYPES[storage]
          if real && rounded_real?(expression, real)
            return "#{indent}#{target} = #{emit(expression, real)};\n"
          end
          type = complex_storage_of_power(expression, storage) || expression.type
          value = cast_to_storage(emit(expression, type), type, storage)
          "#{indent}#{target} = #{value};\n"
        end
      end

      # A real power stored in a complex cell is read as complex; see
      # complex_read_power?.
      COMPLEX_STORAGE_TYPES = { "cmplx128" => :complex, "cmplx64" => :float_complex }.freeze

      def complex_storage_of_power (expression, storage)
        type = COMPLEX_STORAGE_TYPES[storage]
        type if type && complex_read_power?(expression, type)
      end

      # A float cell, by what it computes in: the storage a rounding written
      # straight into keeps as a real number (see #rounded_real?).
      REAL_STORAGE_TYPES = { "float64" => :double, "float32" => :float }.freeze

      # A conditional in statement position becomes if/else rather than a
      # ternary; it reads far better when the branches are long.
      def emit_conditional_statement (node, target, type, indent)
        "#{indent}if ( #{emit(node.condition, :boolean)} ) {\n" \
        "#{indent}  #{target} = #{emit(node.consequent, type)};\n" \
        "#{indent}} else {\n" \
        "#{indent}  #{target} = #{emit(node.alternative, type)};\n" \
        "#{indent}}\n"
      end

      # What a cell is held in, and the casts between that and the type the
      # kernel computes in.
      #
      # Each is asked about a storage type rather than about an array's name.
      # An operand's storage type is looked up under its name, but not every
      # array a body reaches is an operand -- so a helper that did the lookup
      # itself could only answer for the ones that are, and the answer for
      # anything else would be a KeyError out of the middle of code
      # generation.  The name that has one is looked up by #array_storage at
      # the call site.
      def storage_c_type (storage)
        STORAGE_C_TYPES.fetch(storage)
      end

      # ---- the intrinsics, written into the preamble ----

      # The accumulator `min` and `max` start from over an integer array,
      # where starting at the limit of the type rather than at the first cell
      # saves asking whether a cell has been seen yet.  A floating array
      # starts at NaN instead, which any number displaces -- see
      # #intrinsic_fold_helper.
      INTRINSIC_LIMITS = {
        :int64  => ["INT64_MAX", "INT64_MIN"],
        :uint64 => ["UINT64_MAX", "0"],
      }.freeze

      def computation_c_type_of (storage)
        COMPUTATION_C_TYPES.fetch(TypeAssignment.storage_type(storage))
      end

      def floating_storage? (storage)
        type = TypeAssignment.storage_type(storage)
        [:float, :double].include?(type)
      end

      def intrinsic_helpers
        return "" if @intrinsic_needs.empty?
        text = +""
        %i[sum min max].each do |intrinsic|
          @intrinsic_needs.select { |kind, _, _| kind == intrinsic }
                          .map { |_, storage, _| storage }.uniq.each do |storage|
            text << intrinsic_fold_helper(intrinsic, storage)
          end
        end
        sorted = @intrinsic_needs.select { |kind, _, _| kind == :sort }
        sorted.map { |_, storage, _| storage }.uniq.each do |storage|
          text << intrinsic_order_helper(storage)
        end
        sorted.each do |_, storage, cells|
          text << (cells ? intrinsic_network_helper(storage, cells)
                         : intrinsic_insertion_helper(storage))
        end
        text
      end

      def intrinsic_fold_helper (intrinsic, storage)
        cell = storage_c_type(storage)
        result = computation_c_type_of(storage)
        type = TypeAssignment.storage_type(storage)
        if intrinsic == :sum
          return <<~C
            /* `sum(w)`, added in index order from the first cell: what the
               same loop written out in Ruby adds, in the same order, so the
               last bit is the same one.  No partial sums -- a local array is
               small enough that splitting buys nothing and would change the
               answer. */
            static inline #{result}
            carray_jit_sum_#{storage} (const #{cell} *w, int64_t n)
            {
              #{result} total = 0;
              for ( int64_t k = 0; k < n; k++ ) total += w[k];
              return total;
            }

          C
        end
        if floating_storage?(storage)
          comparison = intrinsic == :min ? "<" : ">"
          return <<~C
            /* `#{intrinsic}(w)`, which is what CArray's own #{intrinsic} answers.
               A cell takes the accumulator only by beating it outright, or by
               being a number where the accumulator is still NaN: so a NaN is
               skipped wherever it stands, an array of nothing but NaN comes
               back NaN, and of two cells that compare equal the first is kept
               -- which is how CArray keeps 0.0 or -0.0, whichever came first.
               fmin and fmax answer the same but for that: C leaves which zero
               they give up to the library.  Starting at NaN is what lets the
               first cell in take the accumulator without a seen-yet test. */
            static inline #{result}
            carray_jit_#{intrinsic}_#{storage} (const #{cell} *w, int64_t n)
            {
              #{result} best = NAN;
              for ( int64_t k = 0; k < n; k++ ) {
                if ( w[k] #{comparison} best || best != best ) best = w[k];
              }
              return best;
            }

          C
        end
        limit = INTRINSIC_LIMITS.fetch(type)[intrinsic == :min ? 0 : 1]
        comparison = intrinsic == :min ? "<" : ">"
        <<~C
          /* `#{intrinsic}(w)`, which is what CArray's own #{intrinsic} answers.
             An integer type has no NaN, so the limit this starts from is only
             ever an answer for an array with no cells. */
          static inline #{result}
          carray_jit_#{intrinsic}_#{storage} (const #{cell} *w, int64_t n)
          {
            #{result} best = #{limit};
            for ( int64_t k = 0; k < n; k++ ) best = (w[k] #{comparison} best) ? w[k] : best;
            return best;
          }

        C
      end

      # The order the two sorts put the cells in, in one place so that the
      # network and the loop cannot disagree about it.
      #
      # A NaN comes after every number and ties with another NaN, which makes
      # this a total preorder -- and a comparator network sorts under any of
      # those, so the finite cells come out ascending with the NaNs behind
      # them.  That is where CArray's own sort puts them.
      #
      # The min / max folds above skip a NaN, which drops a cell rather than
      # moving it.  A fold wants that; a sort has to put every cell somewhere.
      def intrinsic_order_helper (storage)
        cell = storage_c_type(storage)
        nan_term = floating_storage?(storage) ? " || (a != a && b == b)" : ""
        <<~C
          /* Whether `a` belongs after `b` once the cells are in order.#{
            floating_storage?(storage) ?
              "\n     A NaN belongs after every number, and two NaNs tie." : ""} */
          static inline int
          carray_jit_after_#{storage} (#{cell} a, #{cell} b)
          {
            return (b < a)#{nan_term};
          }

          /* One compare-exchange: the smaller of the two ends up in `low`.
             Written as two selects rather than a branch, so the sequence a
             network lays out has nothing in it to predict. */
          static inline void
          carray_jit_cx_#{storage} (#{cell} *low, #{cell} *high)
          {
            #{cell} a = *low, b = *high;
            int swap = carray_jit_after_#{storage}(a, b);
            *low = swap ? b : a;
            *high = swap ? a : b;
          }

        C
      end

      def intrinsic_network_helper (storage, cells)
        network = SortingNetworks.for(cells)
        pairs = network.map { |low, high|
          "  carray_jit_cx_#{storage}(&w[#{low}], &w[#{high}]);"
        }.join("\n")
        <<~C
          /* `sort(w)` for #{cells} cells: a comparator network, which is the
             same #{network.size} compare-exchanges every time in the same
             order -- no branch, nothing to predict, and the smallest number
             of comparisons known for this length. */
          static inline void
          carray_jit_sort_#{storage}_#{cells} (#{storage_c_type(storage)} *w)
          {
          #{pairs}
          }

        C
      end

      def intrinsic_insertion_helper (storage)
        cell = storage_c_type(storage)
        <<~C
          /* `sort(w)` past the length the networks cover: an insertion sort,
             which is a loop.  The tables would keep growing and what a
             network buys shrinks -- long before this there are more
             comparators than the machine has registers. */
          static inline void
          carray_jit_sort_#{storage} (#{cell} *w, int64_t n)
          {
            for ( int64_t k = 1; k < n; k++ ) {
              #{cell} value = w[k];
              int64_t j = k - 1;
              while ( j >= 0 && carray_jit_after_#{storage}(w[j], value) ) {
                w[j + 1] = w[j];
                j--;
              }
              w[j + 1] = value;
            }
          }

        C
      end

      # The storage type of an operand, by the name the block reached it by.
      def array_storage (array)
        @storage_types.fetch(array)
      end

      # A captured array's element type is matched at the call
      # (`address_buffer`), after the build, and raises before the kernel
      # runs.  Where the declaration spells the pointer differently from the
      # array's own, the address is cast to it, so that check is the one that
      # answers: gcc refuses an incompatible pointer at compile time where
      # clang only warns.  `long long *` is such a spelling for an int64
      # array, which the check accepts and gcc does not.  A body's own
      # pointer parameter is no captured array and is handed on as it is:
      # its type was declared in C.
      def emit_array_argument (argument, parameter)
        address = emit(argument, :address)
        return address unless @storage_types.key?(argument.array)
        own = "#{storage_c_type(array_storage(argument.array))} *"
        declared = parameter.decayed.sub(/\Aconst\s+/, "")
        declared == own ? address : "(#{parameter.decayed})#{address}"
      end

      # `masked` is the C of the written cell's mask, for a write whose mask
      # the error slot does not already know about: a missing cell holds
      # whatever was under its mask, which is no value to refuse.
      def cast_to_storage (text, type, storage, masked: nil)
        # Storing into a boolean array normalises: CArray's boolean is a byte
        # holding 0 or 1, and a kernel is not the place that invariant stops
        # being true.
        return "(uint8_t)((#{text}) ? 1 : 0)" if boolean_storage?(storage)
        target = storage_c_type(storage)
        return text if COMPUTATION_C_TYPES.fetch(type) == target
        if [:double, :float].include?(type) and STORE_BOUNDS.key?(storage)
          @store_types |= [storage]
          error = error_argument
          if masked and masked != "0"
            error = "(#{masked} ? (int32_t *) 0 : #{error})"
          end
          return "carray_jit_store_#{storage}(#{text}, #{error})"
        end
        "(#{target})(#{text})"
      end

      # The cast that takes a stored cell to the type the kernel computes in,
      # or nil where the two already agree.
      def widening_cast (storage, type)
        return nil if type == :boolean
        wanted = COMPUTATION_C_TYPES.fetch(type)
        return nil if storage_c_type(storage) == wanted
        "(#{wanted})"
      end

      def boolean_storage? (storage)
        storage == "boolean"
      end

      # A Ruby name is not always a C one: `Foo::TABLE` names one thing in
      # Ruby and nothing at all in C, so the qualified part is spelled with
      # underscores.  Every name that reaches the source goes through here.
      def c_name (name)
        name.to_s.gsub("::", "__")
      end

      # The identifier each name is written as where it is written on its own,
      # as a variable of the kernel's body.
      #
      # `c_name` is not enough there.  The kernel's own parameters are `data`,
      # `error`, `strides`, `bounds` -- ordinary words a block may perfectly
      # well have used for a capture -- and C keeps a list of its own;
      # `RESERVED_NAMES` is already both, and was already consulted for an
      # index.  A capture was not consulted about, and a block closing over
      # something called `data` compiled to C that redeclared the kernel's own
      # parameter.  A leading underscore is C's to reserve as well, which is
      # what the made-up names here start with.  And a C name that starts
      # `carray_jit_` is the generator's, whoever wrote it in Ruby.
      #
      # An index is refused for this rather than moved, because its name is
      # written in the block and read back in messages.  A capture's is not:
      # what it is called in the C is nobody's business, so it is moved out of
      # the way instead of the caller being asked to rename a variable in code
      # that has nothing to do with the kernel.
      #
      # Worked out for the whole kernel at once, because where a moved name
      # lands is not a question about that name alone: a block closing over
      # both `data` and `carray_jit_name_data` would otherwise have the first
      # move onto the second.  So every name that stays is claimed first, and
      # a move that would collide keeps going.
      #
      # Only a name that had to move moves, so the C a reader sees is what it
      # was.  A decorated name (`p_a`, `a_s0`, `m_a`) could not collide with a
      # parameter or a keyword and is left alone.
      def bare_names
        @bare_names ||= begin
          names = (@reals + @integers + @complexes + @unsigned_integers +
                   @address_arrays + @address_functions.keys).uniq
          taken = names.map { |name| c_name(name) }
          names.each_with_object({}) do |name, found|
            text = c_name(name)
            if RESERVED_NAMES.include?(name.to_sym) || text.start_with?("_") ||
               text.start_with?("carray_jit_")
              # Not the bare `carray_jit_` prefix: `carray_jit_error` is the
              # error flag, and a capture called `error` would land on it.
              text = "carray_jit_name_#{text}"
              text = "#{text}_" while taken.include?(text)
              taken << text
            end
            found[name] = text
          end
        end
      end

      def bare_name (name)
        bare_names.fetch(name) { c_name(name) }
      end

      # A parameter the body assigns is a local of the same name from the
      # top of the body on, so the C parameter it starts from goes under a
      # name of its own -- one only this generator writes.  Every other
      # name is what it always was.
      def parameter_c_name (name)
        return bare_name(name) unless @analyzer.assigned_parameters.include?(name.to_sym)
        "carray_jit_parameter_#{c_name(name)}"
      end

      # The names this generator writes of its own, beside the kernel's
      # parameters and C's keywords: every decoration of every array the
      # kernel reaches, at every axis it has, and a borrowed function's type.
      # All of them, whether or not this kernel ends up writing each one, so
      # that the set is settled before anything is emitted.
      def decorated_names
        @decorated_names ||=
          @arrays.flat_map { |array|
            [pointer_name(array), mask_pointer_name(array)] +
              (0...array_rank(array)).flat_map { |axis|
                [stride_name(array, axis), mask_stride_name(array, axis),
                 extent_name(array, axis)]
              }
          } + @address_functions.keys.map { |name| c_function_type_name(name) }
      end

      # Whether a name is one the generator writes, or could.  Everything it
      # makes up that is not a parameter, a keyword or a decoration has `__`
      # in it or starts `carray_jit_` -- the suffixes a local's bindings take,
      # an inner index's second name, the temporaries -- so those two are
      # taken whole.
      def generated_name? (text)
        RESERVED_NAMES.include?(text.to_sym) || text.include?("__") ||
          text.start_with?("carray_jit_") || decorated_names.include?(text)
      end

      # The C name of each local the block assigns, by its Ruby name.  A local
      # is ordinary Ruby and may be called anything, including a name the
      # generator writes -- `a_n0`, `error`, `int`, `x__2` -- and a local of
      # that name declared in the kernel's body hid what it named.  So it is
      # moved, to `carray_jit_name<K>_<name>`, K counting the moved locals from
      # 1 in the order the body first assigns them, so the C -- and the cache
      # key it is part of -- is the same every time.  One that does not
      # collide keeps the name the block gave it, which is what a reader of
      # the C looks for.
      #
      # The number is what keeps two moved locals apart once a suffix is on
      # them.  A Ruby identifier cannot start with a digit, so the digits after
      # `carray_jit_name` run to the next `_`, and a different K is a different
      # C name whatever `__2`, `__p0` or `__mask` follows.  A C name starting
      # `carray_jit_` is the generator's, so no capture is spelled like one.
      def local_c_names
        @local_c_names ||= begin
          moved = 0
          assigned_locals(@analyzer.body).uniq.to_h { |name|
            text = name.to_s
            text = "carray_jit_name#{moved += 1}_#{text}" if generated_name?(text)
            [name, text]
          }
        end
      end

      # Every name the body binds, in the order it first binds them.  An array
      # the body made is one of these: it is a local that happens to have
      # cells, and it is moved off the generator's own names for the same
      # reason and by the same numbering.
      def assigned_locals (node)
        own = case node
              when Assignment, LocalArrayDeclaration then [node.name]
              else []
              end
        own + node.children.compact.flat_map { |child| assigned_locals(child) }
      end

      # A local's C variable is its name, moved or not, and then what says
      # which of its variables: `__2` for its second binding, `__p0` for a
      # partial accumulator of a split fold -- `carray_jit_name_error__2`.
      def local_c_name (name, binding, lane = nil)
        local_c_names.fetch(name) + (binding == 1 ? "" : "__#{binding}") +
          (lane ? "__p#{lane}" : "")
      end

      # An index is refused where a local is moved: its name is the block's
      # text, and the messages speak of it.  The parameters and C's keywords
      # were refused as the block was read; what is refused here needed the
      # arrays first.
      def refuse_generated_indices
        taken = @analyzer.index_names.select { |name| generated_name?(c_name(name)) }
        return if taken.empty?
        raise Unsupported.new(
          "#{taken.map { |name| "`#{name}`" }.join(', ')} " \
          "#{taken.size == 1 ? 'is a name' : 'are names'} the kernel's own C " \
          "uses, so #{taken.size == 1 ? 'it cannot be an index' : 'they cannot be indices'}")
      end

      def pointer_name (array)
        "p_#{c_name(array)}"
      end

      # The block's own name for the function, with the typedef beside it.
      def c_function_type_name (name)
        "#{c_name(name)}_fn_t"
      end

      def extent_name (array, axis)
        "#{c_name(array)}_n#{axis}"
      end

      # An error reported from a cell whose mask is already set is not one the
      # caller asked about: the value there is out of contract.
      # A kernel is handed a place to report through; a compiled function is
      # not, having only the signature its declaration gave it.  So the
      # object carries one of its own -- a single exported int the helpers
      # write the same code into -- and `CFunction#call` reads it and raises
      # what the kernel raises.  Nothing in the C reaches Ruby to do it: the
      # function still returns a number and touches no Ruby value, which is
      # what lets its address be handed to a library, or called off the GVL.
      # The widths `clamp` is emitted for: the suffix its helper takes, the C
      # type, and whether that type has a NaN to refuse.
      CLAMP_C_TYPES = {
        :double => ["double", "double", true],
        :float  => ["float", "float", true],
        :int64  => ["int64", "int64_t", false],
        :uint64 => ["uint64", "uint64_t", false],
      }.freeze

      # The widths `Math.gamma` is emitted for: the helper's suffix, the C
      # type, and the C function it falls through to.
      GAMMA_C_TYPES = {
        :double => ["double", "double", "tgamma", "modf"],
        :float  => ["float", "float", "tgammaf", "modff"],
      }.freeze

      # Ruby answers `Math.gamma` for a small whole number from a table of
      # exact values rather than from tgamma, so the table is written into
      # the C -- filled from the Ruby that is compiling, the way `Math::PI`
      # is emitted as the double Ruby would have used.  Its length is Ruby's
      # own: the table covers 1 through 23, and tgamma has the rest.
      GAMMA_TABLE_LIMIT = 23

      ERROR_FLAG = "carray_jit_error"

      # The storage class the flag and the hook beside it are declared with.
      # C11's, which is what every compiler this gem drives is given; MSVC's
      # `__declspec(thread)` is not written here because the build flags are
      # already gcc's and cl has never been one of them.
      THREAD_LOCAL = "_Thread_local ".freeze

      # A computation type this generator has no C for.  Nothing reaches here
      # today -- every type TypeAssignment can assign is named at each of the
      # sites that calls this -- and that is the point: a type added later
      # stops here rather than falling into whichever branch happened to be
      # last, which for `abs`, `%` and `**` alike was the one for doubles.
      def unhandled_type (node, what)
        raise Error, "`#{what}` has no C for a #{node.type} -- this compiler " \
                     "gained a computation type without gaining the code that " \
                     "emits it"
      end

      def error_argument
        # Asking for the slot is what says this body can report, and every
        # place that can -- a checked subscript, the division helpers, a
        # `raise`, a pasted function that takes the flag -- asks here.  So the
        # loops around it learn it from the statements they hold, which are
        # emitted before the loop's guard is written.  A function's loops ask
        # too: they stop on its flag the way a kernel's stop on the slot.
        @body_reports = true
        if @in_function
          @uses_error_flag = true
          # A pasted body reports into the kernel's slot, which reaches it as
          # a parameter; a standalone one into the flag in its own object.
          return @error_parameter ? ERROR_FLAG : "&#{ERROR_FLAG}"
        end
        @masked_flag ? "(#{@masked_flag} ? (int32_t *) 0 : error)" : "error"
      end


      def stride_name (array, axis)
        "#{c_name(array)}_s#{axis}"
      end

      def mask_pointer_name (array)
        "m_#{c_name(array)}"
      end

      def mask_stride_name (array, axis)
        "#{c_name(array)}_ms#{axis}"
      end

      def index_expression (array, axis, index, offset, reporting: true)
        if index.nil?
          # A pinned axis carries either a plain position or the expression
          # that computes one -- and where that expression is one only the
          # running kernel can work out, the position is checked here.
          return offset.to_s unless offset.is_a?(Node)
          return emit(offset, :int64) if Analyzer.fixed_subscript?(offset)
          # A scatter has already worked this position out and checked it.
          held = @position_temporaries[offset]
          return held if held
          @uses_index_check = true
          return "carray_jit_index(#{emit(offset, :int64)}, " \
                 "#{extent_name(array, axis)}, " \
                 "#{reporting ? error_argument : '(int32_t *) 0'})"
        end
        # A walked one may carry an expression too: `a[i - window]` reads the
        # offset out of the kernel's integer arguments.
        return "#{index} + (#{emit(offset, :int64)})" if offset.is_a?(Node)
        return index.to_s if offset.zero?
        plain = offset.negative? ? "#{index} - #{-offset}" : "#{index} + #{offset}"
        return plain unless bordered_read?(array)
        case @border
        when :clamp
          @uses_clamp = true
          "carray_jit_clamp(#{plain}, #{extent_name(array, axis)})"
        when :wrap
          @uses_wrap = true
          "carray_jit_wrap(#{plain}, #{extent_name(array, axis)})"
        else
          # `:zero` leaves the position alone and answers 0 instead of
          # reading, which is the reference's business rather than the
          # index's -- see cell_reference.
          plain
        end
      end

      # True for a read this body has to answer for: a window's, while the
      # frame is being emitted.  The result array is written at the cell and
      # reaches nowhere, so it is never one of these.
      def bordered_read? (array)
        @bordering && @analyzer.windows.include?(array)
      end

      # Where the window has to be for there to be a cell to read: one test
      # per axis it reaches away from the cell on, and none for an axis it
      # sits still on.
      def inside_tests (array, subscripts)
        subscripts.each_with_index.filter_map { |(index, offset), axis|
          next if index.nil? || !offset.is_a?(Integer) || offset.zero?
          position = index_expression(array, axis, index, offset)
          "(#{position}) >= 0 && (#{position}) < #{extent_name(array, axis)}"
        }
      end

      # Emits with the border set aside, so that the reference inside a guard
      # is the plain one rather than a guard around a guard.
      def with_border (rule)
        held = @border
        @border = rule
        yield
      ensure
        @border = held
      end

      # The address of one cell.  On the contiguous path the innermost axis
      # becomes a typed index, which is the part that decides whether the
      # compiler can vectorise the loop.
      def cell_reference (array, subscripts, kind = :data)
        # `:zero` says a read outside the array gives zero rather than
        # somewhere else's cell, so the position is left alone and the read
        # is asked for only where there is one.  Outside, a value is 0 and a
        # mask byte is 0 too: the cell is not missing, it is not there.
        if @border == :zero && bordered_read?(array)
          inside = inside_tests(array, subscripts)
          unless inside.empty?
            reference = with_border(nil) { cell_reference(array, subscripts, kind) }
            return "(#{inside.join(' && ')} ? #{reference} : 0)"
          end
        end
        count = subscripts.size
        if kind == :mask
          # The mask read does not report an index of its own: it is asked
          # first, before it is known whether the cell being written is
          # masked, and reporting there would raise for a cell whose value is
          # out of contract anyway.  The read of the value asks the same
          # question a moment later, with that known.
          terms = subscripts.each_with_index.map { |(index, offset), axis|
            "(#{index_expression(array, axis, index, offset, reporting: false)}) * " \
            "#{mask_stride_name(array, axis)}"
          }
          return "#{mask_pointer_name(array)}[#{terms.join(' + ')}]"
        end

        type = storage_c_type(array_storage(array))
        outer = (0...(count - 1)).map { |axis|
          index, offset = subscripts[axis]
          "(#{index_expression(array, axis, index, offset)}) * " \
          "#{stride_name(array, axis)}"
        }
        last = count - 1
        last_index, last_offset = subscripts[last]
        if @contiguous
          base = outer.empty? ? pointer_name(array)
                              : "#{pointer_name(array)} + #{outer.join(' + ')}"
          "((#{type} *)(#{base}))" \
          "[#{index_expression(array, last, last_index, last_offset)}]"
        else
          terms = outer + ["(#{index_expression(array, last, last_index, last_offset)}) * " \
                           "#{stride_name(array, last)}"]
          "*(#{type} *)(#{pointer_name(array)} + #{terms.join(' + ')})"
        end
      end

      # Emits `node` so that its value has type `target`, inserting a cast
      # only where the type actually changes.
      def emit (node, target)
        note_unsigned_capture(node, target)
        return emit_complex_read_power(node, target).first if complex_read_power?(node, target)
        return emit_rounded_real(node, target).first if rounded_real?(node, target)
        widen(*emit_raw(node), node.type, target).first
      end

      # A signed capture read where a uint64 is computed -- absorbed into one,
      # or compared with one.  Kernel refuses a negative value for it.
      def note_unsigned_capture (node, target)
        return unless node.is_a?(CaptureRead) && target == :uint64 &&
                      @integers.include?(node.name)
        @unsigned_captures |= [node.name]
      end

      def emit_operand (node, target, parent_precedence, right_side = false)
        note_unsigned_capture(node, target)
        text, precedence =
          if complex_read_power?(node, target)
            emit_complex_read_power(node, target)
          elsif rounded_real?(node, target)
            emit_rounded_real(node, target)
          else
            widen(*emit_raw(node), node.type, target)
          end
        parenthesize(text, precedence, right_side ? parent_precedence + 1 : parent_precedence)
      end

      # The cast from one computation type to a wider one.  C would perform
      # most of these on its own, but writing them down is what makes the
      # dumped source say where the type changed -- and `int64_t` to
      # `double _Complex` is a conversion worth seeing.
      #
      # `int64` and `uint64` are the exception the rank cannot express.
      # They are the same width and differ only in sign, so the rank puts
      # one above the other and a `uint64` reaching an `int64` context is a
      # step *down* it -- left uncast, on the reasoning that C would do it
      # anyway.  C does not: in `i < n` with `i` an `int64_t` and `n` a
      # `size_t`, the conversion C performs is on the other operand, and a
      # loop counting down from -1 then runs against a bound of 2**64 - 1.
      # The compiler says so as `-Wsign-compare`, which is the warning every
      # generated loop over a `size_t` extent carried.
      def widen (text, precedence, from, to)
        here, there = NUMERIC_RANK[from], NUMERIC_RANK[to]
        return [text, precedence] if here.nil? || there.nil?
        unless there > here || crosses_sign?(from, to)
          return [text, precedence]
        end
        ["(#{COMPUTATION_C_TYPES.fetch(to)})" \
         "#{parenthesize(text, precedence, LEAF_PRECEDENCE)}", UNARY_PRECEDENCE]
      end

      def crosses_sign? (from, to)
        from != to &&
          TypeAssignment::INTEGER_TYPES.include?(from) &&
          TypeAssignment::INTEGER_TYPES.include?(to)
      end

      def parenthesize (text, precedence, needed)
        precedence < needed ? "(#{text})" : text
      end

      def emit_raw (node)
        case node
        when IntegerLiteral   then [format_integer(node.value), LEAF_PRECEDENCE]
        when FloatLiteral     then [format_float(node.value, node.type), LEAF_PRECEDENCE]
        when ImaginaryLiteral
          real = TypeAssignment::REAL_PART_TYPES.fetch(node.type)
          ["#{complex_build(node.type)}(#{format_float(0.0, real)}, " \
           "#{format_float(node.value.to_f, real)})", LEAF_PRECEDENCE]
        when BooleanLiteral   then [node.value ? "1" : "0", LEAF_PRECEDENCE]
        when BitwiseNot
          ["~#{emit_operand(node.operand, node.type, UNARY_PRECEDENCE)}",
           UNARY_PRECEDENCE]
        when IndexVariable    then [node.name.to_s, LEAF_PRECEDENCE]
        when BoundsValue      then ["bounds[#{node.slot}]", LEAF_PRECEDENCE]
        when ZeroLike
          [ZEROES.fetch(node.type), LEAF_PRECEDENCE]
        when LocalRead        then [local_c_name(node.name, node.binding, node.lane),
                                    LEAF_PRECEDENCE]
        when CaptureRead
          note_unsigned_capture(node, node.type)
          [parameter_c_name(node.name), LEAF_PRECEDENCE]
        # A read is widened to the type the kernel computes in, because that
        # is the type the Ruby loop computes in: reading a float32 cell in
        # Ruby gives a Float, and reading an int32 cell gives an Integer that
        # does not stop at 2**31.  Left as it lies, C would do the arithmetic
        # in float and in int -- narrower than Ruby on both counts, and
        # undefined rather than merely different when a narrow int overflows.
        #
        # A boolean cell is a byte holding 0 or 1, so it is already the value
        # it stands for.  Keeping it that way on the way out is this kernel's
        # business, and cast_to_storage does it.
        when IntrinsicCall
          [intrinsic_reference(node), LEAF_PRECEDENCE]
        when LocalArrayRead
          cell = local_array_reference(node)
          widening = widening_cast(node.storage, node.type)
          if widening
            ["#{widening}#{parenthesize(cell, LEAF_PRECEDENCE, UNARY_PRECEDENCE)}",
             UNARY_PRECEDENCE]
          else
            [cell, LEAF_PRECEDENCE]
          end
        when ElementRead
          cell = cell_reference(node.array, node.subscripts)
          widening = widening_cast(array_storage(node.array), node.type)
          if widening
            ["#{widening}#{parenthesize(cell, LEAF_PRECEDENCE, UNARY_PRECEDENCE)}",
             UNARY_PRECEDENCE]
          else
            [cell, LEAF_PRECEDENCE]
          end
        when MaskTest         then emit_mask_test(node)
        when LocalArrayMaskTest then emit_local_array_mask_test(node)
        when NumericPredicate then emit_numeric_predicate(node)
        when PointerTest
          ["#{node.name} #{node.null ? '==' : '!='} NULL", PRECEDENCE.fetch(:==)]
        when Clamp            then emit_clamp(node)
        when UnaryMinus
          operand, precedence = emit_raw(node.operand)
          ["-#{parenthesize(operand, precedence, UNARY_PRECEDENCE)}", UNARY_PRECEDENCE]
        when LogicalNot
          operand, precedence = emit_raw(node.operand)
          ["! #{parenthesize(operand, precedence, UNARY_PRECEDENCE)}", UNARY_PRECEDENCE]
        when LogicalOperation
          precedence = PRECEDENCE.fetch(node.operator)
          ["#{emit_operand(node.left, :boolean, precedence)} #{node.operator} " \
           "#{emit_operand(node.right, :boolean, precedence)}", precedence]
        when AbsoluteValue then emit_absolute_value(node)
        when Conversion   then emit_conversion(node)
        when ComplexPart  then emit_complex_part(node)
        when ComplexBuild
          real = TypeAssignment::REAL_PART_TYPES.fetch(node.type)
          ["#{complex_build(node.type)}(#{emit(node.real, real)}, " \
           "#{emit(node.imaginary, real)})", LEAF_PRECEDENCE]
        when Power        then emit_power(node)
        when MathCall then emit_math_call(node)
        when ArrayAddress
          [bare_name(node.array), LEAF_PRECEDENCE]
        when LocalArrayAddress
          # The array's own name, which is the address: C decays it at the
          # call, and there is no buffer for the caller to have packed.
          [local_c_name(node.name, node.binding), LEAF_PRECEDENCE]
        when PointerRead
          # A pointer parameter is reached the way C reaches it: contiguous,
          # from the address it was handed.  No base, no stride, no bounds --
          # a subscript here is the caller's business, as it is in C.
          ["#{node.name}[#{emit(node.index, :int64)}]", LEAF_PRECEDENCE]
        when RecursiveCall
          # The function calls itself by the symbol it is being defined
          # under, not by the name the declaration spelled: that name is
          # unqualified and would reach whatever else in the process answers
          # to it.  A captured function travels as a pointer beside the
          # scalars; this one is right here, so the call is direct.
          arguments = node.arguments.zip(node.parameters)
                          .map { |argument, parameter|
                            if argument.is_a?(ArrayAddress) ||
                               argument.is_a?(LocalArrayAddress)
                              emit(argument, :address)
                            else
                              emit(argument, parameter.computation)
                            end
                          }
          arguments << ERROR_FLAG if @error_parameter
          ["#{@own_symbol}(#{arguments.join(', ')})", LEAF_PRECEDENCE]
        when RandomDraw
          # The state is the address of the captured array, which the
          # declarations above bound to a name; the draw advances it in
          # place, which is what leaves the generator where the kernel left
          # it.
          symbol = CArray::Rng::DRAW_FUNCTIONS
                     .fetch(@randoms.fetch(node.generator).generator)
                     .fetch(node.kind)
          ["#{symbol}(#{bare_name(node.state)})", LEAF_PRECEDENCE]
        when CFunctionCall
          c_function = @c_functions.fetch(node.name)
          arguments = node.arguments.zip(c_function.parameters)
                          .map { |argument, parameter|
                            if argument.is_a?(ArrayAddress)
                              emit_array_argument(argument, parameter)
                            elsif argument.is_a?(LocalArrayAddress)
                              emit(argument, :address)
                            else
                              emit(argument, parameter.computation)
                            end
                          }
          # A pasted body is reached by its symbol; an address by the local
          # the declarations bound it to.
          called = if c_function.pasted?
                     c_function.symbol
                   elsif @in_function
                     # Borrowed, inside a body that has no `functions` buffer
                     # to take an address in -- so it is called by the name it
                     # has, declared in the preamble, and the linker or the
                     # loader resolves it.  `jit_extern` opened the library to
                     # find it, so by here the symbol is in the process.
                     c_function.symbol
                   else
                     bare_name(node.name)
                   end
          # And one that can report a failure is handed the slot this kernel
          # is watching -- null under a masked cell, where the value written
          # is out of contract and a division by zero there was not asked
          # about.  The helpers it calls check for that, as the kernel's own
          # do.
          arguments << error_argument if c_function.pasted_takes_error?
          ["#{called}(#{arguments.join(', ')})", LEAF_PRECEDENCE]
        when Conditional      then emit_ternary(node)
        when BinaryOperation  then emit_binary(node)
        else
          raise Error, "code generation reached #{node.class}"
        end
      end

      # `a[i] == UNDEF` reads the mask byte, never the value.
      # `Math.gamma` is Ruby's, which is tgamma with two things around it: a
      # table of exact values for a small integer argument, and the domain
      # error Ruby raises where tgamma answers with a NaN.
      def emit_gamma (node)
        type = node.type
        unhandled_type(node, "Math.gamma") unless GAMMA_C_TYPES.key?(type)
        @gamma_types |= [type]
        suffix, = GAMMA_C_TYPES.fetch(type)
        ["carray_jit_gamma_#{suffix}(#{emit(node.arguments.first, type)}, " \
         "#{error_argument})", LEAF_PRECEDENCE]
      end

      # `x.clamp(low, high)` through a helper of its own width, so that each
      # of the three is computed once and the two failures Ruby raises for
      # are reported where they happen.
      def emit_clamp (node)
        type = node.type
        unhandled_type(node, "clamp") unless CLAMP_C_TYPES.key?(type)
        @clamp_types |= [type]
        ["carray_jit_clamp_#{CLAMP_C_TYPES.fetch(type).first}(" \
         "#{emit(node.value, type)}, #{emit(node.low, type)}, " \
         "#{emit(node.high, type)}, #{error_argument})", LEAF_PRECEDENCE]
      end

      # `isnan` and `isfinite` are C's own, and take a real floating number
      # of either width.  A Complex answers `finite?` the way Ruby answers
      # it -- both parts finite -- through a helper, so that the number is
      # computed once.  An Integer is finite whatever it holds, and goes
      # through `isfinite` all the same rather than being answered here: the
      # read it stands for is a read, and dropping it would drop what the
      # read reports.  It goes in as a double, because C asks for a floating
      # argument and gcc refuses an integer one where clang lets it pass;
      # every integer converts to a finite double.
      def emit_numeric_predicate (node)
        type = node.operand.type
        function = node.name == :nan? ? "isnan" : "isfinite"
        if complex_type?(type)
          return emit_helper_call("complex_finite", [emit(node.operand, type)],
                                  type == :float_complex)
        end
        operand = emit(node.operand, type)
        if TypeAssignment::INTEGER_TYPES.include?(type)
          operand = "(double)(#{operand})"
        end
        ["#{function}(#{operand})", LEAF_PRECEDENCE]
      end

      def emit_mask_test (node)
        cell = cell_reference(node.array, node.subscripts, :mask)
        node.negated ? ["! #{cell}", UNARY_PRECEDENCE] : [cell, LEAF_PRECEDENCE]
      end

      def emit_local_array_mask_test (node)
        cell = local_array_reference(node, :mask)
        node.negated ? ["! #{cell}", UNARY_PRECEDENCE] : [cell, LEAF_PRECEDENCE]
      end

      # Float#floor and friends hand back an Integer in Ruby, so the C rounds
      # and then narrows.  An Integer receiver is already there.
      def emit_conversion (node)
        if TypeAssignment::INTEGER_TYPES.include?(node.operand.type)
          if node.type == node.operand.type
            return [emit(node.operand, node.operand.type), LEAF_PRECEDENCE]
          end
          return ["(double)#{parenthesize(*emit_raw(node.operand), LEAF_PRECEDENCE)}",
                  UNARY_PRECEDENCE]
        end
        return [emit(node.operand, :double), LEAF_PRECEDENCE] if node.result_type == :double
        @uses_whole_number = true
        ["carray_jit_whole_int64(#{node.name}(#{emit(node.operand, :double)}), " \
         "#{error_argument})", LEAF_PRECEDENCE]
      end

      # The same rounding where the answer is wanted as a real number: the
      # Integer Ruby answers is exact however large, and a float cell holds
      # it as the rounded double already is, so it does not go through int64
      # and is not held to its range.
      def rounded_real? (node, target)
        node.is_a?(Conversion) && node.result_type == :int64 &&
          node.type == :int64 &&
          !TypeAssignment::INTEGER_TYPES.include?(node.operand.type) &&
          [:double, :float].include?(target)
      end

      def emit_rounded_real (node, target)
        @uses_whole_number = true
        text = "carray_jit_whole_real(#{node.name}(#{emit(node.operand, :double)}), " \
               "#{error_argument})"
        return [text, LEAF_PRECEDENCE] if target == :double
        ["(float)#{text}", UNARY_PRECEDENCE]
      end

      # creal and cimag are the way out of the complex type; conj stays in it.
      #
      # A real number answers all four in Ruby, and three of them without
      # computing anything: it is its own real part and its own conjugate,
      # and its imaginary part is a zero.
      def emit_complex_part (node)
        if complex_type?(node.operand.type)
          function = { :real => "creal", :imaginary => "cimag",
                       :conjugate => "conj", :arg => "carg" }.fetch(node.name)
          function += "f" if node.operand.type == :float_complex
          return ["#{function}(#{emit(node.operand, node.operand.type)})",
                  LEAF_PRECEDENCE]
        end
        case node.name
        when :real, :conjugate then emit_raw(node.operand)
        when :imaginary        then [ZEROES.fetch(:int64), LEAF_PRECEDENCE]
        else
          @uses_real_arg = true
          ["carray_jit_real_arg(#{emit(node.operand, :double)})", LEAF_PRECEDENCE]
        end
      end

      # A real power read where a complex is wanted -- stored in a complex
      # cell or joined with a complex.  pow answers a negative base raised to
      # a power that is not an integer with NaN; Ruby answers with a Complex,
      # and as the value is going to be complex anyway, so does the kernel.
      # Read as a real, the power stays pow's.
      def complex_read_power? (node, target)
        node.is_a?(Power) && [:double, :float].include?(node.type) &&
          complex_type?(target)
      end

      def emit_complex_read_power (node, target)
        @uses_real_power_complex = true
        text = "carray_jit_real_power_complex(#{emit(node.base, :double)}, " \
               "#{emit(node.exponent, :double)})"
        return [text, LEAF_PRECEDENCE] if target == :complex
        ["(float _Complex)#{text}", UNARY_PRECEDENCE]
      end

      # An integer power is squared out rather than sent through pow, whose
      # double result would not be the exact integer Ruby gives.
      #
      # A complex power is the one place in this compiler where the answer is
      # not the Ruby loop's to the last bit.  Ruby raises a Complex to a power
      # by binary powering, with exact answers along the axes; cpow goes round
      # through exp and log.  They agree to within an ulp, and that is
      # accepted here rather than reproducing complex.c's algorithm -- which
      # has changed between Ruby versions, so reproducing it would tie a
      # compiled kernel to the interpreter that compiled it.
      def emit_power (node)
        if complex_type?(node.type)
          text = "cpow(#{emit(node.base, :complex)}, " \
                 "#{emit(node.exponent, :complex)})"
          return [text, LEAF_PRECEDENCE] if node.type == :complex
          return ["(float _Complex)#{text}", UNARY_PRECEDENCE]
        end
        if node.type == :uint64
          @uses_unsigned_power = true
          return ["carray_jit_unsigned_power(#{emit(node.base, :uint64)}, " \
                  "#{emit(node.exponent, :uint64)})", LEAF_PRECEDENCE]
        end
        if node.type == :int64
          @uses_integer_power = true
          return ["carray_jit_integer_power(#{emit(node.base, :int64)}, " \
                  "#{emit(node.exponent, :int64)})", LEAF_PRECEDENCE]
        end
        @uses_math_call = true
        if node.type == :float
          return ["powf(#{emit(node.base, :float)}, " \
                  "#{emit(node.exponent, :float)})", LEAF_PRECEDENCE]
        end
        unhandled_type(node, "**") unless node.type == :double
        ["pow(#{emit(node.base, :double)}, #{emit(node.exponent, :double)})",
         LEAF_PRECEDENCE]
      end

      # cabs, fabs and an integer helper are three rather than one because C has
      # no generic for them, so this names each type instead of letting one of
      # them be what a type it has not heard of falls into.
      def emit_absolute_value (node)
        # The complex case is asked of the operand rather than of the result:
        # the magnitude of a complex number is a real one, so node.type is
        # already :double by the time we are here.
        if complex_type?(node.operand.type)
          function = node.operand.type == :float_complex ? "cabsf" : "cabs"
          return ["#{function}(#{emit(node.operand, node.operand.type)})",
                  LEAF_PRECEDENCE]
        end
        case node.type
        when :double  then ["fabs(#{emit(node.operand, :double)})", LEAF_PRECEDENCE]
        when :float   then ["fabsf(#{emit(node.operand, :float)})", LEAF_PRECEDENCE]
        when :int64
          @uses_integer_abs = true
          ["carray_jit_integer_abs(#{emit(node.operand, :int64)})", LEAF_PRECEDENCE]
        # An unsigned number is its own magnitude, and a signed helper would take it
        # through a signed type on the way.
        when :uint64  then [emit(node.operand, :uint64), LEAF_PRECEDENCE]
        else unhandled_type(node, "abs")
        end
      end

      def emit_ternary (node)
        ["#{emit(node.condition, :boolean)} ? " \
         "#{emit(node.consequent, node.type)} : " \
         "#{emit(node.alternative, node.type)}", 10]
      end

      def emit_binary (node)
        return emit_integer_division(node) if node.operator == :/ &&
                                             TypeAssignment::INTEGER_TYPES.include?(node.type)
        return emit_modulo(node) if node.operator == :%
        return emit_shift(node) if [:<<, :>>].include?(node.operator) &&
                                   TypeAssignment::INTEGER_TYPES.include?(node.type)
        return emit_complex_binary(node) if complex_type?(node.type)

        operand_type =
          if Analyzer::COMPARISON_OPERATORS.include?(node.operator)
            # Both sides are brought to the wider of the two, which is the
            # only way `z == 1` asks what Ruby asks.
            [node.left.type, node.right.type]
              .max_by { |type| NUMERIC_RANK.fetch(type, -1) }
          else
            node.type
          end

        precedence = PRECEDENCE.fetch(node.operator)
        left = emit_operand(node.left, operand_type, precedence)
        # Every operator here groups to the left, so a right operand of the
        # same precedence needs parentheses whatever the operator is.  Not
        # because C would compute a different number for integers -- it would
        # not -- but because floating-point arithmetic does not associate:
        # `a + (b + c)` regrouped as `(a + b) + c` is a different sum, and
        # this compiler's whole claim is that it computes what the same
        # expression computes in Ruby.  `-` and `/` were handled and `+` and
        # `*` were not, on the reasoning that they associate.  They associate
        # in arithmetic; doubles are not arithmetic.
        right = emit_operand(node.right, operand_type, precedence, true)
        ["#{left} #{node.operator} #{right}", precedence]
      end

      # Ruby's Complex arithmetic is not C's, in three places that matter.
      #
      # A Complex added to a real number is added component by component, and
      # the imaginary part comes through untouched rather than having a zero
      # added to it: Ruby's `f_add` returns the other operand as it stands
      # when one of them is the exact Integer zero a real operand carries.
      # So `Complex(1.0, -0.0) + 2.0` is `3.0-0.0i`, where widening the 2.0
      # to a complex first would give `3.0+0.0i`, because `-0.0 + 0.0` is
      # `+0.0`.  Multiplying by a real scales each part for the same reason,
      # and dividing by one divides each part.
      #
      # Subtraction is the exception: there the zero really is subtracted, in
      # Ruby as in C, so `z - x` and `x - z` are C's own operator.  `x * z`
      # is not the exception it looks like: Ruby coerces the x and multiplies
      # out in full, as it does two Complex numbers, and a full product in
      # Ruby is safe_mul's part by part -- a zero times an infinity a zero --
      # where C's `*` recovers from infinities by Annex G's rules.  So both
      # go through complex.c's comp_mul, and `2.0 * Complex(1.0, -0.0)` and
      # `Complex(1.0, -0.0) * 2.0` still differ, each reproduced its own way.
      #
      # And a complex division is Smith's method as complex.c writes it,
      # which is not what the C library's __divdc3 computes.
      #
      # Each of these goes through a function rather than being written out,
      # so that the operand is named once: spelling `CMPLX(creal(z) + x,
      # cimag(z))` inline would emit the whole of z twice, and twice again
      # for the operation outside it.
      def emit_complex_binary (node)
        complex_type = node.type
        # Multiplying and dividing two complex numbers are the operations
        # that cancel: `(ac - bd)` and Smith's method both subtract numbers of
        # the same size, so the narrow width loses the answer rather than the
        # last bit of it.  Both are reached in double and rounded once, which
        # is what Ruby does and what CArray settled on.  Adding and
        # subtracting do not cancel past the one rounding a store makes
        # anyway, so they stay narrow.
        if complex_type == :float_complex &&
           [:*, :/].include?(node.operator) &&
           complex_type?(node.left.type) && complex_type?(node.right.type)
          text, = emit_helper_call(*mixed_helper(node, :complex), false)
          return ["(float _Complex)#{text}", UNARY_PRECEDENCE]
        end
        narrow = complex_type == :float_complex
        helper = mixed_helper(node, complex_type)
        return emit_helper_call(*helper, narrow) if helper
        precedence = PRECEDENCE.fetch(node.operator)
        ["#{emit_operand(node.left, complex_type, precedence)} #{node.operator} " \
         "#{emit_operand(node.right, complex_type, precedence, node.operator == :-)}",
         precedence]
      end

      def emit_helper_call (name, arguments, narrow)
        COMPLEX_HELPER_NEEDS.fetch(name, []).each do |needed|
          @complex_helpers |= [[needed, narrow]]
        end
        @complex_helpers |= [[name, narrow]]
        prefix = narrow ? "carray_jit_f_" : "carray_jit_"
        ["#{prefix}#{name}(#{arguments.join(', ')})", LEAF_PRECEDENCE]
      end

      # Which helper an operation carrying a complex operand needs, and what
      # to pass it -- or nil where C's own operator is what Ruby computes.
      def mixed_helper (node, ctype)
        rtype = TypeAssignment::REAL_PART_TYPES.fetch(ctype)
        left, right, operator = node.left, node.right, node.operator
        case operator
        when :/
          return ["complex_div_real", [emit(left, ctype), emit(right, rtype)]] if
            real_type?(right)
          return ["real_divide_complex", [emit(left, rtype), emit(right, ctype)]] if
            real_type?(left)
          ["complex_divide", [emit(left, ctype), emit(right, ctype)]]
        when :+
          if imaginary_literal?(right)
            ["complex_add_imaginary", [emit(left, ctype), format_float(right.value.to_f, rtype)]]
          elsif imaginary_literal?(left)
            ["imaginary_add_complex", [format_float(left.value.to_f, rtype), emit(right, ctype)]]
          elsif real_type?(right)
            ["complex_add_real", [emit(left, ctype), emit(right, rtype)]]
          elsif real_type?(left)
            ["real_add_complex", [emit(left, rtype), emit(right, ctype)]]
          end
        when :*
          if real_type?(right)
            ["complex_mul_real", [emit(left, ctype), emit(right, rtype)]]
          elsif real_type?(left)
            ["real_multiply_complex", [emit(left, rtype), emit(right, ctype)]]
          else
            ["complex_multiply", [emit(left, ctype), emit(right, ctype)]]
          end
        end
      end

      # The helpers that call another, which has to be emitted above them.
      COMPLEX_HELPER_NEEDS = {
        "complex_multiply" => ["safe_multiply"],
        "real_multiply_complex" => ["safe_multiply"],
      }.freeze

      def complex_type? (type)
        TypeAssignment.complex?(type)
      end

      # CMPLX and CMPLXF, which carry the sign of both zeros where writing
      # `re + im * I` would not.
      def complex_build (type)
        type == :float_complex ? "CMPLXF" : "CMPLX"
      end

      # The complex functions that are safe to reach at the narrow width, and
      # they are a list rather than a rule because the reason is inside the
      # library.  A libm transcendental is written to complete at its own
      # width, so `csinf` is a float32 answer to a float32 question.  What is
      # not safe is a function that builds something out of the operand
      # before the transcendental starts: `clog(z)` needs `log|z|`, and on the
      # unit circle that is the difference of two numbers near one.  Computed
      # in float, |z| rounds to exactly one and the real part of the answer
      # becomes zero -- measured here on four thousand points of the unit
      # circle, the error is 3.2e-08 where the answer itself is 3.7e-08.
      #
      # `**` is the same fault at one remove, `cpow` being `cexp(z * clog(a))`,
      # so it is emitted wide in emit_power and is not on this list either.
      NARROW_COMPLEX_MATH = %w[
        csqrt cexp csin ccos ctan casin catan csinh ccosh ctanh
      ].freeze

      # A math function is reached at the width its argument claims, where
      # that is safe: `sinf` for a float32 cell, `csqrtf` for a cmplx64 one.
      # That is what CArray computes, and agreeing with it by construction is
      # worth more than agreeing because this platform happens to implement
      # `sinf` through `sin`.
      #
      # The real functions are all safe: `log(x)` reads its argument rather
      # than building one, so `logf` does not lose what `clogf` loses.
      def emit_math_call (node)
        if complex_type?(node.type)
          function = Analyzer::COMPLEX_MATH_FUNCTIONS.fetch(node.name)
          narrow = node.type == :float_complex &&
                   NARROW_COMPLEX_MATH.include?(function)
          type = narrow ? :float_complex : :complex
          function += "f" if narrow
          arguments = node.arguments.map { |argument| emit(argument, type) }
          text = "#{function}(#{arguments.join(', ')})"
          return [text, LEAF_PRECEDENCE] if narrow || node.type == :complex
          return ["(float _Complex)#{text}", UNARY_PRECEDENCE]
        end
        function = node.name.to_s
        return emit_gamma(node) if function == "gamma"
        @uses_math_call = true
        function += "f" if node.type == :float
        arguments = node.arguments.map { |argument| emit(argument, node.type) }
        ["#{function}(#{arguments.join(', ')})", LEAF_PRECEDENCE]
      end

      def real_type? (node)
        TypeAssignment::REAL_TYPES.include?(node.type)
      end

      def imaginary_literal? (node)
        node.is_a?(ImaginaryLiteral)
      end

      # Integer `/` is floored to agree with Ruby and with CArray's own
      # kernels.  A positive power-of-two divisor needs no correction at all:
      # an arithmetic shift already floors, and is cheaper than the truncating
      # divide the C operator would emit.
      def emit_integer_division (node)
        type = node.type
        shift = power_of_two_shift(node.right)
        if shift
          return ["#{emit_operand(node.left, type, 85)} >> #{shift}", 50]
        end
        # An unsigned operand cannot be negative, so C's truncation already
        # floors and only the zero divisor has to be caught.
        if type == :uint64
          @uses_unsigned_divide = true
          return ["carray_jit_unsigned_divide(#{emit(node.left, :uint64)}, " \
                  "#{emit(node.right, :uint64)}, #{error_argument})",
                  LEAF_PRECEDENCE]
        end
        @uses_floor_divide = true
        ["carray_jit_floor_divide(#{emit(node.left, :int64)}, " \
         "#{emit(node.right, :int64)}, #{error_argument})", LEAF_PRECEDENCE]
      end

      # A shift is Integer's -- see carray_jit_shift_left.
      def emit_shift (node)
        @uses_shift = true
        direction = node.operator == :<< ? "left" : "right"
        prefix = node.type == :uint64 ? "carray_jit_unsigned_shift_" : "carray_jit_shift_"
        count = if node.right.type == :uint64
                  "carray_jit_shift_count(#{emit(node.right, :uint64)})"
                else
                  emit(node.right, :int64)
                end
        ["#{prefix}#{direction}(#{emit(node.left, node.type)}, #{count})", LEAF_PRECEDENCE]
      end

      # `%` floors, so it is not C's `%` -- see the helper above.
      def emit_modulo (node)
        if node.type == :uint64
          @uses_unsigned_modulo = true
          return ["carray_jit_unsigned_modulo(#{emit(node.left, :uint64)}, " \
                  "#{emit(node.right, :uint64)}, #{error_argument})",
                  LEAF_PRECEDENCE]
        end
        @uses_floor_modulo = true
        if node.type == :int64
          return ["carray_jit_floor_modulo(#{emit(node.left, :int64)}, " \
                  "#{emit(node.right, :int64)}, #{error_argument})", LEAF_PRECEDENCE]
        end
        if node.type == :float
          @uses_floor_modulo_float = true
          return ["carray_jit_floor_modulo_float(#{emit(node.left, :float)}, " \
                  "#{emit(node.right, :float)}, #{error_argument})", LEAF_PRECEDENCE]
        end
        unhandled_type(node, "%") unless node.type == :double
        ["carray_jit_floor_modulo_real(#{emit(node.left, :double)}, " \
         "#{emit(node.right, :double)}, #{error_argument})", LEAF_PRECEDENCE]
      end

      def power_of_two_shift (node)
        return nil unless node.is_a?(IntegerLiteral)
        value = node.value
        return nil unless value > 0 && (value & (value - 1)).zero?
        Math.log2(value).to_i
      end

      # A literal past int64 is a uint64 if it fits one, and refused with the
      # message a capture of the same value gets if it does not -- written
      # out, it was a compiler error about a constant too large for its type.
      def format_integer (value)
        case TypeAssignment.integer_type(value)
        when :uint64 then "UINT64_C(#{value})"
        else "INT64_C(#{value})"
        end
      end

      def format_float (value, type = :double)
        # 1e400 is an infinity in Ruby; written out with %g it is the word
        # `inf`, which C does not know.
        if value.infinite?
          text = value.positive? ? "INFINITY" : "(-INFINITY)"
          return type == :float ? "((float)#{text})" : text
        end
        # A float literal without the suffix is a double, and one double in an
        # expression takes the whole expression with it -- so the suffix is
        # what keeps a float32 kernel computing in float.
        if type == :float
          # 9 significant digits round-trips a float exactly.
          text = format("%.9g", value)
          text << ".0" unless text.match?(/[.eEn]/)
          return text << "f"
        end
        # 17 significant digits round-trips a double exactly.
        text = format("%.17g", value)
        text << ".0" unless text.match?(/[.eEn]/)
        text
      end

      # Spelled with `__`, which is what keeps it out of a block's way: a
      # local with `__` in its name is moved (see `local_c_names`).
      def next_temporary (prefix = "result")
        @temporary_count += 1
        "#{prefix}__#{@temporary_count}"
      end

    end

  end
end
