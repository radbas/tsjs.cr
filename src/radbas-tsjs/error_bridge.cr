module Radbas::TSJS
  # Maps JavaScript exceptions to Crystal errors, and Crystal exceptions to
  # thrown JavaScript errors. Internal; one per context.
  #
  # :nodoc:
  class ErrorBridge
    # A timeout, cancellation or memory error raised in Crystal while
    # JavaScript was on the stack (host function, module loader). It is
    # thrown as uncatchable and raised again once control is back in Crystal,
    # even if the engine turned it into a rejection.
    getter fatal : Error?

    # The error object last thrown for a Crystal error, so that it maps back
    # to that error if it ends up uncaught. Only the latest one is kept:
    # keeping every one would let a script grow host memory without bound by
    # catching errors in a loop.
    @last_thrown : {LibQuickJS::JSValue, Error}?

    def initialize(@raw : LibQuickJS::JSContext, @budget : Budget)
    end

    def check_fatal! : Nil
      if error = @fatal
        raise error
      end
    end

    # Throws *ex* into JavaScript as an `Error` object and returns
    # JS_EXCEPTION.
    #
    # - `TimeoutError`, `CancelledError` and `MemoryError` are uncatchable
    #   and become `#fatal`.
    # - Other `Radbas::TSJS::Error`s keep their name and message: the library
    #   writes them, from what the script did.
    # - Anything else becomes `HostError: internal error`, with *ex* as cause.
    #   Raise a `HostError` to give scripts a message.
    def throw(ex : Exception) : LibQuickJS::JSValue
      uncatchable = false
      error = case ex
              when TimeoutError, CancelledError, MemoryError
                uncatchable = true
                @fatal ||= ex
                ex
              when Error
                ex
              else
                HostError.new("internal error", cause: ex)
              end
      name, message = case error
                      when ScriptError then {error.name.presence || "Error", error.js_message}
                      else                  {error.class.name.split("::").last, error.message || ""}
                      end
      object = LibQuickJS.JS_NewError(@raw)
      return object if QJS.exception?(object)
      LibQuickJS.JS_SetPropertyStr(@raw, object, "name", QJS.new_string(@raw, name))
      LibQuickJS.JS_SetPropertyStr(@raw, object, "message", QJS.new_string(@raw, message))
      remember(object, error)
      LibQuickJS.JS_SetUncatchableError(@raw, object) if uncatchable
      LibQuickJS.JS_Throw(@raw, object)
    end

    # Maps *object* back to *error* if it ends up uncaught (replacing the
    # previous mapping).
    def remember(object : LibQuickJS::JSValue, error : Error) : Nil
      return unless QJS.object?(object)
      clear
      @last_thrown = {LibQuickJS.JS_DupValue(@raw, object), error}
    end

    def known?(exception : LibQuickJS::JSValue) : Bool
      !known(exception).nil?
    end

    # Frees the remembered error object.
    def clear : Nil
      if last = @last_thrown
        LibQuickJS.JS_FreeValue(@raw, last[0])
        @last_thrown = nil
      end
    end

    # Takes the pending exception and returns the error to raise.
    def take(compiling : String? = nil) : Error
      exception = LibQuickJS.JS_GetException(@raw)
      begin
        to_error(exception, compiling)
      ensure
        LibQuickJS.JS_FreeValue(@raw, exception)
      end
    end

    # The error to raise for a thrown value: an interrupt (timeout,
    # cancellation) or a fatal error wins over whatever was thrown. Doesn't
    # take ownership.
    def to_error(exception : LibQuickJS::JSValue, compiling : String? = nil) : Error
      if error = @budget.error || @fatal
        return error
      end
      describe(exception, compiling)
    end

    # The error that describes a thrown value, ignoring interrupts. With
    # *compiling*, a JavaScript SyntaxError becomes a `Radbas::TSJS::SyntaxError`
    # located in that file. Doesn't take ownership.
    #
    # Reads `name`, `message` and `stack`, which may run getters: callers that
    # must not run user JavaScript force the budget's interrupt first.
    def describe(exception : LibQuickJS::JSValue, compiling : String? = nil) : Error
      if error = known(exception)
        return error
      end
      # The engine throws null when it runs out of memory while building the
      # out-of-memory error.
      return MemoryError.new if QJS.null?(exception) || QJS.uninitialized?(exception)

      unless LibQuickJS.JS_IsError(exception)
        return ScriptError.new("", QJS.to_s?(@raw, exception) || "uncaught exception")
      end
      describe_error_object(exception, compiling)
    end

    private def describe_error_object(exception : LibQuickJS::JSValue, compiling : String?) : Error
      name = QJS.string_property?(@raw, exception, "name") || "Error"
      message = QJS.string_property?(@raw, exception, "message") || ""
      stack = QJS.string_property?(@raw, exception, "stack")

      # Only the engine makes uncatchable errors, so a script can't fake this.
      if LibQuickJS.JS_IsUncatchableError(exception) && name == "InternalError" && message == "out of memory"
        MemoryError.new
      elsif name == "RangeError" && message == "Maximum call stack size exceeded"
        StackOverflowError.new(stack)
      elsif compiling && name == "SyntaxError"
        syntax_error(message, stack, compiling)
      else
        ScriptError.new(name, message, stack)
      end
    end

    private def known(exception : LibQuickJS::JSValue) : Error?
      last = @last_thrown || return
      last[1] if QJS.object?(exception) && last[0].u == exception.u
    end

    # The engine puts a syntax error's location only in its stack:
    # "    at file.ts:2:5".
    private def syntax_error(message : String, stack : String?, filename : String) : SyntaxError
      if stack && (match = stack.match(/at (.*):(\d+):(\d+)/))
        SyntaxError.new(message, match[1], match[2].to_i, match[3].to_i)
      else
        SyntaxError.new(message, filename)
      end
    end
  end
end
