module Radbas::TSJS
  # Moves values across the boundary as JSON. Internal; one per context.
  #
  # :nodoc:
  class JSONBridge
    def initialize(@raw : LibQuickJS::JSContext, @errors : ErrorBridge)
    end

    # Converts *value* to JSON and frees it.
    def take(value : LibQuickJS::JSValue) : JSON::Any
      to_json_any(value)
    ensure
      LibQuickJS.JS_FreeValue(@raw, value)
    end

    # Converts a JavaScript value to JSON. Doesn't take ownership.
    #
    # `undefined` becomes `nil`. Functions, symbols, BigInt values and cycles
    # raise `ConversionError`. Inside objects and arrays, the rules of
    # `JSON.stringify` apply (functions are dropped, NaN becomes null).
    def to_json_any(value : LibQuickJS::JSValue) : JSON::Any
      return JSON::Any.new(nil) if QJS.undefined?(value)
      raise ConversionError.new("a function can't be converted to JSON") if LibQuickJS.JS_IsFunction(@raw, value)
      raise ConversionError.new("a symbol can't be converted to JSON") if QJS.symbol?(value)
      raise ConversionError.new("a BigInt can't be converted to JSON") if QJS.big_int?(value)

      json = LibQuickJS.JS_JSONStringify(@raw, value, QJS::JS_UNDEFINED, QJS::JS_UNDEFINED)
      if QJS.exception?(json)
        error = @errors.take
        raise error unless error.is_a?(ScriptError)
        raise ConversionError.new(error.js_message, cause: error)
      end
      begin
        return JSON::Any.new(nil) if QJS.undefined?(json)
        text = QJS.to_s?(@raw, json) || raise @errors.take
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
    def to_js(value) : LibQuickJS::JSValue
      parse(value.to_json, "<json>")
    end

    # Parses JSON text to an owned JavaScript value.
    def parse(json : String, filename : String) : LibQuickJS::JSValue
      result = LibQuickJS.JS_ParseJSON(@raw, json, json.bytesize, filename)
      raise @errors.take if QJS.exception?(result)
      result
    end
  end
end
