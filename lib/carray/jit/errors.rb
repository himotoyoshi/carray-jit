class CArray
  module JIT

    # The base of every error this gem raises.
    class Error < StandardError
    end

    # Raised when a kernel falls outside the recognized subset.  Callers that
    # want the Ruby evaluator instead of a hard failure rescue this.
    class Unsupported < Error

      # @return [Prism::Location, nil] where in the block the construct is, or
      #   `nil` when the message names no place.
      attr_reader :location

      # @param message [String] what was refused.
      # @param location [Prism::Location, nil] where it is in the block; when
      #   given, the line and column are appended to the message.
      def initialize (message, location = nil)
        @location = location
        if location
          super("#{message} (at line #{location.start_line}, column #{location.start_column})")
        else
          super(message)
        end
      end

    end

    # Raised when the C compiler rejects generated source, or the shared
    # object cannot be loaded.  Never a fallback condition -- it means the
    # generator emitted something wrong.
    class CompilationError < Error
    end

    # Every entry that compiles or calls reaches C through the layer in
    # Native, and that layer makes no call from a Ractor other than the main
    # one.  Without this the first thing to fail was a write to this module's
    # own state, and the error named that instead of the reason.  It stands
    # here because `jit_call` is loaded without the rest of the compiler.
    def self.refuse_outside_the_main_ractor
      return if Ractor.current == Ractor.main
      raise Unsupported,
            "carray-jit compiles and calls a kernel in the main Ractor only; " \
            "the layer it calls C through makes no call from another Ractor. " \
            "`CArray.fuse` works in every Ractor, without the compiler"
    end

    # What Ruby says when `clamp` is given its bounds the wrong way round.  A
    # kernel raises with Ruby's class and Ruby's words, and the words differ
    # between versions of Ruby, so they are asked of the Ruby that is running.
    CLAMP_BOUNDS_MESSAGE = begin
      1.clamp(1, 0)
    rescue ArgumentError => error
      error.message.freeze
    end

  end
end
