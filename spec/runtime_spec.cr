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
      runtime.with_context(&.eval("1")).should eq(1)
    end
  end

  it "runs nested and concurrent contexts, each with its own engine" do
    with_runtime do |runtime|
      runtime.with_context do |outer|
        outer.eval("globalThis.side = 'outer'")
        runtime.with_context(&.eval("typeof side")).should eq("undefined")
        outer.eval("side").should eq("outer")
      end
    end
  end

  it "rejects a context used after its block" do
    with_runtime do |runtime|
      leaked = runtime.with_context { |ctx| ctx }
      expect_raises(Radbas::TSJS::UsageError, /freed/) { leaked.eval("1") }
      expect_raises(Radbas::TSJS::UsageError, /freed/) { leaked.memory_usage }
    end
  end

  it "applies its default timeout" do
    with_runtime(timeout: 30.milliseconds) do |runtime|
      runtime.timeout.should eq(30.milliseconds)
      expect_raises(Radbas::TSJS::TimeoutError) { runtime.with_context(&.eval("for (;;) {}")) }
    end
  end

  it "validates its limits" do
    expect_raises(ArgumentError) { Radbas::TSJS::Runtime.new(memory_limit: -1) }
    expect_raises(ArgumentError) { Radbas::TSJS::Runtime.new(memory_limit: 0) }
    expect_raises(ArgumentError) { Radbas::TSJS::Runtime.new(stack_size: 0) }
    expect_raises(ArgumentError) { Radbas::TSJS::Runtime.new(stack_size: 64 * 1024 * 1024) }
    expect_raises(ArgumentError) { Radbas::TSJS::Runtime.new(timeout: 0.seconds) }
    expect_raises(ArgumentError) { Radbas::TSJS::Runtime.new.with_context(timeout: -1.seconds) { } }
  end
end
