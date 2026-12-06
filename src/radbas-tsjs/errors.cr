module Radbas::TSJS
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

  # The stack limit was hit. Scripts can catch it as a `RangeError`, and can
  # throw an identical one themselves, so it is a `ScriptError` like any
  # other: it tells what the script did, not that the host failed.
  class StackOverflowError < ScriptError
    def initialize(stack : String? = nil)
      super("RangeError", "Maximum call stack size exceeded", stack)
    end
  end

  # Fails a host function with a message that scripts may see.
  #
  # Raised in a host function (or module loader), scripts get an `Error`
  # named `HostError` with this message. Every other exception that isn't a
  # `Radbas::TSJS::Error` reaches scripts as `HostError: internal error`: its
  # message may hold internal details. Uncaught, it surfaces in Crystal as a
  # `HostError` whose `cause` is the original exception.
  class HostError < ScriptError
    def initialize(message : String, cause : Exception? = nil)
      super("HostError", message, nil, cause)
    end
  end

  # The time budget of the run was exceeded, or a TypeScript transform took
  # too long.
  class TimeoutError < Error
    def initialize(message = "time budget exceeded")
      super
    end
  end

  # The run's `CancelToken` was cancelled.
  class CancelledError < Error
    def initialize(message = "run was cancelled")
      super
    end
  end

  # The memory limit was hit. Scripts can't catch it.
  class MemoryError < Error
    def initialize(message = "memory limit exceeded")
      super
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

  # A TypeScript source is larger than `Radbas::TSJS.max_source_size`.
  class SourceTooLargeError < Error
  end

  # The API was used in a way it doesn't support: a context used outside its
  # `Runtime#with_context` block or from another fiber, a TypeScript module
  # in a runtime without a transform, a setting changed too late.
  class UsageError < Error
  end
end
