require "digest"
require "carray/jit/native"

class CArray
  module JIT

    # One parameter or return type, as the prototype spelled it.
    #
    # The type a call is made with answers what the ABI needs and no more:
    # every pointer is `:pointer`, so `const double *`, `double *` and
    # `void *` are one thing to it.  That is enough to *call* a function and
    # not enough to *write* one, which is why the declarator's own text is
    # kept beside the name in Native::TYPES it was given.
    CType = Struct.new(:text, :abi, :computation, :pointer, :array,
                       :element, :const) do
      # True for a type that may be written into a signature but holds no
      # value a kernel or a body can compute with.
      def opaque?
        computation.nil?
      end

      # A pointer to numbers, which a body may index.  `void *` is not one:
      # it points at nothing in particular, so it stays a slot.
      def indexable?
        pointer && !element.nil?
      end

      # A C99 complex passed or returned by value.  A call from Ruby cannot
      # carry one, so it goes through a shim; a call from a kernel is C
      # calling C and needs nothing.
      def complex?
        !pointer && CDeclaration::COMPLEX_CODES.value?(abi)
      end

      # `CMPLX` for a double complex, `CMPLXF` for a float one.
      def complex_build
        abi == :float_complex ? "CMPLXF" : "CMPLX"
      end

      # C's own declarator puts an array's length where a reader can see it,
      # so `const double coef[3]` and `const double *coef` are different
      # declarations of the same ABI.  The length is kept rather than folded
      # away: a subscript into a parameter has no extent behind it unless the
      # declaration carried one, and this compiler's subscripts have always
      # had one.
      def sized?
        array.is_a?(Integer)
      end

      # A declarator with the name in it, which for an array is not simply
      # the type followed by the name.
      def declare (name)
        return "#{text} #{name}" unless array
        "#{text.sub(/\s*\[.*\]\z/, "")} #{name}[#{array if sized?}]"
      end

      # The pointer an array argument decays to, as C spells it:
      # `const double coef[3]` takes a `const double *`.
      def decayed
        return text unless array
        "#{text.sub(/\s*\[.*\]\z/, "")} *"
      end

      # @return [String] the type, as C spells it.
      def to_s
        text
      end
    end

    # A C function a kernel body can call, and that C can be handed back.
    #
    # The binding is borrowed from Native -- it finds the library and the
    # symbol, and decides what type a C spelling is on this machine.  The
    # *call* is not borrowed: reaching a function through a function Native
    # makes costs a few hundred nanoseconds per cell, against single digits
    # from compiled C.  Native is asked where the function is; the kernel
    # calls it.
    #
    # The address travels to the kernel in a buffer, the way a captured scalar
    # already does, rather than being linked against.  That means no `-l`
    # flag, no library path at compile time, and a compiled kernel that does
    # not depend on which library the function came from -- so `f.call(a)`
    # compiles once and serves every function of that signature.
    # The namespace every symbol this compiler writes sits in, and that is
    # not tidiness.  A name the C already knows is the dangerous case, and
    # the dangerous case is the one that does *not* fail: `double
    # sin(double)` matches math.h's declaration, so the generated file
    # defines libm's `sin` and the shared object exports it -- where symbols
    # are interposable, that replaces sine for whatever loads it later.  A
    # mismatched signature is a compile error and would have been noticed;
    # this one would not.
    #
    # Here rather than beside `function_symbol`, which writes the names,
    # because `CFunction#c_source_as` has to refuse one as well: a caller
    # naming its own symbol may not name one in here.
    PREFIX = "carray_jit_"

    class CFunction

      # @!attribute [r] name
      #   @return [String] the function's name, as the prototype gives it.
      # @!attribute [r] prototype
      #   @return [String] the C declaration this was named by.
      # @!attribute [r] c_source
      #   @return [String, nil] the C compiled for a body written here, or
      #     `nil` for one found elsewhere.
      attr_reader :name, :symbol, :prototype, :return_type, :parameters, :pointer,
                  :block, :c_source, :origin, :definition, :helpers,
                  # The compiled functions this body calls.  Whoever pastes
                  # the definition has to paste these beside it: it reaches
                  # them by symbol, and the symbol is only there if the
                  # definition is.
                  :dependencies,
                  # What `raise` in the body said, by the code it reports.
                  # The kernel that pastes it answers for these too.
                  :raise_messages

      def initialize (name, prototype, return_type, parameters, pointer,
                      symbol: nil,
                      block: nil, c_source: nil, origin: nil,
                      definition: nil, helpers: nil, takes_error: false,
                      raise_messages: {}, dependencies: [], shim: nil,
                      error_state: nil, required_pointers: [])
        # The name the declaration gave, which is what a reader wrote and
        # what an error should say.  It is nil where the declaration gave
        # none -- `double (*)(double)` names no function.
        @name = name && name.to_sym
        # The name in the object, which is what a call reaches and what two
        # functions have to differ by.  For one bound from a library they
        # are the same; for one compiled here the symbol carries a digest of
        # the body, so that two bodies declared alike stay apart.
        @symbol = (symbol || name)&.to_sym
        @prototype = prototype
        @return_type = return_type
        @parameters = parameters
        @pointer = pointer
        # A function written in Ruby keeps its block, so that what the kernel
        # runs and what Ruby would compute can be put side by side.
        @block = block
        @c_source = c_source
        # The definition on its own, without the file it was compiled in, and
        # what it wants from a preamble -- what a kernel needs to paste it.
        @definition = definition
        @helpers = helpers
        @dependencies = dependencies
        # True when that definition ends in an `int32_t *`: the body can report
        # a failure, and pasted it reports into the caller's slot rather than
        # into the flag in its own object.
        @takes_error = takes_error
        @raise_messages = raise_messages
        # The positions of the pointer parameters the body indexes and
        # never asks about.  Empty for a function found in a library,
        # whose body is not known here.
        @required_pointers = required_pointers
        @origin = origin
        # What the object answers when asked where this thread's flag, hook
        # and stand-in stand.  Nil when the body can neither divide by zero
        # nor raise, and so has none of them.
        @error_state = error_state
        # The address of the entry point a call from Ruby takes where the
        # signature carries a complex by value; nil where it does not, which
        # is every other signature and every borrowed function.
        @shim = shim
        @function = nil
      end

      # True for one compiled from a Ruby block rather than bound from a
      # library.
      def compiled?
        !@block.nil?
      end

      # True for one a kernel can paste into its own C rather than call
      # through a pointer.  The body has to be here to paste, which a borrowed
      # function's is not: it arrives as an address and nothing else.
      def pasted?
        compiled? && !@definition.nil?
      end

      # True when the pasted copy takes the caller's error slot as its last
      # argument.  Standing alone the same body reports into the flag in its
      # own object -- `#call` reads that one -- but pasted there is no such
      # object around it, and the failure belongs to the kernel that is
      # running: `1 / 0` in a function called from a kernel raises the
      # ZeroDivisionError the kernel raises for its own.
      def pasted_takes_error?
        pasted? && @takes_error
      end

      # The declaration under the name the block reached it by.  What a
      # message about a call should say: the caller wrote `f`, and the symbol
      # a body compiled here carries -- `carray_jit_two_<digest>` -- along
      # with the file it was written in are answers to a question nobody
      # asked there.  Those stay in `to_s`, which names the object rather
      # than the call.
      def declaration_as (name)
        "#{@return_type.text} #{name}(#{@parameters.map(&:text).join(', ')})"
      end

      # The signature, without the address.
      def signature
        [@return_type.text, @parameters.map(&:text)]
      end

      # What a compiled kernel depends on.  Two functions that share it share
      # a kernel.
      #
      # For one bound from a library that is the signature alone: the address
      # arrives with the call, so `j0` and `y0` are the same kernel and it is
      # compiled once.  For one compiled here it is the signature *and* the
      # symbol, which carries the digest of the body -- the body is on its way
      # into the kernel's own translation unit, and a kernel that has one body
      # pasted into it cannot serve another function that is merely declared
      # the same way.  Splitting the cache costs a compile per body; sharing
      # it would hand back the wrong answer, and would do it quietly.
      def kernel_key
        compiled? ? [signature, @symbol] : signature
      end

      # What to call this in a message: the name its declaration gave, and
      # the symbol where it gave none.
      def label
        @name || @symbol
      end

      # The C this was compiled from, under a symbol of the caller's
      # choosing.
      #
      # For a caller writing the C into a file of its own rather than letting
      # this compile it: the symbol here carries a digest of the body, which
      # is right for an object in a cache and wrong for one in a repository,
      # where the same build has to give the same name every time.
      #
      # It is a rename rather than a second run of the generator, and that is
      # exact rather than close enough: the symbol is the only thing in the
      # generated file that the choice of symbol decides.  Two compilations
      # of one block under two declared names differ in nothing else once
      # both symbols are levelled, which the suite checks.
      #
      # The caller owns the name it picks, and with it the one hazard the
      # generator's own prefix exists to close: a body declared `sin`
      # emitted as `sin` defines libm's, and the object exports it.  What is
      # refused here is a name C cannot spell, and the generator's own
      # namespace -- an object built under `carray_jit_...` would answer to
      # a symbol a cached kernel is entitled to.
      def c_source_as (symbol)
        symbol = symbol.to_s
        unless @c_source
          raise Unsupported,
                "`#{label}` was bound from a library rather than compiled " \
                "here, so there is no C of its own to write out"
        end
        unless symbol =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/
          raise Unsupported,
                "`#{symbol}` is not a C identifier, so nothing could be " \
                "defined under it"
        end
        if symbol.start_with?(PREFIX)
          raise Unsupported,
                "`#{symbol}` is in this compiler's own namespace " \
                "(`#{PREFIX}`), where a cached kernel is entitled to the " \
                "name; pick one of your own"
        end
        @c_source.gsub(@symbol.to_s, symbol)
      end

      # @return [Integer] how many arguments the function takes.
      def arity
        @parameters.size
      end

      # The type codes of the layer Native stands for, for calling it from
      # Ruby through that layer directly.
      def argument_types
        @parameters.map { |type| Native::TYPES.fetch(type.abi, type.abi) }
      end

      # The C spelling of the pointer type, for the typedef a kernel emits.
      def c_declaration (typedef_name)
        "typedef #{@return_type.text} (*#{typedef_name})" \
        "(#{@parameters.map(&:text).join(', ')});"
      end

      # What a kernel computes the result in.
      def result_type
        computation_of(@return_type, "returns")
      end

      # What it computes in where the value is dropped.  `void` is a return
      # type a call may have and a cell may not, so the question only has an
      # answer in statement position -- which is the one place that asks.
      def discarded_result_type
        @return_type.opaque? ? :void : @return_type.computation
      end

      # @private
      def argument_result_types
        @parameters.map { |type| computation_of(type, "takes") }
      end

      # Calling it from Ruby, so that a body means the same thing run either
      # way.  Slow -- this is the several-hundred-nanosecond path -- and here
      # for testing and for the odd cell, not for sweeping an array.
      #
      # A pointer to numbers takes a CArray, which is the thing in this
      # library that is a run of numbers with a type.  The block sees the
      # array itself and reaches it with `#[]`, the compiled C sees its
      # address and reaches it with a subscript, and `coef[0]` means the same
      # in both -- so the body agrees with itself whichever way it is run.
      def call (*arguments)
        unless arguments.size == @parameters.size
          raise ArgumentError,
                "wrong number of arguments (given #{arguments.size}, " \
                "expected #{@parameters.size})"
        end
        return call_through_shim(arguments) if @shim
        if carries_a_complex?
          raise Unsupported,
                "`#{self}` carries a C99 complex by value, which a call " \
                "from Ruby has no type for, so it cannot be called from " \
                "here; a kernel calls it as C calls it"
        end
        @function ||= Native.function(@pointer, @parameters.map(&:abi),
                                      @return_type.abi, release_gvl: true,
                                      name: label.to_s)
        arrays = []
        prepared = arguments.zip(@parameters).each_with_index.map { |(argument, type), position|
          unless type.indexable? && argument.is_a?(CArray)
            check_plain_argument(argument, type, position)
            next argument
          end
          buffer = check_array(argument, type)
          arrays << [argument, buffer, type]
          buffer
        }
        # Borrowed rather than cleared, and borrowed here rather than on the
        # way in: a call made inside a window -- someone else is holding this
        # function's address and watching the same flag -- must answer for
        # itself without disarming them.  The checks above never reach the C
        # and so never touch the flag at all.
        outer = error_code
        write_error(0)
        hook = disarm_hook
        begin
          Access.open(arrays.map { |_, buffer, _| buffer },
                      arrays.map { |_, _, type| !type.const },
                      arrays.map { nil }, arrays.map { nil }) do |bases|
            slot = -1
            prepared = prepared.map { |value|
              next value unless arrays.any? { |_, buffer, _| buffer.equal?(value) }
              bases[slot += 1][:pointer]
            }
            @result = @function.call(*prepared)
          end
          code = error_code
        ensure
          write_error(outer)
          rearm_hook(hook)
        end
        raise_for(code)
        # A view was copied to be made contiguous; a writable one is copied
        # back, because the C wrote into the copy.
        arrays.each do |array, buffer, type|
          array[] = buffer unless type.const || array.equal?(buffer)
        end
        @result
      end

      alias [] call

      # Whether a call from Ruby has to go round through the shim.
      def carries_a_complex?
        @return_type.complex? || @parameters.any?(&:complex?)
      end

      # A call from Ruby carries no complex, so the shim takes each complex
      # argument as a pair of doubles and writes a complex result back the
      # same way.  Everything else keeps the type the declaration gave it and
      # is called as before -- including a pointer parameter, which is
      # still a CArray on this side.
      #
      # It is the same compiled body either way: the shim calls the function,
      # it does not reimplement it.
      def call_through_shim (arguments)
        returns_complex = @return_type.complex?
        types = @parameters.map { |type|
          type.complex? ? :pointer : type.abi
        }
        types << :pointer if returns_complex
        @shim_function ||=
          Native.function(@shim, types,
                          returns_complex ? :void : @return_type.abi,
                          release_gvl: true)
        result = returns_complex ? String.new("\0" * 16) : nil
        arrays = []
        prepared = arguments.zip(@parameters).each_with_index.map { |(argument, type), position|
          next pack_complex(argument, type) if type.complex?
          unless type.indexable? && argument.is_a?(CArray)
            check_plain_argument(argument, type, position)
            next argument
          end
          buffer = check_array(argument, type)
          arrays << [argument, buffer, type]
          buffer
        }
        outer = error_code
        write_error(0)
        hook = disarm_hook
        begin
          Access.open(arrays.map { |_, buffer, _| buffer },
                      arrays.map { |_, _, type| !type.const },
                      arrays.map { nil }, arrays.map { nil }) do |bases|
            slot = -1
            passed = prepared.map { |value|
              next value unless arrays.any? { |_, buffer, _| buffer.equal?(value) }
              bases[slot += 1][:pointer]
            }
            passed << result if returns_complex
            @result = @shim_function.call(*passed)
          end
          code = error_code
        ensure
          write_error(outer)
          rearm_hook(hook)
        end
        raise_for(code)
        arrays.each do |array, buffer, type|
          array[] = buffer unless type.const || array.equal?(buffer)
        end
        @result = Complex(*result.unpack("dd")) if returns_complex
        @result
      end

      # A Ruby number of any kind arrives as the two doubles the shim reads.
      # `Complex()` is what Ruby itself converts with, so an Integer and a
      # Float are taken where a Complex is asked for, as they are in Ruby.
      def pack_complex (value, type)
        number = begin
                   Complex(value)
                 rescue TypeError, ArgumentError
                   raise Unsupported,
                         "`#{type.text}` takes a number, got #{value.class}"
                 end
        String.new([number.real.to_f, number.imaginary.to_f].pack("dd"))
      end

      # @return [String] the function's name.
      def to_s
        text = "#{@return_type.text} #{@name}" \
               "(#{@parameters.map(&:text).join(', ')})"
        @origin ? "#{text} at #{@origin}" : text
      end

      # @return [String] the prototype this was named by.
      def inspect
        "#<CArray::JIT::CFunction #{self}>"
      end

      # The window a caller opens when it hands the address out.
      #
      # `#call` is one call, and answers for it before it returns.  A library
      # given `#pointer` calls whenever it likes, as often as it likes, and
      # what wants an answer is the whole of that -- so the flag is put down
      # once, the address is lent for as long as the block runs, and what
      # happened is asked for once at the end.  It is the arrangement a kernel
      # already keeps with its own slot, which is cleared before a sweep and
      # read after it, never per cell.
      #
      #   f.watching do
      #     Integration.qags(f.pointer, 0.0, 1.0)
      #   end
      #
      # A failure inside the block outranks whatever the library made of it.
      # A body that fails returns a stand-in, so the library is the first to
      # complain -- that the endpoints do not straddle, that the iteration did
      # not converge -- and those complaints are the failure's consequences,
      # not what happened.  So the flag is read before that exception is let
      # through, and only where nothing stands does the library's own story
      # get to be the story.
      #
      # Windows nest, and a call made inside one leaves it armed: both borrow
      # the flag and put it back as they found it, so an inner window answers
      # for its own block and no other.
      #
      # `stand_in:` is the number a call answers C with once the flag stands,
      # for a library that reads the return value as a status rather than as
      # a value -- GSL's callbacks return `int`, and 0 is `GSL_SUCCESS`
      # there, so a failed body reporting 0 tells GSL the step went well.  It
      # is cast to whatever the body returns and is 0 until a window says
      # otherwise, which is what a failed call has always answered.  Set for
      # the length of the window, and put back afterwards.
      def watching (stand_in: nil)
        opened = open_window(nil, JIT.send(:window_stand_in, stand_in))
        code = 0
        begin
          result = yield
        rescue StandardError
          # The library is complaining about what a stand-in did.  The body's
          # own failure is the cause, so it is the one that comes out.
          code = close_window(opened)
          opened = nil
          raise_for(code)
          raise
        ensure
          code = close_window(opened) if opened
        end
        raise_for(code)
        result
      end

      # Put the flag down, before lending the address to something that will
      # call it more than once.  `#watching` is this and #report_error with
      # the lending in between, and is what to reach for where the window is a
      # block; these two are here for a window that is not -- one opened in
      # one method and closed in another, or one whose block belongs to
      # somebody else.
      def clear_error
        write_error(0)
      end

      # What the kernel raises for the same code, since it is the same thing
      # that happened: `6 % 0` is a ZeroDivisionError wherever it is written,
      # and the compiled body cannot raise it itself.  A caller reaching the
      # address from C sees the stand-in the helper returned and the flag
      # standing, which is C's own arrangement for a function that has to
      # return something whatever happened.
      #
      # Quiet where nothing stands, so that a caller may ask having no idea
      # whether anything failed -- which is the position a caller is in after
      # handing the address to a library.  Asking does not put the flag down:
      # it reads, and the window that put it down is what picks it up.
      def report_error
        raise_for(error_code)
      end

      # A C function to call when the body fails, so that whoever holds the
      # address can be told to stop rather than go on being handed stand-ins:
      #
      #   f.on_error(nlopt["nlopt_force_stop"], opt)
      #   f.watching { nlopt_optimize.call(opt, x, minf) }
      #
      # `hook` is the address of a `void (*)(void *)` -- an Integer, or
      # anything answering #to_i, as a pointer object does -- and `data` is the one
      # argument it is called with.  It is called once, from the call whose
      # body put the flag up, and not again until the flag has been put down
      # and has gone up again; nothing about it reaches Ruby, so it may be
      # called from a thread that holds no GVL. `nil` takes it away.
      #
      # `#call` does not call it: that is one call made from Ruby, and it
      # answers for itself by raising, as it does inside a window. A body
      # that cannot fail has no flag to go up, so for it this is accepted
      # and never called.
      #
      # Like the flag, it belongs to the thread that set it: a body lent from
      # two threads at once has a hook and a flag in each of them, and this
      # sets the one belonging to the thread that calls it. So it is set on
      # the thread that will lend the address, which is where `#watching` is
      # written anyway.
      #
      # Returns self.
      def on_error (hook, data = nil)
        state = error_state
        return self unless state
        address = hook.nil? ? 0 : hook.to_i
        Native.write(state.data, [data.nil? ? 0 : data.to_i].pack("J"))
        Native.write(state.hook, [address].pack("J"))
        state.held = hook.nil? ? nil : [hook, data]
        self
      end

      private

      # Where one thread's copy of the four the compiled object carries
      # stands -- the flag, the hook's address, the pointer it is handed, and
      # what a failed call answers C with -- with the Ruby objects `#on_error` was given
      # held beside them, so that nothing the C may still call is collected.
      ErrorState = Struct.new(:flag, :hook, :data, :standin, :held)
      private_constant :ErrorState

      # Where those copies are kept, per thread.  A thread variable rather
      # than a fiber-local one, because what is being tracked is the C's own
      # storage: every fiber running on a thread reaches that thread's copy.
      THREAD_STATES = :carray_jit_error_states
      private_constant :THREAD_STATES

      # This thread's, resolved by asking the object where they stand and
      # kept for as long as the thread lives -- a thread's copies do not
      # move.  Nil where the body cannot fail at all: one that neither
      # divides nor raises is compiled without a flag, and has no failure to
      # report rather than an unread one.
      def error_state
        return nil unless @error_state
        thread = Thread.current
        kept = thread.thread_variable_get(THREAD_STATES)
        unless kept
          kept = {}
          thread.thread_variable_set(THREAD_STATES, kept)
        end
        # By symbol, which carries a digest of the body: two functions with
        # the same symbol are one compiled object and one set of copies.
        kept[@symbol] ||= resolve_error_state
      end

      def resolve_error_state
        out = String.new("\0" * (4 * Native::POINTER_SIZE))
        @error_state.call(out)
        flag, hook, data, standin = out.unpack("J4")
        ErrorState.new(flag, hook, data, standin, nil)
      end

      # 0 where the body cannot fail at all.
      def error_code
        state = error_state
        state ? Native.read(state.flag, 4).unpack1("l") : 0
      end

      def write_error (code)
        state = error_state
        Native.write(state.flag, [code].pack("l")) if state
      end

      # The hook's address, cleared for the length of one call from Ruby,
      # and put back afterwards.
      def disarm_hook
        state = error_state
        return nil unless state
        held = Native.read(state.hook, Native::POINTER_SIZE)
        Native.write(state.hook, "\0" * Native::POINTER_SIZE)
        held
      end

      def rearm_hook (held)
        state = error_state
        Native.write(state.hook, held) if state && held
      end

      # What a window does at its two ends.  `#watching` is these with a
      # block between them, and `CArray::JIT.watching` is these over several
      # functions at once -- which is why they are named rather than written
      # inline in the one method that had them.
      #
      # `hook` is the `[address, data]` a window wants a hook of its own for,
      # and `standin` what it wants a failed call to answer C with; nil for
      # either leaves whatever is set alone.
      def open_window (hook = nil, standin = nil)
        outer = error_code
        write_error(0)
        [outer, hook && hold_hook(*hook), standin && hold_standin(standin)]
      end

      # What this window's calls reported, with the flag, the hook and the
      # stand-in put back as they were found.
      def close_window (opened)
        outer, held, standin = opened
        code = error_code
        write_error(outer)
        restore_hook(held)
        restore_standin(standin)
        code
      end

      # This window's hook set and the one it displaced handed back, so that
      # the window can put it there again.  `#on_error` writes these two
      # pointers; what it has no way to do is read them, and a window that
      # brings a hook of its own has to -- otherwise it leaves with the
      # owner's gone and nothing said about it.
      def hold_hook (address, data)
        state = error_state
        return nil unless state
        held = [Native.read(state.hook, Native::POINTER_SIZE),
                Native.read(state.data, Native::POINTER_SIZE), state.held]
        on_error(address, data)
        held
      end

      def restore_hook (held)
        state = error_state
        return unless state && held
        Native.write(state.hook, held[0])
        Native.write(state.data, held[1])
        state.held = held[2]
      end

      # This window's stand-in written, and the one it displaced handed back.
      # Held as the eight bytes rather than as a number, so that whatever was
      # there goes back exactly as it stood.
      def hold_standin (value)
        state = error_state
        return nil unless state
        held = Native.read(state.standin, 8)
        Native.write(state.standin, [value].pack("q"))
        held
      end

      def restore_standin (held)
        state = error_state
        Native.write(state.standin, held) if state && held
      end

      def raise_for (code)
        if (failure = CGenerator::FIXED_FAILURES[code])
          raise failure[0], failure[1]
        end
        case code
        when 0 then nil
        when 1 then raise ZeroDivisionError, "divided by 0"
        when 2 then raise IndexError, "index out of range"
        when 3 then raise ArgumentError,
                            CLAMP_BOUNDS_MESSAGE
        when 4 then raise ArgumentError,
                            "comparison with a NaN failed, so `clamp` has " \
                            "no answer"
        when 5 then raise Math::DomainError,
                            "Numerical argument is out of domain - gamma"
        else
          # `raise "..."` in the body.  The message did not come back through
          # the C -- it was registered when this was compiled -- so it is
          # looked up here, and a kernel that pasted the same body looks the
          # same message up under the same code.
          message = @raise_messages[code]
          raise Error, "#{label} reported #{code}, which is no failure it " \
                       "was compiled to report" unless message
          raise RuntimeError, message
        end
      end

      # What an argument that is not a CArray has to be, checked before the C
      # is reached.  The layer below hands a pointer parameter whatever it is
      # given -- an Integer as an address, a String as its bytes -- so a number
      # passed where an array was meant was read as an address and the process
      # stopped on a segmentation fault.  A pointer to numbers takes a CArray,
      # `nil` for a null pointer, or an address object the caller made on
      # purpose; anything else is refused here.
      #
      # An Integer for an integer parameter is checked against the range of the
      # parameter, as Ruby checks one handed to its own C functions: 300 for a
      # `uint8_t` arrived as 44 and -1 as 255.  A Float there is left to the
      # layer, which truncates it as Ruby does.
      #
      # `nil` is the null pointer, and a body may ask whether one came.  A
      # body that indexes a pointer and never asks reads through whatever it
      # is handed, so nil for that parameter is refused here.  A body that
      # asks in one place and indexes unasked in another is not caught: what
      # is checked is whether the body asks at all.
      def check_plain_argument (argument, type, position)
        if type.indexable?
          if argument.nil? && @required_pointers.include?(position)
            raise TypeError,
                  "`#{type.text}` is given nil, and the body indexes it " \
                  "without asking whether one came; pass a CArray, or have " \
                  "the body ask, as in `if p` or `p.nil?`"
          end
          return if argument.nil? || Native.address?(argument)
          raise TypeError,
                "`#{type.text}` takes a CArray, or nil for a null pointer, " \
                "and this is #{argument.is_a?(Numeric) ? "the number #{argument}" : "of class #{argument.class}"}"
        end
        range = Native::INTEGER_RANGES[type.abi]
        if range && argument.is_a?(Integer) && !range.cover?(argument)
          raise RangeError,
                "`#{type.text}` holds #{range.begin} to #{range.end}, and " \
                "this is #{argument}"
        end
      end

      # What a pointer parameter will accept, and what has to be true of it.
      # The length is checked only where the declaration carried one: C's own
      # rule is that an unsized pointer is the caller's responsibility, and
      # writing `coef[3]` is how the caller asks to be checked.
      def check_array (array, type)
        wanted = CDeclaration::DATA_TYPES.fetch(type.element.abi)
        unless array.data_type_name == wanted.to_s
          raise Unsupported,
                "`#{type.text}` takes a #{wanted} array, and this one is " \
                "#{array.data_type_name}"
        end
        if type.sized? && array.elements < type.array
          raise Unsupported,
                "`#{type.text}` reads #{type.array} " \
                "#{type.array == 1 ? 'element' : 'elements'}, and this array " \
                "has #{array.elements}"
        end
        if array.has_mask?
          # The same thing the kernel refuses when it hands one of its arrays
          # over: a masked cell's bytes are out of contract, and a C function
          # has no mask to consult, so it would read whatever is underneath.
          # Refusing it here as well is what keeps `f.call` and `f.block.call`
          # the same body run two ways -- the block reaches an UNDEF and says
          # so, and the C would have quietly used the number beneath it.
          raise Unsupported,
                "`#{type.text}` is handed an array carrying a mask, and a " \
                "C function has no mask to read; the values under a mask are " \
                "not values, so `#strip_mask(fill)` is what says what the C " \
                "should see there"
        end
        # A pointer is reached contiguously -- `p[i]` with no stride -- and
        # only an entity is laid out that way, so a view is packed into one
        # for the call and copied back afterwards if the C may write to it.
        #
        # `#to_ca` is not the way to pack one: it answers self for a view as
        # well as for an entity, so reaching for it here handed the C a
        # view's base pointer to walk contiguously, which wrote over its
        # neighbours without a word.  `#copy` is the one that always makes an
        # entity.
        Access.classify(array)[:entity] ? array : array.copy
      end

      def computation_of (type, role)
        return type.computation unless type.opaque?
        raise Unsupported,
              "`#{label}` #{role} `#{type.text}`, which is a slot in the " \
              "signature rather than a value a kernel can compute with"
      end

    end

    # Reads the subset of C declarations a signature may be written in.
    #
    # Native is asked what it is good at -- what type a spelling is on this
    # machine -- and this decides what that answer throws away: whether a
    # parameter is a pointer, and what it was a pointer to.  Between them a
    # prototype yields both what is needed to call a function and what is
    # needed to write one.
    # @private
    module CDeclaration

      # The words a type may be spelled with.  `<stdint.h>`'s exact-width
      # names are here because C has them; there is no `float64_t`
      # because C has no such type -- its integer types have exact-width
      # aliases and its floating types are `float` and `double`.
      KEYWORDS = %w[
        const unsigned signed void char short int long float double
        _Complex complex
        int8_t int16_t int32_t int64_t
        uint8_t uint16_t uint32_t uint64_t
        size_t ssize_t ptrdiff_t intptr_t uintptr_t
      ].freeze

      # Native has no type for a C99 complex -- a call from Ruby has nowhere
      # to put one -- so these stand where a name in Native::TYPES stands
      # elsewhere, and one reaching Native by mistake is refused there rather
      # than taken for a wrong width.
      COMPLEX_CODES = { "double" => :double_complex,
                        "float"  => :float_complex }.freeze

      # `double complex` is `<complex.h>`'s spelling of `double _Complex`,
      # and both are written; which words a declaration used says nothing
      # about what it declared.
      COMPLEX_WORDS = %w[_Complex complex].freeze

      # A call from Ruby has no `long double` to make, and the parser behind
      # Native takes it for `long` without saying so, so it is refused by name
      # rather than asked about.
      REFUSED = {
        "long double" => "`long double` is not a type this reads: there is " \
                         "nothing here to call with one, and taking it for " \
                         "`long` would be the wrong width without saying so",
        "long double _Complex" =>
          "`long double _Complex` is not a type this reads: there is no " \
          "long double here to make one of",
      }.freeze

      # The words C builds its integer types from.  They may come in any
      # order and `int` may be left out -- `unsigned`, `long unsigned int`
      # and `int unsigned` are all C -- while the parser behind Native reads
      # only some of those orders, fails on a bare `unsigned`, and reads `int
      # unsigned` as a signed int without saying so.  So a spelling made only
      # of these is counted here and handed to Native in the one order it
      # reads.
      INTEGER_WORDS = %w[signed unsigned char short int long].freeze

      # The CArray data type a pointer parameter takes, by the type Native
      # gave its element.  This is the table CGenerator::STORAGE_C_TYPES
      # already holds, read the other way round -- nothing new is decided
      # here about how a C type and a CArray type correspond.
      DATA_TYPES = {
        :double_complex => :cmplx128,
        :float_complex  => :cmplx64,
        :double         => :float64,
        :float          => :float32,
        :char           => :int8,
        :uchar          => :uint8,
        :short          => :int16,
        :ushort         => :uint16,
        :int            => :int32,
        :uint           => :uint32,
        :long           => :int64,
        :long_long      => :int64,
        # `unsigned long` and `size_t` arrive as the same type, and
        # `uint64_t` as the other one.
        :ulong          => :uint64,
        :ulong_long     => :uint64,
      }.freeze

      # Types Native may answer, mapped to what a kernel computes them in.
      # Absent means the type may be written down but holds no value a body
      # can compute with -- `void`, and a pointer to it.
      COMPUTATION = {
        # A `float _Complex` computes in double complex, as a `float`
        # computes in double: the declaration says what the signature is,
        # and the body works in what Ruby would have worked in.
        :double_complex => :complex,
        :float_complex  => :complex,
        :double         => :double,
        :float          => :double,
        :char           => :int64,
        :uchar          => :int64,
        :short          => :int64,
        :ushort         => :int64,
        :int            => :int64,
        :uint           => :int64,
        :long           => :int64,
        :long_long      => :int64,
        # uint64 is a computation type of its own, precisely because int64
        # cannot carry what it holds; CArray has the array to match.
        :ulong          => :uint64,
        :ulong_long     => :uint64,
      }.freeze

      module_function

      # Splits a prototype into [name, return CType, parameter CTypes].  The
      # name is nil for the anonymous form, `double (*)(double)` -- the
      # spelling C already has for the type of a function pointer, which is
      # what this hands out.
      def parse (prototype)
        unless prototype.is_a?(String)
          raise Unsupported,
                "a C prototype is expected, as in `\"double j0(double)\"`; " \
                "got #{prototype.class}"
        end
        text = prototype.strip.sub(/;\z/, "")
        name, return_text, parameter_text = split(text, prototype)
        parameters = split_parameters(parameter_text).map { |part|
          read_type(part, prototype)
        }
        # `f(void)` takes nothing, which is not the same as taking a void.
        parameters = [] if parameters.size == 1 &&
                           parameters.first.text == "void"
        [name, read_type(return_text, prototype), parameters]
      end

      def split (text, prototype)
        if (match = /\A(.+?)\(\s*\*\s*\)\s*\((.*)\)\z/m.match(text))
          [nil, match[1], match[2]]
        elsif (match = /\A(.+?[\s\*])([A-Za-z_]\w*)\s*\((.*)\)\z/m.match(text))
          [match[2], match[1], match[3]]
        else
          raise Unsupported,
                "`#{prototype}` does not read as a C prototype; write it as " \
                "`double j0(double)` to bind one, or `double (*)(double)` " \
                "for one with no name"
        end
      end

      # Top-level commas only.  Nothing in the supported subset nests, so this
      # is a split -- written out so that admitting something that does nest
      # is a change in one place.
      def split_parameters (text)
        return [] if text.strip.empty?
        text.split(",").map(&:strip)
      end

      # The names a declaration gave its parameters, in order, with `nil`
      # where it gave none.
      #
      # `read_type` drops them, and for every other spelling that is right:
      # nothing reads a parameter's name for a function bound from a library,
      # and one compiled from a block takes its parameters from the block.
      # `jit_call` is where they stop being decorative -- there the names are
      # what binds the call to the locals around it -- so they are read here
      # rather than kept on a type, where a name does not belong.
      def parameter_names (prototype)
        text = prototype.strip.sub(/;\z/, "")
        _, _, parameter_text = split(text, prototype)
        parts = split_parameters(parameter_text)
        return [] if parts.size == 1 && parts.first.strip == "void"
        parts.map { |part| parameter_name(part) }
      end

      # The same grammar `read_type` reads, answering the name it throws
      # away.  Written out beside it rather than folded into it: `read_type`
      # is asked about a return type too, and a return type has no name.
      def parameter_name (text)
        stripped = text.strip.sub(/\[\s*\d*\s*\]\s*\z/, "")
        words = stripped.split(/\s+|(?=\*)|(?<=\*)/).reject(&:empty?)
        words.shift while words.first && KEYWORDS.include?(words.first)
        words.shift while words.first == "*"
        last = words.first
        # A Symbol, which is what a block's parameters are and what the rest
        # of the compiler compares names as.
        last.to_sym if last&.match?(/\A[A-Za-z_]\w*\z/)
      end

      # `[const] <keywords> [*] [name] [[]]` is the whole grammar there is.
      # A parameter's own name is dropped here; `parameter_names` above reads
      # it for the one spelling that needs it.
      def read_type (text, prototype)
        array = nil
        stripped = text.strip.sub(/\[\s*(\d*)\s*\]\s*\z/) {
          array = $1.empty? ? :unsized : $1.to_i
          ""
        }
        words = stripped.split(/\s+|(?=\*)|(?<=\*)/).reject(&:empty?)
        keywords = []
        keywords << words.shift while words.first && KEYWORDS.include?(words.first)
        pointer = false
        while words.first == "*"
          words.shift
          pointer = true
        end
        # Whatever is left can only be the parameter's own name.
        words.shift if words.first&.match?(/\A[A-Za-z_]\w*\z/)
        if keywords.empty? || !words.empty?
          raise Unsupported,
                "`#{text.strip}` in `#{prototype}` is not a type this reads; " \
                "it takes C's own spellings -- `double`, `int32_t`, " \
                "`const double *` and the like"
        end
        build_type(keywords, pointer, array, text, prototype)
      end

      def build_type (keywords, pointer, array, text, prototype)
        spelling = keywords.reject { |word| word == "const" }.join(" ")
        if (reason = REFUSED[spelling])
          raise Unsupported, "#{reason} (in `#{prototype}`)"
        end
        spelling = integer_spelling(spelling, text, prototype)
        # A parameter written as an array is a pointer at the ABI, whatever
        # its declarator says.
        pointer ||= !array.nil?
        written = keywords.join(" ")
        written += if array
                     " [#{array if array.is_a?(Integer)}]"
                   elsif pointer
                     " *"
                   else
                     ""
                   end
        code = if !pointer && (complex = complex_code(spelling))
                 complex
               else
                 abi_code(pointer ? "void *" : spelling, text, prototype)
               end
        # What it points at, for a pointer that points at numbers.  `void *`
        # has no element, which is what keeps it a slot.
        element = nil
        if pointer && spelling != "void"
          element_code = complex_code(spelling) ||
                         abi_code(spelling, text, prototype)
          if COMPUTATION[element_code]
            element = CType.new(spelling, element_code,
                                COMPUTATION[element_code], false, nil, nil,
                                false)
          end
        end
        CType.new(written, code, pointer ? nil : COMPUTATION[code], pointer,
                  array, element, keywords.include?("const"))
      end

      # `long unsigned int` as `unsigned long`, `unsigned` as `unsigned int`:
      # the order Native reads, for a spelling made only of INTEGER_WORDS.
      # Anything else is handed back untouched.  A combination C does not
      # have -- `signed unsigned`, `short long`, three `long`s -- is refused
      # here rather than left to a parser that has been seen to guess.
      def integer_spelling (spelling, text, prototype)
        words = spelling.split(/\s+/)
        return spelling unless words.all? { |word| INTEGER_WORDS.include?(word) }
        count = words.tally
        longs = count.fetch("long", 0)
        base = count.keys & %w[char short]
        if count.values_at("signed", "unsigned", "char", "short", "int")
                .any? { |n| n.to_i > 1 } ||
           (count.key?("signed") && count.key?("unsigned")) ||
           base.size > 1 || (base.any? && longs > 0) || longs > 2 ||
           (count.key?("char") && count.key?("int"))
          raise Unsupported,
                "`#{text.strip}` in `#{prototype}` is not a C integer type"
        end
        sign = count.key?("unsigned") ? "unsigned " : ""
        width = base.first || { 0 => "int", 1 => "long", 2 => "long long" }.fetch(longs)
        # `signed char` is a type of its own in C, apart from plain `char`,
        # and Native reads both as the one byte they are.
        sign = "signed " if width == "char" && count.key?("signed")
        "#{sign}#{width}"
      end

      # The code for a complex spelling, or nil for anything else.  `float
      # _Complex`, `complex float`, `float complex` -- the word may sit on
      # either side, as C allows.
      def complex_code (spelling)
        words = spelling.split(/\s+/)
        return nil unless (words & COMPLEX_WORDS).any?
        COMPLEX_CODES[(words - COMPLEX_WORDS).join(" ")]
      end

      def abi_code (spelling, text, prototype)
        type = Native.c_type(spelling)
        return type if type
        raise Unsupported,
              "`#{text.strip}` in `#{prototype}` is not a type this knows. " \
              "C's own spellings are what this takes, and `float64_t` is not " \
              "one of them -- C's integer types have exact-width names, its " \
              "floating types are `float` and `double`"
      end

    end

    class << self

      # A C function someone else compiled, reached by quoting its
      # declaration:
      #
      #   j0 = CArray.jit_extern("double j0(double)", from: "libgsl")
      #
      # `from` is where to look -- a path or library name, a Fiddle::Handle,
      # or nothing at all, which searches what the process has already loaded.
      #
      # `extern` is C's own word for a body that lives elsewhere, and that is
      # all this does: it asks Native where the function is.  Nothing is
      # compiled here, which is the difference from `jit_function` and the
      # reason the two are not one method with a branch in it.
      #
      # The declaration is C rather than a vocabulary of this compiler's own,
      # because what is declared is a C function and the types it has to meet
      # belong to whatever will call it.  `void *params` is the point of the
      # exercise, not an edge of it.
      def extern (prototype, from: nil, &block)
        refuse_outside_the_main_ractor
        if block
          raise Unsupported,
                "`jit_extern` finds a function already compiled, so a body " \
                "here would be dropped; compile one with `CArray.jit_function`"
        end
        name, return_type, parameters = CDeclaration.parse(prototype)
        unless name
          raise Unsupported,
                "`#{prototype}` names no function to find; give the name, as " \
                "in `double j0(double)` -- or write the body and compile it " \
                "with `CArray.jit_function`"
        end
        bind_c_function(prototype, name, return_type, parameters, from)
      end

      # A C function of your own, written in Ruby and compiled here:
      #
      #   square = CArray.jit_function("double (*)(double)") { |x| x * x + 1 }
      #
      # `double (*)(double)` is the spelling C already has for the type of a
      # function pointer, which is what this hands out.  There is no name
      # because nothing links by name -- the address is what travels -- so a
      # name would have been invented to be looked at once.  Writing one
      # anyway is allowed, and becomes the symbol in the compiled object.
      #
      # What comes back is the same object `jit_extern` hands out, so a kernel
      # calls either without knowing which it has; `compiled?` is where the
      # difference is still visible, along with the block, which it keeps.
      # `CArray.jit_call`: compile the block, read the locals the declaration
      # named, call.
      #
      # Kept per call site rather than per body.  A block literal is a fresh
      # Proc every time the line runs, but its instruction sequence is the
      # site's and does not change -- which is the key `read_block` already
      # caches a block's source under.
      def call_here (prototype, block)
        refuse_outside_the_main_ractor
        site = RubyVM::InstructionSequence.of(block) if
          defined?(RubyVM::InstructionSequence)
        entry = site && call_sites[site]
        unless entry
          names = CDeclaration.parameter_names(prototype)
          if (missing = names.index(nil))
            raise Unsupported,
                  "`#{prototype}` gives parameter #{missing + 1} no name, " \
                  "and a name is what `jit_call` binds by -- it is the local " \
                  "the call reads"
          end
          # A compiled function may already exist somewhere other than this
          # compiler's cache: built ahead of the program and shipped in a
          # shared object, which is what carray-jit-aot does with these same call
          # sites.  A provider is asked before anything is compiled and
          # answers nil for a site that is not its own -- the same position
          # `jit_extern` puts a function from a library in, said about a call
          # rather than about a name.
          compiled = call_provider &&
                     call_provider.call(prototype, block, names)
          unless compiled
            # Nothing answered, so this one is compiled -- and the compiler
            # is loaded here rather than beside the method, so a program
            # whose sites were all answered never loads it.  `require` is
            # idempotent and this runs once per site.
            require "carray/jit"
            compiled = function(prototype, declared_parameters: names, &block)
          end
          entry = [compiled, names]
          call_sites[site] = entry if site
        end
        compiled, names = entry
        scope = block.binding
        compiled.call(*names.map { |local|
          begin
            scope.local_variable_get(local)
          rescue NameError
            raise Unsupported,
                  "`#{prototype}` declares `#{local}`, and there is no local " \
                  "by that name where the call stands. A declaration's " \
                  "parameter names are what `jit_call` binds to"
          end
        })
      end

      def call_sites
        @call_sites ||= {}.compare_by_identity
      end

      # Asked at a `jit_call` site before anything is compiled, and answering
      # nil means "not mine, compile it".  What it is handed is the
      # prototype, the block -- whose binding says which method and which
      # module the site is in -- and the names the declaration gave.  What it
      # answers is anything that responds to `call`.
      #
      # There is one client and it is carray-jit-aot, which builds these same
      # sites into a shared object ahead of the program; a machine running
      # that gem then reaches no compiler.  Left here rather than patched in
      # from there, because a gem reaching into another's method to change
      # what it does is the arrangement that breaks quietly.
      attr_accessor :call_provider

      def function (prototype, declared_parameters: nil, fastmath: nil,
                    &block)
        refuse_outside_the_main_ractor
        unless block
          raise Unsupported,
                "a function is compiled from a block, and none was given -- " \
                "or find one already compiled with " \
                "`CArray.jit_extern(#{prototype.inspect})`"
        end
        name, return_type, parameters = CDeclaration.parse(prototype)
        # The vector forms of the math functions, for the function compiled
        # on its own.  A caller that says nothing follows the process, as a
        # kernel does, and the answer is only true where there are such
        # forms, so that the key and the symbol are the same with and
        # without it everywhere else.
        vector_math = fastmath.nil? ? JIT.fastmath : fastmath
        vector_math = (vector_math && VectorMath.available?) ? true : false
        compile_c_function(prototype, name, return_type, parameters, block,
                           declared_parameters, vector_math)
      end

      # One window over several functions, for a call that is handed more
      # than one address:
      #
      #   CArray::JIT.watching(objective, gradient) do
      #     NLopt.optimize(option, x, minimum)
      #   end
      #
      # Every flag is put down before the block, and every one is read after
      # it -- because a flag nobody reads is a failure that becomes a wrong
      # answer, and then surfaces on an unrelated later window.  Whichever
      # failure comes first in the argument list is the one raised, and a
      # failure raised this way outranks whatever the block raised, for the
      # reason `CFunction#watching` gives: the library is complaining about
      # a stand-in, and the stand-in is the consequence.
      #
      # `on_error:` is the `[hook, data]` pair `CFunction#on_error` takes,
      # set on every function for the length of the window and taken off
      # again afterwards -- with whatever hook was there before put back.
      # That is the difference from calling `#on_error` around the block:
      # the pair can be read back here and cannot be read back from Ruby, so
      # a window that brings its own hook is the only way to borrow one
      # without leaving the owner's gone.
      #
      # `stand_in:` is the number a failed call answers C with, as
      # `CFunction#watching` takes it, and is set on every function watched.
      # Which number is right belongs to the window and not to the body: the
      # same `int (*)(...)` may be handed to a routine that stops on a
      # non-zero status and to one that reads it as a rejected step and tries
      # again, and the body has no way of knowing which it was given to.
      #
      # `nil` in the list is skipped, so an optional gradient or jacobian may
      # be passed as it stands, and a function named twice is watched once.
      # A body that cannot fail has no flag, no hook and no stand-in, and
      # passing one changes nothing -- which is what lets a binding watch
      # what it was given without asking which kind of body it is.
      def watching (*functions, on_error: nil, stand_in: nil)
        armed = functions.compact
        armed.each do |function|
          next if function.is_a?(CFunction)
          raise TypeError,
                "`CArray::JIT.watching` watches compiled functions, and " \
                "#{function.class} is not one -- pass what `jit_function` " \
                "or `jit_extern` answered"
        end
        armed = armed.uniq
        hook = window_hook(on_error)
        standin = window_stand_in(stand_in)
        return yield if armed.empty?
        opened = armed.map { |function|
          function.send(:open_window, hook, standin)
        }
        codes = []
        begin
          result = yield
        rescue StandardError
          # Closed here rather than in the ensure below, so that the failure
          # raised next is raised from inside this rescue and carries the
          # library's own complaint as its cause.
          codes = close_windows(armed, opened)
          opened = nil
          raise_first_failure(armed, codes)
          raise
        ensure
          codes = close_windows(armed, opened) if opened
        end
        raise_first_failure(armed, codes)
        result
      end

      private

      # Every window closed, in the order they were opened, and what each of
      # them saw.  All of them, whatever happened in the block: a flag nobody
      # reads is one that surfaces on an unrelated later window.
      def close_windows (armed, opened)
        armed.zip(opened).map { |function, state|
          function.send(:close_window, state)
        }
      end

      # The first failure among the flags just read, raised as the function
      # that reported it would raise it.  A code of 0 is no failure and is
      # passed over, so this walks the list in the order it was written and
      # stops at the first that has something to say.
      def raise_first_failure (armed, codes)
        armed.zip(codes).each do |function, code|
          function.send(:raise_for, code)
        end
      end

      # The number a window hands the C as a failed call's answer.  An
      # Integer because that is what the object carries it in -- one 64-bit
      # word, cast at the return -- and because a status is a whole number
      # wherever one is read.
      def window_stand_in (stand_in)
        return nil if stand_in.nil?
        unless stand_in.is_a?(Integer)
          raise TypeError,
                "`stand_in:` is the number a failed call answers C with, " \
                "and #{stand_in.class} is not one -- it is cast to whatever " \
                "the body returns, so what is given here is an Integer"
        end
        unless (-(2**63)...2**63).cover?(stand_in)
          raise RangeError,
                "`stand_in:` is carried in one 64-bit word, and " \
                "#{stand_in} does not fit in one"
        end
        stand_in
      end

      def window_hook (on_error)
        return nil if on_error.nil?
        unless on_error.is_a?(Array) && (1..2).cover?(on_error.size)
          raise ArgumentError,
                "`on_error:` takes the hook and the one pointer it is " \
                "handed, as `CFunction#on_error` does -- " \
                "`on_error: [handle[\"nlopt_force_stop\"], option]`"
        end
        [on_error[0], on_error[1]]
      end

      def bind_c_function (prototype, name, return_type, parameters, from)
        handle = library_handle(from)
        begin
          pointer = Native.address(handle, name.to_s)
        rescue Native::LinkError => error
          raise Unsupported,
                "`#{name}` was not found in " \
                "#{from ? from.inspect : "the loaded libraries"} " \
                "(#{error.message}); pass `from:` to say which library it is in"
        end
        CFunction.new(name, prototype, return_type, parameters, pointer)
      end

      # The one function a compiled object holds.  Nothing looks it up by name
      # -- the address is what travels -- but a profiler and a backtrace print
      # it, and a program handing several of these to a solver would otherwise
      # see one name for all of them.  So an anonymous one carries its own
      # digest, and a named one carries the name it was given.
      #
      # Always behind `PREFIX`, though, for the reason stated where it is
      # defined.

      def function_symbol (name, key)
        digest = Digest::SHA256.hexdigest(key.inspect)[0, 12]
        "#{PREFIX}#{name || "function"}_#{digest}"
      end

      def compile_c_function (prototype, name, return_type, parameters, block,
                              declared_parameters = nil, vector_math = false)
        node, source, origin = read_block(block)
        # A function this body calls is pasted into it, so which one it is
        # belongs in the key beside the body's own text.  Two blocks spelled
        # the same that reach different functions are different functions,
        # and without this the first compiled would be handed back for the
        # second -- quietly, since nothing about them differs to look at.
        # `kernel_key` is what a kernel already keys a pasted body by: the
        # signature and the symbol, which carries the digest of the body.  A
        # symbol rather than an address, so the key means the same thing in
        # the next process as in this one.
        called = called_functions(source, node, block, name)
        key = [source, return_type.text, parameters.map(&:text), name,
               declared_parameters, called.values.map(&:kernel_key)]
        # Added only where it is true, so that every key and every symbol
        # made without the vector forms is what it was.
        key << :vector_math if vector_math
        found = function_registry[key]
        return found if found
        function_registry[key] =
          build_c_function(prototype, name, return_type, parameters,
                      source, node, origin, block, function_symbol(name, key),
                      called, declared_parameters, vector_math)
      end

      # The compiled functions the block reaches for, by the name it reaches
      # them by.  Only these: everything else it closes over is refused, and
      # `refuse_captures` is where that is said.  This runs before the
      # registry is consulted, because the key cannot be built without it.
      def called_functions (source, node, block, own_name)
        names = capture_names(source, node) - block.parameters.map(&:last)
        names -= [own_name.to_sym] if own_name
        binding = binding_of(block)
        names.each_with_object({}) do |captured, found|
          value = captured_value(captured, binding)
          # A function compiled here is pasted into this one; one bound from
          # a library is declared and called by its name, which is what it
          # has and what a linker resolves.  Both are functions this body
          # calls, so both are here.
          found[captured] = value if value.is_a?(CFunction)
        end
      end

      # What a name held where the block was written, or nil for one that
      # held nothing.  A constant is looked up as well as a local, because a
      # method body closes over nothing: a `def` that compiles a function
      # reaches the one it calls by a constant or not at all.
      def captured_value (name, binding)
        if name.to_s.start_with?(/[A-Z]/)
          binding.eval(name.to_s)
        elsif binding.local_variable_defined?(name)
          binding.local_variable_get(name)
        end
      rescue NameError
        nil
      end

      # Whether the name held anything at all, which `captured_value` cannot
      # say: a name holding nil and a name that is not there both come back
      # as nil, and only one of them is worth a different message.
      def captured_name_defined? (name, binding)
        if name.to_s.start_with?(/[A-Z]/)
          binding.eval("defined?(#{name})") ? true : false
        else
          binding.local_variable_defined?(name)
        end
      rescue NameError
        false
      end

      def function_registry
        @function_registry ||= {}
      end

      def build_c_function (prototype, name, return_type, parameters,
                       source, node, origin, block, symbol, called = {},
                       declared_parameters = nil, vector_math = false)
        # A function is a function of its parameters.  Whatever else the block
        # reaches for is refused, and the reason differs by what it is -- so
        # the captures are looked at before the body is walked, or the body
        # would raise first and say something less useful.
        # A body written for `jit_call` takes no parameters -- the
        # declaration named them, and the same names are the locals the call
        # reads -- so the arity is the declaration's to state.
        names = declared_parameters || block.parameters.map(&:last)
        unless names.size == parameters.size
          raise Unsupported,
                "`#{prototype}` names #{parameters.size} " \
                "#{parameters.size == 1 ? 'parameter' : 'parameters'}, and " \
                "the block takes #{names.size}"
        end
        refuse_captures(source, node, block, names + called.keys,
                        name && name.to_sym)

        # `void` is a return type a body may have: a function whose work is
        # through its pointer parameters has nothing to hand back, and C says
        # so with the word.  What it cannot be called in is expression
        # position, which is where the value would have been wanted -- that
        # is the same refusal a borrowed `void` function already gets.
        #
        # Every other return type with no computation behind it is a pointer,
        # which a body cannot produce: there is nothing here to take an
        # address of that would outlive the call.
        returns_nothing = return_type.abi == :void &&
                          !return_type.pointer
        unless return_type.computation || returns_nothing
          raise Unsupported,
                "`#{prototype}` returns `#{return_type.text}`, which is no " \
                "value a compiled body can produce"
        end

        # A pointer to numbers is indexable, and `const` says whether it may
        # be written through -- which is the whole of the read/write
        # distinction, spelled the way C spells it.
        pointers = names.zip(parameters).select { |_, type| type.pointer }
                        .to_h { |name, type|
                          [name, type.indexable? ? !type.const : nil]
                        }
        pointer_lengths = names.zip(parameters)
                               .select { |_, type| type.indexable? && type.sized? }
                               .to_h { |name, type| [name, type.array] }
        pointer_types = names.zip(parameters).select { |_, type| type.indexable? }
                             .to_h { |name, type| [name, type.element.computation] }

        # A declaration that gave a name puts that name in scope inside its
        # own body, as C does, so the body can call itself.  An anonymous one
        # has nothing to call itself by, and gets no recursion.
        analyzer = Analyzer.new(source, node: node, function: true,
                                declared_parameters: declared_parameters,
                                returns: !returns_nothing,
                                pointers: pointers,
                                pointer_lengths: pointer_lengths,
                                c_functions: called,
                                recursion: (name && [name.to_sym, parameters,
                                                     return_type.computation]))
        names = analyzer.parameter_names
        # A pointer is not a value however it is spelled: `void *` cannot be
        # reached at all, and one that points at numbers has to be indexed.
        by_name = names.zip(parameters).to_h
        loose = analyzer.scalar_names.find { |name|
          by_name[name] && by_name[name].pointer
        }
        if loose
          type = by_name.fetch(loose)
          raise Unsupported,
                (if type.indexable?
                   "`#{loose}` is declared `#{type.text}`, which is a pointer; " \
                   "index it, as in `#{loose}[0]`, or ask whether one came, " \
                   "as in `if #{loose}` or `#{loose}.nil?`"
                 else
                   "`#{loose}` is declared `#{type.text}`, which is a slot in " \
                   "the signature rather than a value; the body cannot read " \
                   "it, only ask whether it was filled, as in `#{loose}.nil?`"
                 end)
        end
        # A parameter of any computation type the body can work in, uint64
        # included.  A kernel's captures have three buses to travel in and
        # uint64 is not one of them, but these are not captures: they are the
        # parameters of this function's own C signature, and arrive in the
        # type the declaration named.  So `size_t n` is a value the body can
        # be handed, which is the point -- it is how the C that counts bytes
        # is spelled.
        types = names.zip(parameters).reject { |_, type| type.pointer }
                     .to_h { |parameter, type| [parameter, type.computation] }

        assignment = TypeAssignment.new(analyzer.body, {}, {}, called,
                                        scalar_types: types,
                                        pointer_types: pointer_types)
        generator = CGenerator.new(analyzer, {}, assignment.scalar_types,
                                   c_functions: called,
                                   origin: origin, block_source: source,
                                   scalar_parameters: types.keys,
                                   vector_math: vector_math)
        c_source = generator.generate_function(
          symbol, names, parameters, return_type.text, return_type.computation)
        # A signature carrying a complex by value gets a second entry point
        # for Ruby to reach it by, since a call from Ruby has no such type
        # to call with.  Only such a signature: everything else is called directly,
        # and pays nothing for a road it does not take.
        shim_symbol = nil
        if return_type.complex? || parameters.any?(&:complex?)
          shim_symbol = "#{symbol}_from_ruby"
          c_source += shim_source(shim_symbol, symbol, names, parameters,
                                  return_type)
        end
        handle, = Compiler.build(c_source, symbol, header: generator.provenance)
        # Where the body can divide by zero or reach outside an array, the
        # object carries a place to say so.  Reading it is what lets a call
        # from Ruby raise what the same expression raises in Ruby.
        #
        # The place is the calling thread's, and a thread-local is not a name
        # the loader can hand an address for, so what is taken here is the
        # accessor beside it -- called once per thread, from that thread.  It
        # is named after the body, the four it answers for being `static`, so
        # that two objects generated this way can be linked side by side.
        error_state = if generator.uses_error_flag?
                        accessor = CGenerator.error_state_name(symbol)
                        Native.function(Native.address(handle, accessor),
                                        [:pointer], :void, release_gvl: true,
                                        name: accessor)
                      end
        # A body that reports failures is generated a second time for pasting,
        # with the flag as a parameter.  A second generator rather than the
        # same one twice: what it emitted is what it holds, and the two forms
        # differ from the first statement that can fail onwards.
        pasted = generator
        if generator.uses_error_flag?
          pasted = CGenerator.new(analyzer, {}, assignment.scalar_types,
                                  c_functions: called,
                                  origin: origin, block_source: source,
                                  scalar_parameters: types.keys)
          pasted.generate_function(symbol, names, parameters, return_type.text,
                                   return_type.computation,
                                   error_parameter: true)
        end
        CFunction.new(name, prototype, return_type, parameters,
                  Native.address(handle, symbol),
                  symbol: symbol,
                  shim: shim_symbol && Native.address(handle, shim_symbol),
                  block: block, c_source: generator.provenance + c_source,
                  origin: origin, error_state: error_state,
                  definition: pasted.function_definition,
                  helpers: pasted.helper_needs,
                  dependencies: called.values,
                  takes_error: generator.uses_error_flag?,
                  raise_messages: generator.raise_messages,
                  required_pointers:
                    (analyzer.indexed_pointers - analyzer.asked_pointers)
                      .filter_map { |pointer| names.index(pointer) })
      end

      # The entry point a call from Ruby takes where the signature carries a
      # complex by value.  Each complex argument arrives as the two doubles
      # C99 lays one out as, and a complex result is written back the same
      # way; every other parameter keeps its own type, so a pointer is still
      # a pointer and an integer is still that integer.
      #
      # It calls the function rather than repeating it, so there is one body
      # and both roads reach it.
      def shim_source (shim_symbol, symbol, names, parameters, return_type)
        declarations = names.zip(parameters).map { |name, type|
          type.complex? ? "const double *#{name}" : type.declare(name)
        }
        passed = names.zip(parameters).map { |name, type|
          next name unless type.complex?
          "#{type.complex_build}(#{name}[0], #{name}[1])"
        }
        call = "#{symbol}(#{passed.join(', ')})"
        if return_type.complex?
          declarations << "double *carray_jit_result"
          body = <<~C
            #{return_type.text} carray_jit_value = #{call};
              carray_jit_result[0] = creal(carray_jit_value);
              carray_jit_result[1] = cimag(carray_jit_value);
          C
          head = "void"
        else
          body = "#{return_type.computation ? 'return ' : ''}#{call};\n"
          head = return_type.text
        end
        <<~C

          /* A call from Ruby has no type for a C99 complex, so it comes
             through here: the complex arguments arrive as the two doubles
             one is laid out as, and a complex result goes back the same way.
             A kernel calls the function above directly, C to C. */
          #{head}
          #{shim_symbol} (#{declarations.join(', ')})
          {
            #{body.strip}
          }
        C
      end

      # Nothing outside the parameter list may be reached.  A number could in
      # principle be written into the C as a literal, and another c_function's
      # address as a constant -- but both would put something in the compiled
      # object that no key covers, so an object built for one capture would be
      # handed back for another.  The kernel path avoids that by passing
      # captures in buffers at call time; a C function has no buffers, so its
      # parameters are its whole surface.
      #
      # Read the other way round, this is what makes the body's text and the
      # signature a complete key: with nothing captured, they settle which
      # function it is.  And it is what makes the compiled object pure C -- it
      # touches no Ruby value and references no Ruby symbol, so the address is
      # safe to call from a thread that holds no GVL, which is more than a
      # Ruby-defined callback usually manages.
      def refuse_captures (source, node, block, parameters, own_name = nil)
        captured = capture_names(source, node) - parameters
        # The function's own name is not a capture: it is the declarator's,
        # in scope inside the body it heads, exactly as C has it.  What the
        # local holds while the body is being compiled is nothing -- the
        # assignment has not happened yet -- and the compiled call reaches
        # the symbol, not the local.
        captured -= [own_name] if own_name
        return if captured.empty?
        name = captured.first
        value = captured_value(name, binding_of(block))
        # A CFunction never reaches here: `called_functions` took both
        # kinds above -- compiled ones to paste, borrowed ones to declare and
        # call by name -- so neither is a capture by the time this runs.
        if value.is_a?(CArray::Rng)
          # A generator has state, and a compiled function has nowhere to
          # keep one -- the same reason a borrowed address is refused above.
          # A kernel is handed its operands at every call and can be given
          # the state among them; a function's arguments are the ones its
          # declaration named, and adding one behind the caller's back would
          # change the C signature it was promised.  So the state is named,
          # and the body draws from it the way the generator's own C does.
          raise Unsupported,
                "this function reaches `#{name}`, which is a generator; a " \
                "compiled function has nowhere to keep its state. Take the " \
                "state as a parameter -- declare `int64_t state[4]` and pass " \
                "`#{name}.state` -- or draw in the kernel that calls this, " \
                "where `random(rng: #{name})` works"
        end
        unless captured_name_defined?(name, binding_of(block))
          raise Unsupported,
                "`#{name}` is not defined where the block was written"
        end
        kind = value.is_a?(CArray) ? "an array" : "a value"
        raise Unsupported,
              "this function reaches `#{name}`, which is #{kind} outside it; " \
              "a compiled function takes everything it needs through its " \
              "parameters, so name it as one"
      end

      def library_handle (from)
        case from
        when nil             then Native.loaded_libraries
        when Native::Library then from
        when String          then Native.open_library(from, global: true)
        else
          raise Unsupported,
                "`from:` takes a library name or a #{Native::Library}, " \
                "got #{from.class}"
        end
      end

    end

  end
end
