require "./spec_helper"
require "wait_group"

# Many fibers share one runtime; flows block in host functions.
private def run_workers(context : Fiber::ExecutionContext, workers : Int32, runs : Int32) : Array(String)
  runtime = Radbas::TSJS::Runtime.new(timeout: 5.seconds)
  results = Channel(String).new(workers * runs)
  errors = [] of Exception
  lock = Mutex.new
  group = WaitGroup.new(workers)
  workers.times do |worker|
    context.spawn(name: "worker-#{worker}") do
      runs.times do |run|
        runtime.with_context do |ctx|
          ctx.define_function("__host_wait") do |args|
            sleep 1.millisecond # blocks: the fiber may resume on another thread
            args[0].as_s.upcase
          end
          ctx.module_loader = ->(name : String) {
            Radbas::TSJS::Source.new(<<-TS, :typescript) if name == "flow.ts"
              export default async (who: string): Promise<string> => {
                const a: string = __host_wait(who);
                await null;
                const b: string = __host_wait(a + "!");
                return `${b}:${[1, 2, 3].map((x) => x * 2).join("")}`;
              };
              TS
          }
          results.send(ctx.call(ctx.import("flow.ts"), "default", ["w#{worker}r#{run}"]).as_s)
        end
      end
    rescue ex
      lock.synchronize { errors << ex }
    ensure
      group.done
    end
  end
  group.wait
  errors.first?.try { |error| raise error }
  Array.new(workers * runs) { results.receive }
end

private def expected(workers, runs)
  (0...workers).flat_map { |worker| (0...runs).map { |run| "W#{worker}R#{run}!:246" } }.sort!
end

describe "fibers and threads" do
  it "shares one runtime between fibers in a single-threaded execution context" do
    context = Fiber::ExecutionContext::Concurrent.new("tsjs-concurrent")
    run_workers(context, workers: 4, runs: 20).sort!.should eq(expected(4, 20))
  end

  it "shares one runtime between fibers in a parallel execution context" do
    context = Fiber::ExecutionContext::Parallel.new("tsjs-parallel", maximum: 4)
    run_workers(context, workers: 8, runs: 20).sort!.should eq(expected(8, 20))
  end

  it "rejects a context used from another fiber" do
    with_context do |ctx|
      result = Channel(Exception?).new
      spawn do
        ctx.eval("1")
        result.send(nil)
      rescue ex
        result.send(ex)
      end
      error = result.receive
      error.should be_a(Radbas::TSJS::UsageError)
      error.try(&.message).to_s.should contain("another fiber")
      ctx.eval("1").should eq(1)
    end
  end

  it "lets other fibers read the deadline and cancellation" do
    with_context(timeout: 1.second) do |ctx|
      result = Channel(Bool).new
      spawn { result.send(ctx.remaining.positive? && !ctx.cancelled?) }
      result.receive.should be_true
    end
  end

  it "transforms from many threads through the pool" do
    context = Fiber::ExecutionContext::Parallel.new("tsjs-transform", maximum: 4)
    results = Channel(String).new(32)
    32.times do |i|
      context.spawn { results.send(Radbas::TSJS.transform("const v: number = #{i};", "t#{i}.ts")) }
    end
    Array.new(32) { results.receive }.sort!.should eq((0...32).map { |i| "const v = #{i};" }.sort!)
  end
end
