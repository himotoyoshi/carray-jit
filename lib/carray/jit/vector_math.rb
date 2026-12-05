require "rbconfig"
require "carray/jit/native"

class CArray
  module JIT

    # The vector forms of the math.h functions, where the C library has them.
    #
    # glibc ships `libmvec`, which computes `exp`, `sin` and the like for
    # several values in one call.  gcc calls it from a loop when the function
    # is declared with the `simd` attribute, and no other flag is needed: the
    # declaration says a vector form exists, and the rounding rules, NaN and
    # infinity are what they were.  A loop that calls a math function is then
    # vectorised like any other, where it stayed scalar before.
    #
    # The answers are not the scalar function's.  A vector form is correct to
    # within a few units in the last place (4 was the largest measured, on
    # `cos`), and the cells a vector does not cover at the end of a loop are
    # computed by the scalar function, so one input can give two last bits
    # depending on where in the array it sits.  That is why this belongs to
    # `fastmath`, and why `fastmath: false` leaves it out.
    #
    # Only where it was measured: Linux on x86_64 with glibc.  Everywhere
    # else #functions is empty, a kernel is generated as it always was, and
    # nothing here costs anything.
    module VectorMath

      LIBRARY = "libmvec.so.1"

      # What a kernel can call, by its C name, with how many arguments it
      # takes.  `sqrt` is not here because it is an instruction, not a call.
      CANDIDATES = {
        "exp" => 1, "exp2" => 1, "log" => 1, "log2" => 1, "log10" => 1,
        "sin" => 1, "cos" => 1, "tan" => 1,
        "asin" => 1, "acos" => 1, "atan" => 1,
        "sinh" => 1, "cosh" => 1, "tanh" => 1,
        "asinh" => 1, "acosh" => 1, "atanh" => 1,
        "cbrt" => 1, "erf" => 1, "erfc" => 1,
        "pow" => 2, "atan2" => 2, "hypot" => 2,
      }.freeze

      # The names the x86_64 vector ABI gives one function: a letter for the
      # instruction set, and how many values a vector of it holds, as doubles
      # and as floats.  gcc picks among them by the target, and a declaration
      # promises all of them, so a function is declared only where the
      # library has all four.
      VARIANTS = { "b" => [2, 4], "c" => [4, 8], "d" => [4, 8], "e" => [8, 16] }.freeze

      class << self

        # The functions that have a vector form here: `[c_name, arity, type]`
        # each, `type` being "double" or "float".  Asked of the library once
        # per process, and empty where there is no such library.
        def functions
          @functions ||= find_functions.freeze
        end

        def available?
          !functions.empty?
        end

        # What a generated file declares, after `<math.h>`.  A second
        # declaration of a math.h function is allowed, and the attributes of
        # the two are merged.
        def declarations
          @declarations ||= functions.map { |name, arity, type|
            "__attribute__((simd(\"notinbranch\"), const)) " \
              "#{type} #{name}(#{([type] * arity).join(', ')});\n"
          }.join.freeze
        end

        # The object has to name the library it calls into.  Without this the
        # object still loads, the loader resolving names when they are first
        # called, and the process ends at the first vector call.  A linker
        # leaves the library out of an object that calls nothing in it, so
        # the flag is given for every object.
        def link_flags
          available? ? ["-lmvec"] : []
        end

        private

        def find_functions
          return [] unless RbConfig::CONFIG["host_os"] =~ /linux/ &&
                           RbConfig::CONFIG["host_cpu"] == "x86_64"
          library = begin
            Native.open_library(LIBRARY, global: true)
          rescue Native::LinkError
            return []
          end
          CANDIDATES.flat_map { |name, arity|
            [[name, arity, "double", 0], ["#{name}f", arity, "float", 1]]
          }.select { |name, arity, _, width|
            VARIANTS.all? { |letter, lanes|
              symbol?(library, "_ZGV#{letter}N#{lanes[width]}#{'v' * arity}_#{name}")
            }
          }.map { |name, arity, type, _| [name, arity, type] }
        end

        def symbol? (library, name)
          Native.address(library, name) ? true : false
        rescue Native::LinkError
          false
        end

      end

    end

  end
end
