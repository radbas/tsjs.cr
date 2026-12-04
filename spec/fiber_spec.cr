require "./spec_helper"
require "wait_group"

# One runtime per worker fiber; flows that block in host functions.
private def run_workers(context : Fiber::ExecutionContext, workers : Int32, runs : Int32) : Array(String)
  results = Channel(String).new(workers * runs)
  errors = [] of Exception
  lock = Mutex.new
  group = WaitGroup.new(workers)
  workers.times do |worker|
    context.spawn(name: "worker-#{worker}") do
      runtime = Radbas::TSJS::Runtime.new
      begin
        runs.times do |run|
          runtime.with_context(timeout: 5.seconds) do |ctx|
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
        runtime.close
        group.done
      end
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
  it "runs one runtime per fiber in a single-threaded execution context" do
    context = Fiber::ExecutionContext::Concurrent.new("tsjs-concurrent")
    run_workers(context, workers: 4, runs: 20).sort!.should eq(expected(4, 20))
  end

  it "runs one runtime per fiber in a parallel execution context" do
    context = Fiber::ExecutionContext::Parallel.new("tsjs-parallel", maximum: 4)
    run_workers(context, workers: 8, runs: 20).sort!.should eq(expected(8, 20))
  end

  it "rejects a second fiber on a busy runtime" do
    with_runtime do |runtime|
      entered = Channel(Nil).new
      release = Channel(Nil).new
      spawn do
        runtime.with_context do |ctx|
          ctx.define_function("__host_block") do |_args|
            entered.send(nil)
            release.receive
          end
          ctx.eval("__host_block()")
        end
      end
      entered.receive
      expect_raises(Radbas::TSJS::BusyError) { runtime.with_context { } }
      release.send(nil)
      while runtime.busy?
        Fiber.yield
      end
      runtime.with_context(&.eval("1")).should eq(1)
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
