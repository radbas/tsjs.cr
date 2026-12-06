require "./spec_helper"

describe Radbas::TSJS::Context do
  describe "#eval" do
    it "returns the completion value as JSON" do
      with_context do |ctx|
        ctx.eval("1 + 1").should eq(2)
        ctx.eval("2.5").should eq(2.5)
        ctx.eval("'héllo'").should eq("héllo")
        ctx.eval("true").should be_true
        ctx.eval("null").raw.should be_nil
        ctx.eval("undefined").raw.should be_nil
        ctx.eval("({a: [1, 'b', null], c: {d: false}})").should eq(
          JSON.parse(%({"a": [1, "b", null], "c": {"d": false}})))
      end
    end

    it "follows JSON.stringify inside objects" do
      with_context do |ctx|
        ctx.eval("({f() {}, n: NaN, i: -Infinity, u: undefined, d: new Date(0)})").should eq(
          JSON.parse(%({"n": null, "i": null, "d": "1970-01-01T00:00:00.000Z"})))
        ctx.eval("NaN").raw.should be_nil
      end
    end

    it "keeps integers beyond Int64 as floats" do
      with_context do |ctx|
        ctx.eval("1e20").should eq(1e20)
        ctx.eval("2 ** 53").should eq(9007199254740992_i64)
      end
    end

    it "raises ConversionError for values JSON can't represent" do
      with_context do |ctx|
        expect_raises(Radbas::TSJS::ConversionError, /function/) { ctx.eval("(() => 1)") }
        expect_raises(Radbas::TSJS::ConversionError, /symbol/) { ctx.eval("Symbol('s')") }
        expect_raises(Radbas::TSJS::ConversionError, /BigInt/) { ctx.eval("10n") }
        expect_raises(Radbas::TSJS::ConversionError, /circular/) { ctx.eval("const o = {}; o.self = o; o") }
        expect_raises(Radbas::TSJS::ConversionError, /BigInt/) { ctx.eval("({n: 1n})") }
      end
    end

    it "keeps state within one context" do
      with_context do |ctx|
        ctx.eval("globalThis.answer = 40 + 2")
        ctx.eval("answer").should eq(42)
        ctx.eval("var counter = 1; counter += 1")
        ctx.eval("counter").should eq(2)
      end
    end

    it "raises ScriptError for an uncaught exception" do
      with_context do |ctx|
        error = expect_raises(Radbas::TSJS::ScriptError) do
          ctx.eval("function inner() { throw new TypeError('x') }\ninner()", "bad.js")
        end
        error.name.should eq("TypeError")
        error.js_message.should eq("x")
        error.message.should eq("TypeError: x")
        error.stack.not_nil!.should contain("at inner (bad.js:1:")
      end
    end

    it "raises ScriptError with the message of a custom error" do
      with_context do |ctx|
        error = expect_raises(Radbas::TSJS::ScriptError) do
          ctx.eval("class MyError extends Error { name = 'MyError' }; throw new MyError('boom')")
        end
        error.name.should eq("MyError")
        error.js_message.should eq("boom")
      end
    end

    it "raises ScriptError for thrown non-error values" do
      with_context do |ctx|
        error = expect_raises(Radbas::TSJS::ScriptError) { ctx.eval("throw 'text'") }
        error.name.should eq("")
        error.message.should eq("text")
        expect_raises(Radbas::TSJS::ScriptError, "[object Object]") { ctx.eval("throw {a: 1}") }
      end
    end

    it "survives an error whose properties throw" do
      with_context do |ctx|
        error = expect_raises(Radbas::TSJS::ScriptError) do
          ctx.eval("const e = new Error('m'); Object.defineProperty(e, 'name', {get() { throw 1 }}); throw e")
        end
        error.name.should eq("Error")
        error.js_message.should eq("m")
      end
    end

    it "raises SyntaxError with the location" do
      with_context do |ctx|
        error = expect_raises(Radbas::TSJS::SyntaxError) { ctx.eval("let a = 1;\nlet b = ;\n", "dir/file.js") }
        error.filename.should eq("dir/file.js")
        error.line.should eq(2)
        error.column.should_not be_nil
        error.message.not_nil!.should start_with("dir/file.js:2:")
      end
    end

    it "keeps a runtime SyntaxError a ScriptError" do
      with_context do |ctx|
        error = expect_raises(Radbas::TSJS::ScriptError) { ctx.eval("JSON.parse('{')") }
        error.name.should eq("SyntaxError")
      end
    end

    it "only provides the selected intrinsics" do
      with_context do |ctx|
        ctx.eval("[typeof Map, typeof Proxy, typeof Promise, typeof BigInt, typeof Date, typeof Uint8Array]")
          .should eq(JSON.parse(%(["function","function","function","function","function","function"])))
        ctx.eval("/a+/.test('caa')").should be_true
        ctx.eval("[typeof WeakRef, typeof FinalizationRegistry, typeof performance, typeof atob]")
          .should eq(JSON.parse(%(["undefined","undefined","undefined","undefined"])))
      end
    end

    it "reports the memory usage of its own heap" do
      with_context(memory_limit: 32 * 1024 * 1024) do |ctx|
        usage = ctx.memory_usage
        usage.malloc_limit.should eq(32 * 1024 * 1024)
        usage.malloc_size.should be > 0
      end
    end

    it "offers no host APIs" do
      with_context do |ctx|
        ctx.eval("[typeof require, typeof process, typeof setTimeout, typeof fetch, typeof std, typeof os]")
          .as_a.uniq.should eq(["undefined"])
      end
    end
  end
end
