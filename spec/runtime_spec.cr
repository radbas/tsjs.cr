require "./spec_helper"

describe Radbas::TSJS::Runtime do
  it "runs a context and returns the block's value" do
    with_runtime do |runtime|
      runtime.with_context(&.eval("6 * 7")).should eq(42)
    end
  end

  it "is reusable for many contexts" do
    with_runtime do |runtime|
      10.times do |i|
        runtime.with_context(&.eval("#{i} + 1")).should eq(i + 1)
      end
    end
  end

  it "doesn't keep globals between contexts" do
    with_runtime do |runtime|
      runtime.with_context(&.eval("globalThis.answer = 42"))
      runtime.with_context(&.eval("typeof answer")).should eq("undefined")
    end
  end

  it "frees the context when the block raises" do
    with_runtime do |runtime|
      expect_raises(Exception, "boom") do
        runtime.with_context do |ctx|
          ctx.eval("globalThis.x = {big: new Array(1000).fill('x')}")
          raise "boom"
        end
      end
      runtime.busy?.should be_false
      runtime.with_context(&.eval("1")).should eq(1)
    end
  end

  it "rejects re-entry while a context runs" do
    with_runtime do |runtime|
      runtime.with_context do
        runtime.busy?.should be_true
        expect_raises(Radbas::TSJS::BusyError, /already running/) do
          runtime.with_context { }
        end
      end
      runtime.busy?.should be_false
    end
  end

  it "rejects a context used after its block" do
    with_runtime do |runtime|
      leaked = runtime.with_context { |ctx| ctx }
      expect_raises(Radbas::TSJS::BusyError, /freed/) { leaked.eval("1") }
    end
  end

  it "can't be closed while running and can't run when closed" do
    runtime = Radbas::TSJS::Runtime.new
    runtime.with_context do
      expect_raises(Radbas::TSJS::BusyError) { runtime.close }
    end
    runtime.close
    runtime.closed?.should be_true
    runtime.close # idempotent
    expect_raises(Radbas::TSJS::BusyError, /closed/) { runtime.with_context { } }
  end

  it "reports memory usage" do
    with_runtime(memory_limit: 32 * 1024 * 1024) do |runtime|
      usage = runtime.memory_usage
      usage.malloc_limit.should eq(32 * 1024 * 1024)
      usage.malloc_size.should be > 0
    end
  end

  it "validates its limits" do
    expect_raises(ArgumentError) { Radbas::TSJS::Runtime.new(memory_limit: -1) }
    expect_raises(ArgumentError) { Radbas::TSJS::Runtime.new(stack_size: -1) }
  end
end
