# Leak soak test: repeats every owning code path many times and checks that
# RSS stays flat once warmed up. Run with `make leakcheck` (release build), or
# under valgrind with `make valgrind`.
require "../../src/radbas-tsjs"

module Soak
  PAGE_SIZE = LibC.sysconf(LibC::SC_PAGESIZE)

  # Under valgrind, RSS says nothing; valgrind's leak check decides.
  CHECK_RSS = ENV["SOAK_CHECK_RSS"]? != "0"

  def self.rss_kib : Int64
    resident = File.read("/proc/self/statm").split[1].to_i64
    resident * PAGE_SIZE // 1024
  end

  # Runs *iterations* of the block after a warm-up fifth, sampling RSS at the
  # start, middle and end. A leak keeps growing in both halves; a one-off step
  # (malloc arenas, GC heap expansion) does not.
  def self.run(name : String, iterations : Int32, tolerance_kib : Int64 = 1024, &block : ->) : Bool
    warmup = Math.max(iterations // 5, 1)
    half = Math.max((iterations - warmup) // 2, 1)
    warmup.times { block.call }
    baseline = sample
    half.times { block.call }
    middle = sample
    half.times { block.call }
    final = sample
    first, second = middle - baseline, final - middle
    ok = !CHECK_RSS || first <= tolerance_kib || second <= tolerance_kib
    puts "#{ok ? "ok  " : "LEAK"} #{name.ljust(32)} #{iterations} iterations, RSS #{baseline} -> #{middle} -> #{final} KiB"
    ok
  end

  private def self.sample : Int64
    3.times { GC.collect }
    rss_kib
  end
end

scale = (ENV["SOAK_SCALE"]? || "1").to_f
iterations = ->(n : Int32) { Math.max((n * scale).to_i, 5) }

FILES = {
  "flows/notify.ts" => <<-TS,
    import { format } from "./lib/format.ts";
    import config from "./config.json";
    type Event = { dossier: { id: number; title: string } };
    export default async (event: Event) => {
      await null;
      __host_log("notify", event.dossier.id);
      return { text: format(event.dossier.title), level: config.level };
    };
    TS
  "flows/lib/format.ts" => %(export const format = (s: string): string => s.toUpperCase();),
  "flows/config.json"   => %({"level": 2}),
}

def serve(ctx : Radbas::TSJS::Context) : Nil
  ctx.module_loader = ->(name : String) { FILES[name]?.try { |code| Radbas::TSJS::Source.for(name, code) } }
end

EVENT = JSON.parse(%({"dossier": {"id": 7, "title": "roof"}}))
# Generous: the budget isn't under test here, and valgrind is slow.
BUDGET = 60.seconds
results = [] of Bool

# Create the transformer (compiles the Sucrase bundle) before measuring.
Radbas::TSJS.transform("warm: number", "warm.ts")

results << Soak.run("context create/free", iterations.call(20_000)) do
  Radbas::TSJS::Runtime.new.with_context { }
end

runtime = Radbas::TSJS::Runtime.new(memory_limit: 16 * 1024 * 1024)
runtime.on_unhandled_rejection { |_error| }

results << Soak.run("context eval", iterations.call(100_000)) do
  runtime.with_context(timeout: BUDGET) { |ctx| ctx.eval("[1, 'two', {three: 3}]") }
end

results << Soak.run("flow run (import + call + host)", iterations.call(100_000)) do
  runtime.with_context(timeout: BUDGET) do |ctx|
    serve(ctx)
    ctx.define_function("__host_log") { |_args| nil }
    ctx.call(ctx.import("flows/notify.ts"), "default", [EVENT])
  end
end

results << Soak.run("script errors", iterations.call(50_000)) do
  runtime.with_context do |ctx|
    begin
      ctx.eval("function f() { throw new TypeError('x') }\nf()")
    rescue Radbas::TSJS::ScriptError
    end
    begin
      ctx.eval("let = ;")
    rescue Radbas::TSJS::SyntaxError
    end
    begin
      ctx.eval("Promise.reject(new Error('r'))")
    rescue Radbas::TSJS::ScriptError
    end
  end
end

results << Soak.run("module errors", iterations.call(20_000)) do
  runtime.with_context do |ctx|
    serve(ctx)
    begin
      ctx.import("flows/missing.ts")
    rescue Radbas::TSJS::ModuleNotFoundError
    end
    begin
      ctx.eval(%(import "qjs:std";), "m.js", module: true)
    rescue Radbas::TSJS::ModuleNotFoundError
    end
  end
end

results << Soak.run("host function errors", iterations.call(50_000)) do
  runtime.with_context do |ctx|
    ctx.define_function("__host_fail") { |_args| raise "nope" }
    ctx.eval("try { __host_fail() } catch (e) { e.message }")
    begin
      ctx.eval("__host_fail()")
    rescue Radbas::TSJS::ScriptError
    end
  end
end

results << Soak.run("unhandled rejections + leftover jobs", iterations.call(50_000)) do
  runtime.with_context do |ctx|
    ctx.eval("Promise.reject(new Error('lost')); (async () => { for (let i = 0; i < 5; i++) await null })(); 1")
  end
end

results << Soak.run("cancelled runs", iterations.call(20_000)) do
  token = Radbas::TSJS::CancelToken.new
  token.cancel
  runtime.with_context(cancel: token) do |ctx|
    ctx.eval("1")
  rescue Radbas::TSJS::CancelledError
  end
end

results << Soak.run("timeouts", iterations.call(2_000)) do
  runtime.with_context(timeout: 1.millisecond) do |ctx|
    ctx.eval("for (;;) {}")
  rescue Radbas::TSJS::TimeoutError
  end
end

results << Soak.run("memory limit", iterations.call(500)) do
  runtime.with_context do |ctx|
    ctx.eval("const a = []; for (;;) a.push({x: 'y'.repeat(100) + a.length})")
  rescue Radbas::TSJS::MemoryError
  end
end

results << Soak.run("stack overflow", iterations.call(5_000)) do
  runtime.with_context do |ctx|
    ctx.eval("function f() { return f() + 1 }\nf()")
  rescue Radbas::TSJS::StackOverflowError
  end
end

results << Soak.run("transform (uncached)", iterations.call(20_000)) do
  code = "const E = { A: #{Random.rand(1000)} } as const;\n" \
         "namespace T { export type X = number }\n" \
         "export const x: T.X = E.A;"
  Radbas::TSJS.transform(code, "t.ts")
end

results << Soak.run("check + syntax errors", iterations.call(10_000)) do
  Radbas::TSJS.check("export const x: number = 1;", "ok.ts")
  begin
    Radbas::TSJS.check("let a = 1;\nlet a = 2;", "dup.ts")
  rescue Radbas::TSJS::SyntaxError
  end
  begin
    Radbas::TSJS.transform("const value: = 1;", "bad.ts")
  rescue Radbas::TSJS::SyntaxError
  end
end

exit(results.all? ? 0 : 1)
