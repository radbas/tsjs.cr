require "./spec_helper"

# Checks the JSValue layout and the Crystal ports of quickjs.h's inline
# helpers against the engine, without any of the wrappers.
private alias L = Radbas::TSJS::LibQuickJS
private alias Q = Radbas::TSJS::QJS

private class RawEngine
  getter rt : L::JSRuntime
  getter ctx : L::JSContext

  def initialize
    @rt = L.JS_NewRuntime
    @ctx = L.JS_NewContextRaw(@rt)
    L.JS_AddIntrinsicBaseObjects(@ctx)
    L.JS_AddIntrinsicEval(@ctx)
    L.JS_AddIntrinsicJSON(@ctx)
  end

  def eval(code : String) : L::JSValue
    L.JS_Eval(@ctx, code, code.bytesize, "<abi>", L::JS_EVAL_TYPE_GLOBAL)
  end

  def stringify(v : L::JSValue) : String?
    json = L.JS_JSONStringify(@ctx, v, Q::JS_UNDEFINED, Q::JS_UNDEFINED)
    return if Q.undefined?(json)
    string(json).tap { L.JS_FreeValue(@ctx, json) }
  end

  def string(v : L::JSValue) : String
    len = uninitialized LibC::SizeT
    ptr = Q.to_cstring_len(@ctx, pointerof(len), v)
    raise "not convertible" if ptr.null?
    String.new(ptr, len).tap { L.JS_FreeCString(@ctx, ptr) }
  end

  # Calls `fn(value)` in JS: proves that a Crystal-built value is passed to
  # the engine correctly.
  def js_typeof_and_json(value : L::JSValue) : String
    fn = eval("(v) => typeof v + ':' + JSON.stringify(v)")
    args = [value]
    result = L.JS_Call(@ctx, fn, Q::JS_UNDEFINED, 1, args.to_unsafe)
    L.JS_FreeValue(@ctx, fn)
    string(result).tap { L.JS_FreeValue(@ctx, result) }
  end

  def free(v : L::JSValue)
    L.JS_FreeValue(@ctx, v)
  end

  def close
    L.JS_FreeContext(@ctx)
    L.JS_FreeRuntime(@rt)
  end
end

private def with_engine(&)
  engine = RawEngine.new
  begin
    yield engine
  ensure
    engine.close
  end
end

describe "JSValue ABI" do
  it "is 16 bytes with the tag at offset 8" do
    sizeof(L::JSValue).should eq(16)
    offsetof(L::JSValue, @tag).should eq(8)
  end

  it "round-trips primitive values through JS_Eval and JS_JSONStringify" do
    with_engine do |e|
      {
        "42"            => "42",
        "-7"            => "-7",
        "2.5"           => "2.5",
        "true"          => "true",
        "false"         => "false",
        "null"          => "null",
        "'héllo ✓'"     => %("héllo ✓"),
        "[1, 'a', {}]"  => %([1,"a",{}]),
        "({a: [null]})" => %({"a":[null]}),
      }.each do |code, json|
        v = e.eval(code)
        e.stringify(v).should eq(json)
        e.free(v)
      end
    end
  end

  it "reads tags and payloads the way C does" do
    with_engine do |e|
      v = e.eval("42")
      Q.value_get_tag(v).should eq(L::JS_TAG_INT)
      Q.value_get_int(v).should eq(42)
      Q.number?(v).should be_true

      v = e.eval("1 << 31")
      Q.value_get_tag(v).should eq(L::JS_TAG_INT)
      Q.value_get_int(v).should eq(Int32::MIN)

      v = e.eval("2.5")
      Q.value_get_tag(v).should eq(L::JS_TAG_FLOAT64)
      Q.value_get_float64(v).should eq(2.5)
      Q.number?(v).should be_true

      v = e.eval("true")
      Q.bool?(v).should be_true
      Q.value_get_bool(v).should be_true

      Q.null?(e.eval("null")).should be_true
      Q.undefined?(e.eval("undefined")).should be_true

      v = e.eval("'abc'")
      Q.string?(v).should be_true
      Q.has_ref_count?(v).should be_true
      e.string(v).should eq("abc")
      e.free(v)

      v = e.eval("({})")
      Q.object?(v).should be_true
      Q.has_ref_count?(v).should be_true
      Q.value_get_ptr(v).null?.should be_false
      e.free(v)

      v = e.eval("Symbol('s')")
      Q.symbol?(v).should be_true
      e.free(v)

      v = e.eval("10n")
      Q.big_int?(v).should be_true
      e.free(v)

      v = e.eval("2n ** 100n")
      Q.big_int?(v).should be_true
      e.free(v)
    end
  end

  it "reads NaN and ±Infinity" do
    with_engine do |e|
      Q.value_get_float64(e.eval("NaN")).nan?.should be_true
      Q.value_get_float64(e.eval("Infinity")).should eq(Float64::INFINITY)
      Q.value_get_float64(e.eval("-Infinity")).should eq(-Float64::INFINITY)
      Q.value_get_float64(e.eval("-0")).sign_bit.should eq(-1)
      e.stringify(e.eval("NaN")).should eq("null")
    end
  end

  it "returns JS_EXCEPTION for a throw" do
    with_engine do |e|
      v = e.eval("throw new TypeError('bad')")
      Q.exception?(v).should be_true
      L.JS_HasException(e.ctx).should be_true
      exc = L.JS_GetException(e.ctx)
      L.JS_IsError(exc).should be_true
      e.string(exc).should eq("TypeError: bad")
      e.free(exc)
    end
  end

  it "passes values built in Crystal to the engine" do
    with_engine do |e|
      e.js_typeof_and_json(Q.new_int32(-5)).should eq("number:-5")
      e.js_typeof_and_json(Q.new_float64(0.25)).should eq("number:0.25")
      e.js_typeof_and_json(Q.new_float64(Float64::NAN)).should eq("number:null")
      e.js_typeof_and_json(Q.new_bool(true)).should eq("boolean:true")
      e.js_typeof_and_json(Q::JS_NULL).should eq("object:null")
      e.js_typeof_and_json(Q::JS_UNDEFINED).should eq("undefined:undefined")
      e.js_typeof_and_json(Q.new_int64(1_i64 << 40)).should eq("number:1099511627776")
      e.js_typeof_and_json(Q.new_int64(-3)).should eq("number:-3")

      s = Q.new_string(e.ctx, "ü\u0000x")
      e.js_typeof_and_json(s).should eq(%(string:"ü\\u0000x"))
      e.free(s)
    end
  end

  it "builds INT for the int32 range and FLOAT64 outside it, like JS_NewInt64" do
    Q.value_get_tag(Q.new_int64(Int32::MAX.to_i64)).should eq(L::JS_TAG_INT)
    Q.value_get_tag(Q.new_int64(Int32::MIN.to_i64)).should eq(L::JS_TAG_INT)
    Q.value_get_tag(Q.new_int64(Int32::MAX.to_i64 + 1)).should eq(L::JS_TAG_FLOAT64)
    Q.value_get_tag(Q.new_int64(Int32::MIN.to_i64 - 1)).should eq(L::JS_TAG_FLOAT64)
  end

  it "matches the constants" do
    Q.value_get_tag(Q::JS_UNDEFINED).should eq(L::JS_TAG_UNDEFINED)
    Q.value_get_tag(Q::JS_NULL).should eq(L::JS_TAG_NULL)
    Q.value_get_tag(Q::JS_EXCEPTION).should eq(L::JS_TAG_EXCEPTION)
    Q.value_get_bool(Q::JS_TRUE).should be_true
    Q.value_get_bool(Q::JS_FALSE).should be_false
    Q.has_ref_count?(Q::JS_NULL).should be_false
  end
end
