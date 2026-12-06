module Radbas::TSJS
  # Ports of the `static inline` helpers and value macros of quickjs.h
  # (64-bit layout without NaN boxing).
  #
  # Keep these 1:1 with the header. After a QuickJS-ng bump, diff quickjs.h and
  # re-check every helper here; spec/abi_spec.cr compares them with values the
  # engine produces.
  lib LibQuickJS
    JS_TAG_FIRST             = -9
    JS_TAG_BIG_INT           = -9
    JS_TAG_SYMBOL            = -8
    JS_TAG_STRING            = -7
    JS_TAG_STRING_ROPE       = -6
    JS_TAG_MODULE            = -3
    JS_TAG_FUNCTION_BYTECODE = -2
    JS_TAG_OBJECT            = -1
    JS_TAG_INT               =  0
    JS_TAG_BOOL              =  1
    JS_TAG_NULL              =  2
    JS_TAG_UNDEFINED         =  3
    JS_TAG_UNINITIALIZED     =  4
    JS_TAG_CATCH_OFFSET      =  5
    JS_TAG_EXCEPTION         =  6
    JS_TAG_SHORT_BIG_INT     =  7
    JS_TAG_FLOAT64           =  8
  end
end

# Lives in Radbas::TSJS::QJS because a `lib` can't hold methods.
module Radbas::TSJS::QJS
  alias JSValue = LibQuickJS::JSValue
  alias JSContext = LibQuickJS::JSContext

  # `JS_MKVAL(tag, int32)`: the payload is zero-extended to the union's 64 bits.
  @[AlwaysInline]
  def self.mkval(tag : Int32, val : Int32) : JSValue
    JSValue.new(u: val.to_u32!.to_u64, tag: tag.to_i64)
  end

  # `JS_MKPTR(tag, ptr)`
  @[AlwaysInline]
  def self.mkptr(tag : Int32, ptr : Void*) : JSValue
    JSValue.new(u: ptr.address.to_u64, tag: tag.to_i64)
  end

  JS_NULL      = mkval(LibQuickJS::JS_TAG_NULL, 0)
  JS_UNDEFINED = mkval(LibQuickJS::JS_TAG_UNDEFINED, 0)
  JS_FALSE     = mkval(LibQuickJS::JS_TAG_BOOL, 0)
  JS_TRUE      = mkval(LibQuickJS::JS_TAG_BOOL, 1)
  JS_EXCEPTION = mkval(LibQuickJS::JS_TAG_EXCEPTION, 0)

  # --- constructors (the ctx argument is unused in C as well) -----------------

  @[AlwaysInline]
  def self.new_bool(val : Bool) : JSValue
    mkval(LibQuickJS::JS_TAG_BOOL, val ? 1 : 0)
  end

  @[AlwaysInline]
  def self.new_int32(val : Int32) : JSValue
    mkval(LibQuickJS::JS_TAG_INT, val)
  end

  # `__JS_NewFloat64`
  @[AlwaysInline]
  def self.new_float64(val : Float64) : JSValue
    JSValue.new(u: val.unsafe_as(UInt64), tag: LibQuickJS::JS_TAG_FLOAT64.to_i64)
  end

  # Int32 range becomes an INT, anything else a FLOAT64, as in C.
  def self.new_int64(val : Int64) : JSValue
    if Int32::MIN <= val <= Int32::MAX
      new_int32(val.to_i32)
    else
      new_float64(val.to_f64)
    end
  end

  # `JS_NewString` → `JS_NewStringLen`
  def self.new_string(ctx : JSContext, str : String) : JSValue
    LibQuickJS.JS_NewStringLen(ctx, str.to_unsafe, str.bytesize)
  end

  # `JS_ToCStringLen` → `JS_ToCStringLen2(cesu8: false)`. Returns NULL on
  # exception; the result must be released with `JS_FreeCString`.
  def self.to_cstring_len(ctx : JSContext, plen : LibC::SizeT*, val : JSValue) : LibC::Char*
    LibQuickJS.JS_ToCStringLen2(ctx, plen, val, false)
  end

  # --- accessors ------------------------------------------------------------------

  # `JS_VALUE_GET_TAG` (the tag is stored as int64 but read as int32)
  @[AlwaysInline]
  def self.value_get_tag(v : JSValue) : Int32
    v.tag.to_i32!
  end

  @[AlwaysInline]
  def self.value_get_int(v : JSValue) : Int32
    v.u.to_u32!.to_i32!
  end

  @[AlwaysInline]
  def self.value_get_bool(v : JSValue) : Bool
    value_get_int(v) != 0
  end

  @[AlwaysInline]
  def self.value_get_float64(v : JSValue) : Float64
    v.u.unsafe_as(Float64)
  end

  @[AlwaysInline]
  def self.value_get_ptr(v : JSValue) : Void*
    Pointer(Void).new(v.u)
  end

  # `JS_VALUE_HAS_REF_COUNT`
  @[AlwaysInline]
  def self.has_ref_count?(v : JSValue) : Bool
    value_get_tag(v).to_u32! >= LibQuickJS::JS_TAG_FIRST.to_u32!
  end

  # --- tag checks -------------------------------------------------------------------

  def self.number?(v : JSValue) : Bool
    tag = value_get_tag(v)
    tag == LibQuickJS::JS_TAG_INT || tag == LibQuickJS::JS_TAG_FLOAT64
  end

  def self.big_int?(v : JSValue) : Bool
    tag = value_get_tag(v)
    tag == LibQuickJS::JS_TAG_BIG_INT || tag == LibQuickJS::JS_TAG_SHORT_BIG_INT
  end

  def self.bool?(v : JSValue) : Bool
    value_get_tag(v) == LibQuickJS::JS_TAG_BOOL
  end

  def self.null?(v : JSValue) : Bool
    value_get_tag(v) == LibQuickJS::JS_TAG_NULL
  end

  def self.undefined?(v : JSValue) : Bool
    value_get_tag(v) == LibQuickJS::JS_TAG_UNDEFINED
  end

  def self.exception?(v : JSValue) : Bool
    value_get_tag(v) == LibQuickJS::JS_TAG_EXCEPTION
  end

  def self.uninitialized?(v : JSValue) : Bool
    value_get_tag(v) == LibQuickJS::JS_TAG_UNINITIALIZED
  end

  def self.string?(v : JSValue) : Bool
    tag = value_get_tag(v)
    tag == LibQuickJS::JS_TAG_STRING || tag == LibQuickJS::JS_TAG_STRING_ROPE
  end

  def self.symbol?(v : JSValue) : Bool
    value_get_tag(v) == LibQuickJS::JS_TAG_SYMBOL
  end

  def self.object?(v : JSValue) : Bool
    value_get_tag(v) == LibQuickJS::JS_TAG_OBJECT
  end

  def self.module?(v : JSValue) : Bool
    value_get_tag(v) == LibQuickJS::JS_TAG_MODULE
  end

  # --- conveniences (not in quickjs.h) ----------------------------------------------

  # `String(value)`; nil if that throws (the exception is cleared).
  def self.to_s?(ctx : JSContext, value : JSValue) : String?
    len = uninitialized LibC::SizeT
    ptr = to_cstring_len(ctx, pointerof(len), value)
    if ptr.null?
      clear_exception(ctx)
      return
    end
    String.new(ptr, len).tap { LibQuickJS.JS_FreeCString(ctx, ptr) }
  end

  # `String(object[name])`; nil if it is undefined or reading it throws.
  def self.string_property?(ctx : JSContext, object : JSValue, name : String) : String?
    value = LibQuickJS.JS_GetPropertyStr(ctx, object, name)
    if exception?(value)
      clear_exception(ctx)
      return
    end
    begin
      undefined?(value) ? nil : to_s?(ctx, value)
    ensure
      LibQuickJS.JS_FreeValue(ctx, value)
    end
  end

  def self.clear_exception(ctx : JSContext) : Nil
    LibQuickJS.JS_FreeValue(ctx, LibQuickJS.JS_GetException(ctx))
  end
end
