require "json"

module TSJS
  # Owns exactly one reference to a JavaScript value. Internal.
  #
  # There are no finalizers: the owner calls `#free` (or uses `.using`), and
  # every value must be freed before its context.
  struct Value
    getter raw : LibQuickJS::JSValue

    def initialize(@ctx : LibQuickJS::JSContext, @raw : LibQuickJS::JSValue)
    end

    # Yields the value wrapped around *raw* and frees it afterwards.
    def self.using(ctx : LibQuickJS::JSContext, raw : LibQuickJS::JSValue, &)
      value = new(ctx, raw)
      begin
        yield value
      ensure
        value.free
      end
    end

    def free : Nil
      LibQuickJS.JS_FreeValue(@ctx, @raw)
    end

    def undefined? : Bool
      QJS.undefined?(@raw)
    end

    def exception? : Bool
      QJS.exception?(@raw)
    end

    def object? : Bool
      QJS.object?(@raw)
    end

    def promise? : Bool
      LibQuickJS.JS_IsPromise(@raw)
    end

    def function? : Bool
      LibQuickJS.JS_IsFunction(@ctx, @raw)
    end
  end

  # :nodoc:
  module JSONReader
    # Like `JSON.parse`, but integers outside the Int64 range become Float64
    # instead of raising. `JSON.stringify(1e20)` produces such integers.
    def self.parse(text : String) : JSON::Any
      pull = JSON::PullParser.new(text)
      read(pull)
    end

    private def self.read(pull : JSON::PullParser) : JSON::Any
      case pull.kind
      when .null?
        pull.read_null
        JSON::Any.new(nil)
      when .bool?
        JSON::Any.new(pull.read_bool)
      when .int?
        raw = pull.raw_value
        pull.read_next
        JSON::Any.new(raw.to_i64? || raw.to_f64)
      when .float?
        JSON::Any.new(pull.read_float)
      when .string?
        JSON::Any.new(pull.read_string)
      when .begin_array?
        array = [] of JSON::Any
        pull.read_array { array << read(pull) }
        JSON::Any.new(array)
      when .begin_object?
        hash = {} of String => JSON::Any
        pull.read_object { |key| hash[key] = read(pull) }
        JSON::Any.new(hash)
      else
        raise JSON::ParseException.new("unexpected #{pull.kind}", *pull.location)
      end
    end
  end
end
