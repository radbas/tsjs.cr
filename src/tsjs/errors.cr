module TSJS
  # Base class of every error the public API raises.
  class Error < Exception
  end

  # Transforming or compiling source failed.
  #
  # *line* and *column* are 1-based and point into the original source (the
  # TypeScript, not the generated JavaScript). They are `nil` when the engine
  # reports no location.
  class SyntaxError < Error
    getter filename : String
    getter line : Int32?
    getter column : Int32?
    # The message without the location prefix.
    getter js_message : String

    def initialize(@js_message : String, @filename : String, @line : Int32? = nil, @column : Int32? = nil)
      location = String.build do |io|
        io << filename
        if line = @line
          io << ':' << line
          io << ':' << @column if @column
        end
      end
      super("#{location}: #{js_message}")
    end
  end

  # An uncaught JavaScript exception.
  class ScriptError < Error
    # The error's `name`, e.g. `"TypeError"`. Empty when the thrown value
    # isn't an `Error` object (`throw "text"`); its string conversion is then
    # the message.
    getter name : String
    getter js_message : String
    # The JavaScript stack trace, if the error has one.
    getter stack : String?

    def initialize(@name : String, @js_message : String, @stack : String? = nil, cause : Exception? = nil)
      super(@name.empty? ? @js_message : "#{@name}: #{@js_message}", cause)
    end
  end

  # The time budget of `Runtime#with_context` was exceeded.
  class TimeoutError < Error
    def initialize(message = "time budget exceeded")
      super
    end
  end

  # `Runtime#cancel` stopped the run.
  class CancelledError < Error
    def initialize(message = "run was cancelled")
      super
    end
  end

  # The runtime's memory limit was hit.
  class MemoryError < Error
    def initialize(message = "memory limit exceeded")
      super
    end
  end

  # The runtime's stack limit was hit.
  class StackOverflowError < Error
    getter stack : String?

    def initialize(message = "maximum call stack size exceeded", @stack : String? = nil)
      super(message)
    end
  end

  # A promise stays pending and no jobs are left that could settle it.
  class UnsettledPromiseError < Error
    def initialize(message = "promise never settles: it is pending and no jobs are left")
      super
    end
  end

  # The module resolver returned `nil`, or the specifier isn't allowed.
  class ModuleNotFoundError < Error
    getter specifier : String

    def initialize(@specifier : String, message : String? = nil)
      super(message || "module not found: #{specifier}")
    end
  end

  # A value can't be represented as JSON (function, symbol, BigInt, cycle).
  class ConversionError < Error
  end

  # The runtime is already running a context (possibly in another fiber), or
  # was closed.
  class BusyError < Error
  end

  # The source type isn't supported (`.tsx`, `.jsx`, `.cts`, `.cjs`).
  class UnsupportedError < Error
  end
end
