require "./spec_helper"

private def run_ts(code : String, filename = "inline.ts")
  with_context { |ctx| ctx.eval(Radbas::TSJS.transform(code, filename), filename) }
end

describe "Radbas::TSJS.transform" do
  it "removes types" do
    Radbas::TSJS.transform("const x: number = 1;\nexport default x as number;\n", "a.ts")
      .should eq("const x = 1;\nexport default x ;\n")
  end

  describe "supported syntax" do
    it "supports type-only and ambient namespaces" do
      run_ts(<<-TS).should eq(3)
        namespace Shapes { export type Size = number; export interface Box { size: Size } }
        declare namespace Env { export const debug: boolean; namespace Inner { export const x: number } }
        declare module "virtual" { export const y: number }
        const box: Shapes.Box = { size: 3 };
        box.size;
        TS
    end

    it "allows ambient declarations" do
      Radbas::TSJS.transform(<<-TS, "ambient.ts").strip.should eq("export const x = 1;")
        declare enum Color { Red }
        declare const enum Flag { A = 1 }
        declare namespace Env { const debug: boolean; enum E { A } }
        declare module "virtual" { const y: number; export = y }
        declare global { var g: number }
        export const x = 1;
        TS
    end

    it "supports modern type syntax" do
      run_ts(<<-TS).should eq(JSON.parse(%(["a", 2, true])))
        function first<const T extends readonly unknown[]>(xs: T): T[0] { return xs[0]; }
        function pick<T>(a: T, b: NoInfer<T>): T { return b ?? a; }
        interface Box<in out T> { value: T }
        type Head<T> = T extends [infer H extends string, ...unknown[]] ? H : never;
        const box: Box<number> = { value: 2 };
        const MapOfNumbers = Map<string, number>;
        let disposed = false;
        {
          using r = { [Symbol.dispose]() { disposed = true; } };
        }
        const h: Head<["a"]> = first(["a", 1] as const);
        [h, pick(1, box.value), disposed && new MapOfNumbers() instanceof Map];
        TS
    end

    it "supports satisfies, as, non-null and generics" do
      run_ts(<<-TS).should eq(JSON.parse(%({"a": 1, "b": [2]})))
        type Shape = { a: number; b: number[] };
        function id<T extends object>(v: T): T { return v; }
        const s = { a: 1, b: [2] } satisfies Shape;
        const t = id<Shape>(s as Shape)!;
        t;
        TS
    end

    it "supports interfaces, declare, abstract classes and overloads" do
      run_ts(<<-TS).should eq("circle:3")
        interface Named { name: string }
        declare const ambient: number;
        abstract class Base implements Named { abstract name: string; describe(): string { return this.name } }
        function area(r: number): number;
        function area(r: string): number;
        function area(r: any): number { return Number(r) }
        class Circle extends Base { name = "circle"; }
        `${new Circle().describe()}:${area("3")}`;
        TS
    end

    it "supports class fields, private names and accessors without lowering" do
      run_ts("class C { #secret = 41; static count = 0; get v(): number { return this.#secret + 1 } }\nnew C().v;").should eq(42)
    end

    it "supports type-only imports and exports" do
      with_context do |ctx|
        main = <<-TS
          import type { Value } from "./types.ts";
          import { type Other, real } from "./types.ts";
          export type { Value };
          const v: Value = real;
          export default (): Other => v;
          TS
        serve(ctx, {
          "main.ts"  => main,
          "types.ts" => %(export type Value = number;\nexport type Other = Value;\nexport const real = 7;),
        })
        ctx.call(ctx.import("main.ts"), "default").should eq(7)
      end
    end
  end

  # tsjs accepts erasable TypeScript only (erasableSyntaxOnly): Sucrase would
  # generate code for these, or remove a namespace with values.
  describe "non-erasable syntax" do
    it "rejects enums" do
      error = expect_raises(Radbas::TSJS::SyntaxError, /enums aren't erasable TypeScript and aren't supported/) do
        Radbas::TSJS.transform("const a = 1;\nexport enum Color { Red }\n", "enum.ts")
      end
      error.line.should eq(2)
      error.column.should eq(8)
      expect_raises(Radbas::TSJS::SyntaxError, /enums aren't erasable/) do
        Radbas::TSJS.transform("const enum Flag { A = 1 }", "const_enum.ts")
      end
    end

    it "rejects parameter properties" do
      error = expect_raises(Radbas::TSJS::SyntaxError, /parameter properties aren't erasable/) do
        Radbas::TSJS.transform("class P {\n  constructor(readonly x: number, private y = 2) {}\n}\n", "props.ts")
      end
      error.line.should eq(2)
      error.column.should eq(15)
      expect_raises(Radbas::TSJS::SyntaxError, /parameter properties/) do
        Radbas::TSJS.transform("class Q extends P { constructor(override y = 1) { super() } }", "o.ts")
      end
    end

    it "allows modifiers outside parameter properties" do
      run_ts(<<-TS).should eq(3)
        class P {
          private readonly x: number;
          constructor(y: { readonly v: number }, readonly_: number) { this.x = 1 + y.v + readonly_; }
          get value() { return this.x }
        }
        const o = { constructor(readonly: number) { return readonly } };
        new P({ v: 1 }, o.constructor(1)).value;
        TS
    end

    it "rejects namespaces with runtime code" do
      error = expect_raises(Radbas::TSJS::SyntaxError, /namespaces with runtime code aren't erasable/) do
        Radbas::TSJS.transform("const a = 1;\nexport namespace Geo { export const pi = 3 }\n", "geo.ts")
      end
      error.line.should eq(2)
      error.column.should eq(8)
      expect_raises(Radbas::TSJS::SyntaxError, /namespaces with runtime code/) do
        Radbas::TSJS.transform("namespace N { const hidden = 1 }", "unexported.ts")
      end
      expect_raises(Radbas::TSJS::SyntaxError, /namespaces with runtime code/) do
        Radbas::TSJS.transform("namespace A { export namespace B { export function f() {} } }", "nested.ts")
      end
      expect_raises(Radbas::TSJS::SyntaxError, /enums aren't erasable/) do
        Radbas::TSJS.transform("module M { export enum E { A } }", "module.ts")
      end
    end

    it "rejects import aliases and export assignments" do
      {
        "import fs = require(\"fs\");" => /`import x = …` aliases aren't erasable/,
        "import A = N.B;"              => /`import x = …` aliases/,
        "export import A = N.B;"       => /`import x = …` aliases/,
        "const x = 1;\nexport = x;"    => /`export =` assignments aren't erasable/,
      }.each do |source, message|
        expect_raises(Radbas::TSJS::SyntaxError, message) { Radbas::TSJS.transform(source, "alias.ts") }
      end
      Radbas::TSJS.transform(%(import type X = require("x");\nexport const y = 1;), "type_alias.ts").should contain("export const y = 1;")
    end
  end

  describe "imports" do
    it "keeps imports that aren't marked type, even unused" do
      with_context do |ctx|
        main = <<-TS
          import "./side.ts";
          import unused from "./value.ts";
          import { type T } from "./types.ts";
          export default (): number => globalThis.__loaded;
          TS
        serve(ctx, {
          "main.ts"  => main,
          "side.ts"  => "globalThis.__loaded = (globalThis.__loaded ?? 0) + 1;",
          "value.ts" => "globalThis.__loaded = (globalThis.__loaded ?? 0) + 10;\nexport default 1;",
          "types.ts" => "globalThis.__loaded = (globalThis.__loaded ?? 0) + 100;\nexport type T = number;",
        })
        ctx.call(ctx.import("main.ts"), "default").should eq(111)
      end
    end

    it "fails to link a type imported without type" do
      with_context do |ctx|
        serve(ctx, {
          "main.ts"  => %(import { T } from "./types.ts";\nconst x: T = 1;\nexport default x;),
          "types.ts" => "export type T = number;",
        })
        expect_raises(Radbas::TSJS::ScriptError, /Could not find export 'T' in module 'types.ts'/) { ctx.import("main.ts") }
      end
    end
  end

  it "raises SyntaxError with line and column" do
    error = expect_raises(Radbas::TSJS::SyntaxError) { Radbas::TSJS.transform("const a = 1;\nconst value: = 1;\n", "parse.ts") }
    error.filename.should eq("parse.ts")
    error.line.should eq(2)
    error.column.should eq(14)
    error.js_message.should eq("Unexpected token")
    error.message.should eq("parse.ts:2:14: Unexpected token")
  end

  # Sucrase parses `(...)` again as an expression when an arrow fails, which
  # failed at the `=>`; tools/sucrase patches it to keep the arrow's error.
  it "locates syntax errors inside arrow functions" do
    {
      "export default (x: number) => {\n  let = ;\n};\n"                 => {2, 7},
      "const f = () => {\n  let = ;\n};\n"                               => {2, 7},
      "const f = (x: number): number => {\n  let = ;\n};\n"              => {2, 7},
      "const f = () => {\n  const h = (y) => {\n    let = ;\n  };\n};\n" => {3, 9},
      "const f = (x) => x +* 1;\n"                                       => {1, 21},
    }.each do |source, (line, column)|
      {false, true}.each do |check|
        error = expect_raises(Radbas::TSJS::SyntaxError) do
          check ? Radbas::TSJS.check(source, "arrow.ts") : Radbas::TSJS.transform(source, "arrow.ts")
        end
        {error.line, error.column}.should eq({line, column})
        error.js_message.should eq("Unexpected token")
      end
    end
  end

  it "still parses parentheses before an arrow as an expression where needed" do
    Radbas::TSJS.transform("const r = a ? (b) : (c) => d;").should eq("const r = a ? (b) : (c) => d;")
    Radbas::TSJS.transform("const r = a ? (b): string => b : c;").should eq("const r = a ? (b) => b : c;")
  end

  it "uses the filename only to name the source in errors" do
    Radbas::TSJS.transform("const x: number = 1;", "a.tsx").should eq("const x = 1;")
    expect_raises(Radbas::TSJS::SyntaxError, "a.tsx:1:22: Unexpected token, expected \">\"") do
      Radbas::TSJS.transform("const element = <div />;", "a.tsx")
    end
  end

  it "keeps line numbers, so stack traces point at the TypeScript line" do
    with_context do |ctx|
      serve(ctx, {"flows/fail.ts" => <<-TS})
        interface Event {
          name: string;
        }
        type Config = {
          level: number;
        };
        export default async (event: Event, config: Config): Promise<void> => {
          const message: string = `${event.name}/${config.level}`;
          throw new Error(message);
        };
        TS
      mod = ctx.import("flows/fail.ts")
      error = expect_raises(Radbas::TSJS::ScriptError, "Error: x/1") { ctx.call(mod, "default", [{"name" => "x"}, {"level" => 1}]) }
      error.stack.not_nil!.should contain("flows/fail.ts:9:")
    end
  end

  it "is reentrant from a user script's module loader" do
    with_context do |ctx|
      serve(ctx, {
        "a.ts" => %(import b from "./b.ts"; export default (): number => b + 1;),
        "b.ts" => "const b: number = 41; export default b;",
      })
      ctx.call(ctx.import("a.ts"), "default").should eq(42)
    end
  end

  it "caches transforms of module sources" do
    source = "export default (): string => 'cached #{Random.new.hex(8)}';"
    before = Radbas::TSJS.transform_cache.size
    with_runtime do |runtime|
      2.times do
        runtime.with_context do |ctx|
          serve(ctx, {"m.ts" => source})
          ctx.call(ctx.import("m.ts"), "default").as_s.should start_with("cached")
        end
      end
    end
    Radbas::TSJS.transform_cache.size.should eq(before + 1)
  end

  it "reports a TypeScript syntax error in an imported module" do
    with_context do |ctx|
      serve(ctx, {"main.ts" => %(import "./bad.ts";), "bad.ts" => "const a = 1;\nconst value: = 1;\n"})
      error = expect_raises(Radbas::TSJS::SyntaxError) { ctx.import("main.ts") }
      error.filename.should eq("bad.ts")
      error.line.should eq(2)
      error.column.should eq(14)
    end
  end

  it "runs transforms from many fibers" do
    done = Channel(String).new
    8.times do |i|
      spawn { done.send(Radbas::TSJS.transform("const v#{i}: number = #{i};", "f#{i}.ts")) }
    end
    results = Array.new(8) { done.receive }
    results.sort.should eq((0...8).map { |i| "const v#{i} = #{i};" }.sort!)
  end
end

describe "Radbas::TSJS.check" do
  it "returns the JavaScript" do
    Radbas::TSJS.check("export const x: number = 1;", "ok.ts").should eq("export const x = 1;")
  end

  it "doesn't resolve imports" do
    Radbas::TSJS.check(%(import { x } from "radbas";\nimport y from "/abs.json" with { type: "json" };\nexport const z = x + y;), "ok.ts")
      .should contain(%(from "radbas"))
  end

  it "reports syntax errors that Sucrase lets through" do
    error = expect_raises(Radbas::TSJS::SyntaxError) { Radbas::TSJS.check("let a = 1;\nlet a = 2;\n", "dup.ts") }
    error.filename.should eq("dup.ts")
    error.line.should eq(2)
  end

  it "reports Sucrase's syntax errors" do
    expect_raises(Radbas::TSJS::SyntaxError, "parse.ts:1:14") { Radbas::TSJS.check("const value: = 1;\n", "parse.ts") }
  end
end

# The cases of libtsjs's tests/test_runtime.c, ported.
describe "libtsjs test_runtime.c" do
  it "inline_eval" do
    run_ts("const Color = { Red: 41 } as const;\nColor.Red + 1;\n").should eq(42)
  end

  it "persistent_set / persistent_get (within one context)" do
    with_context do |ctx|
      ctx.eval(Radbas::TSJS.transform("globalThis.answer = 40 + 2;\n", "persist.ts"))
      ctx.eval(Radbas::TSJS.transform("answer;\n", "persist.ts")).should eq(42)
    end
  end

  it "js_only_module / js_only_module_state" do
    with_context do |ctx|
      serve(ctx, {"plain.mjs" => "globalThis.__plain = 7 * 6;\nexport default __plain;\n"})
      ctx.import("plain.mjs")
      ctx.eval("__plain;\n", "plain_check.js").should eq(42)
    end
  end

  it "run_file / module_cache" do
    with_context do |ctx|
      serve(ctx, {
        "app.ts" => <<-TS,
          import mod from './module.ts';
          import { jsValue } from './other.js';
          import config from './config.json';
          globalThis.__count = (globalThis.__count ?? 0) + 1;
          globalThis.__run_result = mod + jsValue + config.bonus;
          TS
        "module.ts" => <<-TS,
          import type { Value } from './types.ts';
          type Hidden = Value;
          const ModuleValue = { Current: 21 } as const;
          const current: Value = ModuleValue.Current;
          export default current;
          TS
        "types.ts"    => "export type Value = number;\n",
        "config.json" => %({ "bonus": 1 }\n),
        "other.js"    => "export const jsValue = 21;\n",
      })
      ctx.import("app.ts")
      ctx.import("app.ts")
      ctx.eval("[__run_result, __count].join(',');\n").should eq("43,1")
    end
  end

  it "reused_transform_context" do
    run_ts("const Again = { Value: 42 } as const;\nAgain.Value;\n", "second.ts").should eq(42)
  end

  it "parse_error" do
    expect_raises(Radbas::TSJS::SyntaxError, /parse\.ts/) { run_ts("const value: = 1;\n", "parse.ts") }
  end

  it "promise_completion (awaited here; libtsjs rejected it)" do
    run_ts("Promise.resolve(1);\n", "promise.ts").should eq(1)
  end

  it "exception" do
    expect_raises(Radbas::TSJS::ScriptError, /boom/) { run_ts("throw new Error('boom');\n", "bad.ts") }
  end

  it "tsx_rejected" do
    expect_raises(Radbas::TSJS::SyntaxError, /component\.tsx/) { run_ts("const element = <div />;\n", "component.tsx") }
  end

  it "timeout" do
    with_context(timeout: 10.milliseconds) do |ctx|
      expect_raises(Radbas::TSJS::TimeoutError) { ctx.eval(Radbas::TSJS.transform("for (;;) {}\n", "timeout.ts")) }
    end
  end

  it "escape_check" do
    with_context do |ctx|
      serve(ctx, {"escape.ts" => "import leak from '../outside-zone/leak.ts';\nleak;\n", "outside-zone/leak.ts" => "export default 1;\n"})
      expect_raises(Radbas::TSJS::ModuleNotFoundError) { ctx.import("escape.ts") }
    end
  end

  it "the radbas flow shape: export default async (event, ctx) => …" do
    with_context do |ctx|
      serve(ctx, {"flows/notify.ts" => <<-TS})
        type Event = { dossier: { id: number; title: string } };
        type Ctx = { channel: string };
        export default async (event: Event, ctx: Ctx) => {
          await null;
          return { to: ctx.channel, text: `#${event.dossier.id}: ${event.dossier.title}` };
        };
        TS
      mod = ctx.import("flows/notify.ts")
      ctx.call(mod, "default", [JSON.parse(%({"dossier": {"id": 7, "title": "Roof"}})), {"channel" => "ops"}])
        .should eq(JSON.parse(%({"to": "ops", "text": "#7: Roof"})))
    end
  end
end

describe "transformer pool" do
  it "keeps serving after transformers fail, also to fibers already waiting" do
    big = "let a: number = 1;\n" * 80_000
    context = Fiber::ExecutionContext::Parallel.new("tsjs-pool", maximum: 4)
    results = Channel(String).new(48)
    48.times do |i|
      context.spawn do
        if i.even?
          # Too little time: the transformer is interrupted and dropped.
          Radbas::TSJS.transform(big, "big#{i}.ts", deadline: Time.instant + 1.millisecond)
          results.send("unexpected")
        else
          results.send(Radbas::TSJS.transform("const v: number = #{i};", "t#{i}.ts"))
        end
      rescue Radbas::TSJS::TimeoutError
        results.send("timeout")
      end
    end
    got = within(60.seconds) { Array.new(48) { results.receive } }
    got.count("timeout").should eq(24)
    got.reject("timeout").sort!.should eq((0...48).select(&.odd?).map { |i| "const v = #{i};" }.sort!)
  end

  it "fails at the deadline" do
    expect_raises(Radbas::TSJS::TimeoutError) { Radbas::TSJS.transform("const x = 1;", deadline: Time.instant - 1.second) }
    Radbas::TSJS.transform("const x: number = 1;", deadline: Time.instant + 10.seconds).should eq("const x = 1;")
  end

  it "rejects sources above max_source_size" do
    source = "/" * (Radbas::TSJS.max_source_size + 1)
    expect_raises(Radbas::TSJS::SourceTooLargeError, /big\.ts/) { Radbas::TSJS.transform(source, "big.ts") }
    expect_raises(Radbas::TSJS::SourceTooLargeError) { Radbas::TSJS.transform_cached(source, "big.ts") }
  end

  it "can't be resized once in use" do
    Radbas::TSJS.transform("const x = 1;")
    expect_raises(Radbas::TSJS::UsageError) { Radbas::TSJS.transformer_pool_size = 2 }
    expect_raises(ArgumentError) { Radbas::TSJS.transformer_pool_size = 0 }
  end

  it "caps the cache by bytes, evicting the least recently used" do
    cache = Radbas::TSJS::TransformCache.new(100)
    cache.fetch("a" * 20) { "A" * 20 }
    cache.fetch("b" * 20) { "B" * 20 }
    cache.fetch("a" * 20) { "unused" } # a is now the most recently used
    cache.fetch("c" * 20) { "C" * 20 } # evicts b
    cache.size.should eq(2)
    cache.bytes.should eq(80)
    cache.fetch("b" * 20) { "again" }.should eq("again")
    cache.fetch("x" * 60) { "X" * 60 }.should eq("X" * 60) # too big to cache
    cache.bytes.should be <= 100
  end
end
