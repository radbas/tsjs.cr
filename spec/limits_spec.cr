require "./spec_helper"

describe "limits" do
  it "stops a busy loop with TimeoutError" do
    with_context(timeout: 50.milliseconds) do |ctx|
      started = Time.instant
      expect_raises(Radbas::TSJS::TimeoutError) { ctx.eval("for (;;) {}") }
      (Time.instant - started).should be < 2.seconds
    end
  end

  it "doesn't let JavaScript catch the timeout" do
    with_context(timeout: 50.milliseconds) do |ctx|
      expect_raises(Radbas::TSJS::TimeoutError) do
        ctx.eval("for (;;) { try { for (;;) {} } catch (e) {} finally {} }")
      end
    end
  end

  it "fails every later call once the budget is spent" do
    with_context(timeout: 20.milliseconds) do |ctx|
      expect_raises(Radbas::TSJS::TimeoutError) { ctx.eval("for (;;) {}") }
      expect_raises(Radbas::TSJS::TimeoutError) { ctx.eval("1") }
    end
  end

  it "gives every context its own budget" do
    with_runtime do |runtime|
      runtime.with_context(timeout: 20.milliseconds) do |ctx|
        expect_raises(Radbas::TSJS::TimeoutError) { ctx.eval("for (;;) {}") }
      end
      runtime.with_context(timeout: 1.second, &.eval("1")).should eq(1)
      runtime.with_context(&.eval("2")).should eq(2)
    end
  end

  it "tells host code the deadline and the time left" do
    with_context(timeout: 2.seconds) do |ctx|
      ctx.deadline.should be_close(Time.instant + 2.seconds, 500.milliseconds)
      ctx.remaining.should be_close(2.seconds, 500.milliseconds)
      ctx.cancelled?.should be_false
    end
  end

  it "stops an allocation loop with MemoryError" do
    with_context(memory_limit: 8 * 1024 * 1024) do |ctx|
      expect_raises(Radbas::TSJS::MemoryError) do
        ctx.eval("const a = []; for (;;) a.push({x: 'y'.repeat(100) + a.length})")
      end
    end
  end

  it "doesn't let JavaScript catch a MemoryError" do
    # The timeout turns a caught (swallowed) MemoryError into a failure, not a hang.
    with_context(timeout: 5.seconds, memory_limit: 8 * 1024 * 1024) do |ctx|
      expect_raises(Radbas::TSJS::MemoryError) do
        ctx.eval("let a = []; for (;;) { try { for (;;) a.push('x'.repeat(100000) + a.length) } catch (e) { a = [] } finally {} }")
      end
    end
  end

  it "doesn't let a script fake a MemoryError" do
    with_context do |ctx|
      error = expect_raises(Radbas::TSJS::ScriptError) do
        ctx.eval(%q(throw Object.assign(new Error(), {name: "InternalError", message: "out of memory"})))
      end
      error.name.should eq("InternalError")
    end
  end

  it "starts every run with an empty heap" do
    with_runtime(memory_limit: 8 * 1024 * 1024) do |runtime|
      runtime.with_context do |ctx|
        expect_raises(Radbas::TSJS::MemoryError) { ctx.eval("const a = []; for (let i = 0; ; i++) a.push('x'.repeat(100000) + i)") }
      end
      runtime.with_context do |ctx|
        ctx.eval("[1, 2, 3].length").should eq(3)
        ctx.memory_usage.malloc_size.should be < 2 * 1024 * 1024
        ctx.memory_usage.malloc_limit.should eq(8 * 1024 * 1024)
      end
    end
  end

  it "stops infinite recursion with StackOverflowError, a ScriptError" do
    with_context do |ctx|
      error = expect_raises(Radbas::TSJS::StackOverflowError) { ctx.eval("function f() { return f() + 1 }\nf()") }
      error.should be_a(Radbas::TSJS::ScriptError)
      error.name.should eq("RangeError")
    end
  end

  it "lets JavaScript catch a stack overflow" do
    with_context do |ctx|
      ctx.eval("function f() { return f() + 1 }\ntry { f() } catch (e) { e instanceof RangeError }").should be_true
    end
  end

  it "honours a smaller stack size" do
    with_context(stack_size: 64 * 1024) do |ctx|
      expect_raises(Radbas::TSJS::StackOverflowError) { ctx.eval("function f(n) { return n === 0 ? 0 : f(n - 1) + 1 }\nf(100000)") }
      ctx.eval("function g(n) { return n === 0 ? 0 : g(n - 1) + 1 }\ng(50)").should eq(50)
    end
  end

  describe "cancellation" do
    it "cancels a run from another thread" do
      token = Radbas::TSJS::CancelToken.new
      # Busy JavaScript never yields, so the canceller needs its own thread
      # (like a lease watchdog in another execution context would).
      canceller = Fiber::ExecutionContext::Isolated.new("canceller") do
        sleep 50.milliseconds
        token.cancel
      end
      with_context(cancel: token) do |ctx|
        expect_raises(Radbas::TSJS::CancelledError) { ctx.eval("for (;;) {}") }
        ctx.cancelled?.should be_true
      end
      canceller.wait
    end

    it "fails a run whose token is already cancelled" do
      token = Radbas::TSJS::CancelToken.new
      token.cancel
      with_context(cancel: token) do |ctx|
        expect_raises(Radbas::TSJS::CancelledError) { ctx.eval("1") }
      end
    end

    it "only cancels the runs given the token" do
      with_runtime do |runtime|
        token = Radbas::TSJS::CancelToken.new
        runtime.with_context(cancel: token) do |ctx|
          token.cancel
          expect_raises(Radbas::TSJS::CancelledError) { ctx.eval("1") }
        end
        runtime.with_context(&.eval("1")).should eq(1)
        runtime.with_context(cancel: Radbas::TSJS::CancelToken.new, &.eval("2")).should eq(2)
      end
    end
  end
end
