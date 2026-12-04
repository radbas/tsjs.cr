module TSJS
  # One QuickJS `JSContext`: a fresh global scope and module cache per run.
  #
  # Contexts only exist inside `Runtime#with_context`, which frees them when
  # the block ends. Don't keep a reference to one beyond the block.
  class Context
    # The engine's built-in objects that every context gets.
    #
    # BaseObjects already includes BigInt, and RegExp includes the RegExp
    # compiler (QuickJS-ng 0.15.1). Eval is needed by `JS_Eval`. Left out:
    # WeakRef/FinalizationRegistry (behaviour depends on the GC), Performance,
    # DOMException and atob/btoa.
    INTRINSICS = %w[BaseObjects Date Eval RegExp JSON Proxy MapSet TypedArrays Promise]

    getter runtime : Runtime

    # :nodoc:
    getter raw : LibQuickJS::JSContext

    @freed = false

    protected def initialize(@runtime : Runtime)
      @raw = LibQuickJS.JS_NewContextRaw(runtime.raw)
      raise MemoryError.new("could not create a context") if @raw.null?
      {% for name in INTRINSICS %}
        if LibQuickJS.JS_AddIntrinsic{{ name.id }}(@raw) < 0
          LibQuickJS.JS_FreeContext(@raw)
          raise MemoryError.new("could not create a context")
        end
      {% end %}
      LibQuickJS.JS_SetContextOpaque(@raw, Box.box(self))
    end

    # Runs *code* as a script and returns its completion value as JSON.
    # `undefined` becomes `nil`.
    def eval(code : String, filename : String = "<eval>") : JSON::Any
      enter!
      fn = compile(code, filename, LibQuickJS::JS_EVAL_TYPE_GLOBAL)
      result = check(LibQuickJS.JS_EvalFunction(@raw, fn))
      take_json(result)
    end

    # Frees the context and every value it still owns. Called by
    # `Runtime#with_context`.
    protected def free : Nil
      return if @freed
      @freed = true
      LibQuickJS.JS_FreeContext(@raw)
    end

    # --- entering JavaScript -----------------------------------------------------

    private def enter! : Nil
      raise BusyError.new("context was freed: it can't be used outside Runtime#with_context") if @freed
      @runtime.check_budget!
    end

    # Compiles without running. A syntax error in this source becomes a
    # `SyntaxError` with its location.
    private def compile(code : String, filename : String, flags : Int32) : LibQuickJS::JSValue
      value = LibQuickJS.JS_Eval(@raw, code, code.bytesize, filename,
        flags | LibQuickJS::JS_EVAL_FLAG_COMPILE_ONLY)
      return value unless QJS.exception?(value)
      raise take_exception(compiling: filename)
    end

    # Returns *value*, or raises the pending exception if it is JS_EXCEPTION.
    private def check(value : LibQuickJS::JSValue) : LibQuickJS::JSValue
      raise take_exception if QJS.exception?(value)
      value
    end

    # --- JSON conversion ---------------------------------------------------------------

    # Converts *value* to JSON and frees it.
    protected def take_json(value : LibQuickJS::JSValue) : JSON::Any
      to_json_any(value)
    ensure
      LibQuickJS.JS_FreeValue(@raw, value)
    end

    # Converts a JavaScript value to JSON. Doesn't take ownership.
    #
    # `undefined` becomes `nil`. Functions, symbols, BigInt values and cycles
    # raise `ConversionError`. Inside objects and arrays, the rules of
    # `JSON.stringify` apply (functions are dropped, NaN becomes null).
    protected def to_json_any(value : LibQuickJS::JSValue) : JSON::Any
      return JSON::Any.new(nil) if QJS.undefined?(value)
      raise ConversionError.new("a function can't be converted to JSON") if LibQuickJS.JS_IsFunction(@raw, value)
      raise ConversionError.new("a symbol can't be converted to JSON") if QJS.symbol?(value)
      raise ConversionError.new("a BigInt can't be converted to JSON") if QJS.big_int?(value)

      json = LibQuickJS.JS_JSONStringify(@raw, value, QJS::JS_UNDEFINED, QJS::JS_UNDEFINED)
      if QJS.exception?(json)
        error = take_exception
        raise error unless error.is_a?(ScriptError)
        raise ConversionError.new(error.js_message, cause: error)
      end
      begin
        return JSON::Any.new(nil) if QJS.undefined?(json)
        text = to_crystal_string(json) || raise take_exception
        JSONReader.parse(text)
      rescue ex : JSON::ParseException
        raise ConversionError.new("value can't be converted to JSON: #{ex.message}", cause: ex)
      ensure
        LibQuickJS.JS_FreeValue(@raw, json)
      end
    end

    # Converts a JSON-serializable Crystal value (`JSON::Any`, `Hash`,
    # `Array`, `String`, numbers, `Bool`, `nil`, ...) to an owned JavaScript
    # value.
    protected def to_js(value) : LibQuickJS::JSValue
      json = value.to_json
      check(LibQuickJS.JS_ParseJSON(@raw, json, json.bytesize, "<json>"))
    end

    # `String(value)`; nil if that throws (the exception is cleared).
    protected def to_crystal_string(value : LibQuickJS::JSValue) : String?
      len = uninitialized LibC::SizeT
      ptr = QJS.to_cstring_len(@raw, pointerof(len), value)
      if ptr.null?
        clear_exception
        return
      end
      String.new(ptr, len).tap { LibQuickJS.JS_FreeCString(@raw, ptr) }
    end

    # --- errors ---------------------------------------------------------------------------

    # Takes the pending exception and returns the matching Crystal error.
    # With *compiling*, a JavaScript SyntaxError becomes a `TSJS::SyntaxError`
    # located in that file.
    protected def take_exception(compiling : String? = nil) : Error
      exception = LibQuickJS.JS_GetException(@raw)
      begin
        exception_to_error(exception, compiling)
      ensure
        LibQuickJS.JS_FreeValue(@raw, exception)
      end
    end

    # Maps a thrown JavaScript value to a Crystal error. Doesn't take
    # ownership.
    protected def exception_to_error(exception : LibQuickJS::JSValue, compiling : String? = nil) : Error
      if error = @runtime.interrupt_error
        return error
      end
      # The engine throws null when it runs out of memory while building the
      # out-of-memory error.
      return MemoryError.new if QJS.null?(exception) || QJS.uninitialized?(exception)

      unless LibQuickJS.JS_IsError(exception)
        return ScriptError.new("", to_crystal_string(exception) || "uncaught exception")
      end

      error_object_to_error(exception, compiling)
    end

    private def error_object_to_error(exception : LibQuickJS::JSValue, compiling : String?) : Error
      name = string_property(exception, "name") || "Error"
      message = string_property(exception, "message") || ""
      stack = string_property(exception, "stack")

      if name == "InternalError" && message == "out of memory"
        MemoryError.new
      elsif name == "RangeError" && message == "Maximum call stack size exceeded"
        StackOverflowError.new(stack: stack)
      elsif compiling && name == "SyntaxError"
        syntax_error(message, stack, compiling)
      else
        ScriptError.new(name, message, stack)
      end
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

    # `String(obj[name])`; nil if missing or if reading it throws.
    private def string_property(object : LibQuickJS::JSValue, name : String) : String?
      value = LibQuickJS.JS_GetPropertyStr(@raw, object, name)
      if QJS.exception?(value)
        clear_exception
        return
      end
      begin
        QJS.undefined?(value) ? nil : to_crystal_string(value)
      ensure
        LibQuickJS.JS_FreeValue(@raw, value)
      end
    end

    private def clear_exception : Nil
      LibQuickJS.JS_FreeValue(@raw, LibQuickJS.JS_GetException(@raw))
    end
  end
end
