require "./spec_helper"

describe "modules" do
  it "imports a module and calls its exports with JSON arguments" do
    with_context do |ctx|
      serve(ctx, {
        "flows/notify.js" => <<-JS,
          import { greet } from "./lib/greet.js";
          export default async (event, config) => ({ text: greet(event.name), level: config.level });
          export function add(a, b) { return a + b; }
          JS
        "flows/lib/greet.js" => %(export const greet = (name) => `hello ${name}`;),
      })
      mod = ctx.import("flows/notify.js")
      mod.name.should eq("flows/notify.js")
      ctx.call(mod, "default", [JSON.parse(%({"name": "ada"})), {"level" => 3}])
        .should eq(JSON.parse(%({"text": "hello ada", "level": 3})))
      ctx.call(mod, "add", [1, 2]).should eq(3)
    end
  end

  it "picks a source kind from the extension with Source.for" do
    {"a.ts" => :typescript, "a.mts" => :typescript, "a.js" => :javascript, "a.mjs" => :javascript, "a.json" => :json}.each do |name, kind|
      Radbas::TSJS::Source.for(name, "").kind.should eq(Radbas::TSJS::Source::Kind.parse(kind.to_s))
    end
    %w[radbas a.tsx a.jsx a.cts a.cjs a.txt].each do |name|
      expect_raises(ArgumentError, /can't tell the source kind of "#{name}"/) { Radbas::TSJS::Source.for(name, "") }
    end
  end

  it "uses specifiers as written, without adding extensions" do
    with_context do |ctx|
      asked = [] of String
      files = {
        "main.js"  => %(import a from "./a.mjs"; import b from "./b"; export default () => [a, b];),
        "a.mjs"    => %(export default "mjs";),
        "b"        => %(export default "b";),
        "util.ts"  => %(export default 1;),
        "other.js" => %(import u from "./util"; export default u;),
      }
      ctx.module_loader = ->(name : String) {
        asked << name
        files[name]?.try { |code| Radbas::TSJS::Source.new(code, :javascript) }
      }
      ctx.call(ctx.import("main.js"), "default").should eq(JSON.parse(%(["mjs", "b"])))
      asked.should eq(["main.js", "a.mjs", "b"])
      message = "module not found: ./util (relative specifiers need the file extension, e.g. ./util.ts)"
      error = expect_raises(Radbas::TSJS::ModuleNotFoundError, message) do
        ctx.import("other.js")
      end
      error.specifier.should eq("./util")
    end
  end

  it "resolves ./ and ../ against the importing module" do
    with_context do |ctx|
      serve(ctx, {
        "a/b/c.js" => %(export { v } from "../../x/y.js";),
        "x/y.js"   => %(export { v } from "./../x/./z.js";),
        "x/z.js"   => %(export const v = 42;),
      })
      ctx.eval(%(import { v } from "./a/b/c.js"; globalThis.v = v;), "main.js", module: true)
      ctx.eval("v").should eq(42)
    end
  end

  it "imports JSON with and without attributes, as separate module instances" do
    with_context do |ctx|
      main = <<-JS
        import a from "./config.json";
        import b from "./config.json" with { type: "json" };
        import c from "./config.json";
        export default () => [a === b, a === c, a.bonus, b.bonus];
        JS
      serve(ctx, {
        "main.js"     => main,
        "config.json" => %({ "bonus": 1, "__proto__": { "own": true } }),
      })
      mod = ctx.import("main.js")
      ctx.call(mod, "default").should eq([false, true, 1, 1])
      ctx.eval(%(import c from "./config.json"; globalThis.own = Object.hasOwn(c, "__proto__");), "m.js", module: true)
      ctx.eval("own").should be_true
    end
  end

  it "rejects other import attributes" do
    with_context do |ctx|
      serve(ctx, {"a.js" => "export default 1;", "a.css" => ""})
      expect_raises(Radbas::TSJS::ScriptError, /unsupported import attributes/) do
        ctx.eval(%(import a from "./a.css" with { type: "css" };), "m.js", module: true)
      end
      expect_raises(Radbas::TSJS::ScriptError, /isn't a JSON module/) do
        ctx.eval(%(import a from "./a.js" with { type: "json" };), "n.js", module: true)
      end
    end
  end

  it "reports invalid JSON with its location" do
    with_context do |ctx|
      serve(ctx, {"bad.json" => %({\n  "a": }\n)})
      error = expect_raises(Radbas::TSJS::SyntaxError) { ctx.import("bad.json") }
      error.filename.should eq("bad.json")
      error.line.should eq(2)
    end
  end

  it "reports a syntax error in an imported module with its location" do
    with_context do |ctx|
      serve(ctx, {"main.js" => %(import "./lib/broken.js";), "lib/broken.js" => "export const a = 1;\nexport const = 2;\n"})
      error = expect_raises(Radbas::TSJS::SyntaxError) { ctx.import("main.js") }
      error.filename.should eq("lib/broken.js")
      error.line.should eq(2)
    end
  end

  it "evaluates a module once per context and afresh in the next" do
    with_runtime do |runtime|
      files = {
        "count.js" => %(globalThis.count = (globalThis.count ?? 0) + 1; const c = globalThis.count; export default () => c;),
        "a.js"     => %(import c from "./count.js"; export default c;),
      }
      runtime.with_context do |ctx|
        serve(ctx, files)
        ctx.call(ctx.import("a.js"), "default").should eq(1)
        ctx.call(ctx.import("count.js"), "default").should eq(1)
        ctx.eval("count").should eq(1)
      end
      files["count.js"] = %(export default () => "changed";)
      runtime.with_context do |ctx|
        serve(ctx, files)
        ctx.call(ctx.import("a.js"), "default").should eq("changed")
      end
    end
  end

  it "supports top-level await" do
    with_context do |ctx|
      serve(ctx, {"tla.js" => %(const v = await Promise.resolve(41); export const answer = v + 1;)})
      ctx.eval(%(import { answer } from "./tla.js"; globalThis.answer = answer;), "m.js", module: true)
      ctx.eval("answer").should eq(42)
    end
  end

  it "supports dynamic import" do
    with_context do |ctx|
      serve(ctx, {"lib.js" => "export const x = 5;"})
      ctx.eval(%(import("./lib.js").then((m) => m.x * 2))).should eq(10)
    end
  end

  describe "specifier rules" do
    it "rejects .. above the root" do
      with_context do |ctx|
        serve(ctx, {"a.js" => %(import "../outside/leak.js";), "outside/leak.js" => ""})
        error = expect_raises(Radbas::TSJS::ModuleNotFoundError, /escapes the module root/) { ctx.import("a.js") }
        error.specifier.should eq("../outside/leak.js")
        expect_raises(Radbas::TSJS::ModuleNotFoundError, /escapes/) { ctx.import("../outside/leak.js") }
      end
    end

    it "rejects qjs:std, node: and URLs" do
      with_context do |ctx|
        serve(ctx, {"std" => ""})
        ["qjs:std", "qjs:os", "node:fs", "https://example.com/x.js", "file:///etc/passwd"].each do |spec|
          expect_raises(Radbas::TSJS::ModuleNotFoundError, /scheme/) do
            ctx.eval(%(import x from #{spec.to_json};), "m.js", module: true)
          end
        end
      end
    end

    it "rejects absolute paths" do
      with_context do |ctx|
        serve(ctx, {"etc/passwd" => ""})
        expect_raises(Radbas::TSJS::ModuleNotFoundError, /absolute/) { ctx.eval(%(import "/etc/passwd";), "m.js", module: true) }
      end
    end

    it "rejects bare specifiers unless allowed" do
      with_context do |ctx|
        ctx.module_loader { |name| Radbas::TSJS::Source.new(%(export const name = "radbas";), :javascript) if name == "radbas" }
        expect_raises(Radbas::TSJS::ModuleNotFoundError, /bare specifier/) do
          ctx.eval(%(import "lodash";), "m.js", module: true)
        end
        ctx.allow_module("radbas")
        ctx.eval(%(import { name } from "radbas"; globalThis.n = name;), "n.js", module: true)
        ctx.eval("n").should eq("radbas")
      end
    end

    it "raises ModuleNotFoundError for a missing module" do
      with_context do |ctx|
        serve(ctx, {"main.js" => %(import "./missing.js";)})
        error = expect_raises(Radbas::TSJS::ModuleNotFoundError) { ctx.import("main.js") }
        error.specifier.should eq("./missing.js")
      end
    end

    it "raises ModuleNotFoundError without a module loader" do
      with_context do |ctx|
        expect_raises(Radbas::TSJS::ModuleNotFoundError, /no module loader/) { ctx.import("a.js") }
      end
    end

    it "lets JavaScript catch a failed dynamic import" do
      with_context do |ctx|
        serve(ctx, {} of String => String)
        ctx.eval(%(import("./missing.js").then(() => "loaded", (e) => e.name + ": " + e.message)))
          .should eq("ModuleNotFoundError: module not found: ./missing.js")
      end
    end

    it "turns a raising resolver into a HostError" do
      with_context do |ctx|
        ctx.module_loader { |_name| raise "store offline" }
        error = expect_raises(Radbas::TSJS::HostError, "HostError: internal error") { ctx.import("a.js") }
        error.cause.not_nil!.message.should eq("store offline")
        ctx.module_loader { |_name| raise Radbas::TSJS::HostError.new("store offline") }
        ctx.eval(%(import("./a.js").catch((e) => e.message))).should eq("store offline")
      end
    end

    it "rejects a filename that leaves the root" do
      with_context do |ctx|
        serve(ctx, {"y.js" => "export default 1;"})
        expect_raises(Radbas::TSJS::ModuleNotFoundError, /escapes/) { ctx.eval(%(import "./y.js";), "../x.js", module: true) }
      end
    end

    it "rejects TypeScript modules in a runtime without a transform" do
      with_runtime(transform: nil) do |runtime|
        runtime.with_context do |ctx|
          serve(ctx, {"a.ts" => "export default 1;", "b.js" => "export default () => 2;"})
          expect_raises(Radbas::TSJS::UsageError, /no transform/) { ctx.import("a.ts") }
          ctx.call(ctx.import("b.js"), "default").should eq(2)
        end
      end
    end
  end

  describe "#call" do
    it "calls global functions" do
      with_context do |ctx|
        ctx.eval("function twice(x) { return x * 2 }")
        ctx.call("twice", [21]).should eq(42)
        ctx.call("twice", [JSON::Any.new(1.5)]).should eq(3.0)
      end
    end

    it "raises for something that isn't a function" do
      with_context do |ctx|
        serve(ctx, {"m.js" => "export const x = 1;"})
        mod = ctx.import("m.js")
        expect_raises(Radbas::TSJS::ScriptError, /export 'x' of m.js is not a function/) { ctx.call(mod, "x") }
        expect_raises(Radbas::TSJS::ScriptError, /is not a function/) { ctx.call(mod, "nope") }
        expect_raises(Radbas::TSJS::ScriptError, /nothing is not a function/) { ctx.call("nothing") }
      end
    end

    it "rejects a module of another context" do
      with_runtime do |runtime|
        files = {"m.js" => "export default () => 1;"}
        mod = runtime.with_context do |ctx|
          serve(ctx, files)
          ctx.import("m.js")
        end
        runtime.with_context do |ctx|
          expect_raises(ArgumentError, /another context/) { ctx.call(mod, "default") }
        end
      end
    end
  end
end

describe "await" do
  it "awaits promise chains" do
    with_context do |ctx|
      ctx.eval("Promise.resolve(1).then((x) => x + 1).then(async (x) => { await null; return x * 10 })").should eq(20)
      ctx.eval("async function f(n) { return n === 0 ? 0 : 1 + await f(n - 1) }")
      ctx.call("f", [100]).should eq(100)
    end
  end

  it "raises ScriptError for a rejection" do
    with_context do |ctx|
      error = expect_raises(Radbas::TSJS::ScriptError) { ctx.eval("Promise.reject(new RangeError('nope'))") }
      error.name.should eq("RangeError")
      ctx.eval("async function fail() { await null; throw new Error('later') }")
      expect_raises(Radbas::TSJS::ScriptError, "Error: later") { ctx.call("fail") }
    end
  end

  it "raises UnsettledPromiseError for a promise that never settles" do
    with_context do |ctx|
      expect_raises(Radbas::TSJS::UnsettledPromiseError) { ctx.eval("new Promise(() => {})") }
      expect_raises(Radbas::TSJS::UnsettledPromiseError) { ctx.eval("await new Promise(() => {});", "m.js", module: true) }
      ctx.eval("async function hang() { await new Promise(() => {}) }")
      expect_raises(Radbas::TSJS::UnsettledPromiseError) { ctx.call("hang") }
    end
  end

  it "times out an endless async loop" do
    with_context(timeout: 50.milliseconds) do |ctx|
      expect_raises(Radbas::TSJS::TimeoutError) { ctx.eval("(async () => { for (;;) await null })()") }
    end
  end

  it "runs jobs only while awaiting" do
    with_context do |ctx|
      ctx.eval("globalThis.log = []; Promise.resolve().then(() => log.push('job')); log.push('sync'); log.length").should eq(1)
      ctx.eval("Promise.resolve().then(() => log)").should eq(["sync", "job"])
    end
  end

  it "drops the jobs a run leaves behind" do
    with_runtime do |runtime|
      runtime.with_context(timeout: 20.milliseconds) do |ctx|
        expect_raises(Radbas::TSJS::TimeoutError) { ctx.eval("(async () => { for (;;) await null })()") }
      end
      runtime.with_context do |ctx|
        # Every job queues two more: a queue that can't be drained.
        ctx.eval("function f() { Promise.resolve().then(f); Promise.resolve().then(f) } f(); 1").should eq(1)
      end
      # Each run has its own job queue: nothing above runs here.
      runtime.with_context(timeout: 1.second) do |ctx|
        ctx.eval("(async () => { await null; return 42 })()").should eq(42)
        expect_raises(Radbas::TSJS::UnsettledPromiseError) { ctx.eval("new Promise(() => {})") }
      end
    end
  end

  it "runs no script code after the block, even for a hostile rejection" do
    with_runtime(timeout: 60.seconds) do |runtime|
      reported = [] of Radbas::TSJS::Error
      runtime.on_unhandled_rejection { |error| reported << error }
      within(5.seconds) do
        runtime.with_context do |ctx|
          ctx.eval(%q(Promise.reject(Object.defineProperty(new Error("x"), "name", { get() { for (;;) {} } })); 1))
        end
      end
      reported.size.should eq(1)
      reported[0].as(Radbas::TSJS::ScriptError).js_message.should eq("x")
    end
  end

  it "reports unhandled rejections without failing the run" do
    with_runtime do |runtime|
      reported = [] of Radbas::TSJS::Error
      runtime.on_unhandled_rejection { |error| reported << error }
      runtime.with_context do |ctx|
        ctx.eval("Promise.reject(new Error('lost')); const p = Promise.reject(new Error('caught')); p.catch(() => {}); 1")
          .should eq(1)
        ctx.eval("(async () => { await null; throw new TypeError('async lost') })(); await null; await null;", "m.js", module: true)
        ctx.eval("Promise.resolve(3)").should eq(3)
      end
      reported.map(&.message.to_s).sort!.should eq(["Error: lost", "TypeError: async lost"])
    end
  end

  it "doesn't report a rejection that it raised" do
    with_runtime do |runtime|
      reported = [] of Radbas::TSJS::Error
      runtime.on_unhandled_rejection { |error| reported << error }
      runtime.with_context do |ctx|
        expect_raises(Radbas::TSJS::ScriptError) { ctx.eval("Promise.reject(new Error('raised'))") }
      end
      reported.should be_empty
    end
  end
end
