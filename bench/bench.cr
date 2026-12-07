# Benchmarks: `make bench` (release build).
require "benchmark"
require "../src/radbas-tsjs"

FLOW = <<-TS
  type Event = { id: number; items: { name: string; qty: number }[] };
  export default (event: Event) => ({ id: event.id, total: event.items.reduce((s, i) => s + i.qty, 0) });
  export function echo<T>(value: T): T { return value; }
  export function noop(): void {}
  TS

EVENT = JSON.parse({
  "id"    => 1,
  "items" => (1..50).map { |i| {"name" => "item #{i}", "qty" => i, "tags" => ["a", "b"]} },
}.to_json)

def serve(ctx)
  ctx.module_loader = ->(name : String) { Radbas::TSJS::Source.new(FLOW, :typescript) if name == "flow.ts" }
end

runtime = Radbas::TSJS::Runtime.new
Radbas::TSJS.transform("warm: number", "w.ts")

puts "QuickJS-ng #{Radbas::TSJS.quickjs_version}, " \
     "Sucrase #{Radbas::TSJS::Transformer::SUCRASE_VERSION}, " \
     "event JSON #{EVENT.to_json.bytesize} bytes"
puts

Benchmark.ips do |x|
  x.report("context: create + free") { runtime.with_context { } }
  x.report("context: eval '1 + 1'") { runtime.with_context(&.eval("1 + 1")) }
  x.report("run: import + call flow") do
    runtime.with_context do |ctx|
      serve(ctx)
      ctx.call(ctx.import("flow.ts"), "default", [EVENT])
    end
  end
end

puts
runtime.with_context do |ctx|
  serve(ctx)
  mod = ctx.import("flow.ts")
  ctx.define_function("__host_noop") { |_args| nil }
  ctx.eval("function callHost() { for (let i = 0; i < 1000; i++) __host_noop(i) }")
  Benchmark.ips do |x|
    x.report("call: noop export") { ctx.call(mod, "noop") }
    x.report("call: flow (JSON in)") { ctx.call(mod, "default", [EVENT]) }
    x.report("call: echo (JSON in + out)") { ctx.call(mod, "echo", [EVENT]) }
    x.report("host: 1000 calls from JS") { ctx.call("callHost") }
  end
end

puts
Benchmark.ips do |x|
  x.report("transform: flow") { Radbas::TSJS.transform(FLOW, "flow.ts") }
  x.report("check: flow") { Radbas::TSJS.check(FLOW, "flow.ts") }
  x.report("transform: cached") { Radbas::TSJS.transform_cached(FLOW, "flow.ts") }
end

puts
started = Time.instant
transformer = Radbas::TSJS::Transformer.new
puts "transformer startup (bundle compile): #{(Time.instant - started).total_milliseconds.round(1)} ms"
transformer.close
