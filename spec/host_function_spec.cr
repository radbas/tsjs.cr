require "./spec_helper"

describe "host functions" do
  it "passes JSON arguments and returns the block's result" do
    with_context do |ctx|
      ctx.define_function("__host_add") { |args| args[0].as_i + args[1].as_i }
      ctx.eval("__host_add(40, 2)").should eq(42)

      ctx.define_function("__host_echo") { |args| args }
      ctx.eval("__host_echo(1, 'two', [3], {four: 4}, null, undefined, true)")
        .should eq(JSON.parse(%([1, "two", [3], {"four": 4}, null, null, true])))

      ctx.define_function("__host_hash") { |_args| {"a" => [1, 2], "b" => nil} }
      ctx.eval("JSON.stringify(__host_hash())").should eq(%({"a":[1,2],"b":null}))
    end
  end

  it "returns undefined for nil and null for JSON null" do
    with_context do |ctx|
      logs = [] of String
      ctx.define_function("__host_log") do |args|
        logs << args.map(&.to_s).join(" ")
        nil
      end
      ctx.define_function("__host_null") { |_args| JSON::Any.new(nil) }
      ctx.eval("[typeof __host_log('a', 1), __host_null()]").should eq(JSON.parse(%(["undefined", null])))
      logs.should eq(["a 1"])
    end
  end

  it "names the function" do
    with_context do |ctx|
      ctx.define_function("__host_x") { |_args| 1 }
      ctx.eval("[typeof __host_x, __host_x.name]").should eq(JSON.parse(%(["function", "__host_x"])))
    end
  end

  it "turns a Crystal exception into a catchable JavaScript Error without its message" do
    with_context do |ctx|
      ctx.define_function("__host_fail") { |_args| raise IO::Error.new("connect to postgres://app:secret@db/prod failed") }
      ctx.eval("try { __host_fail() } catch (e) { [e instanceof Error, e.name, e.message] }")
        .should eq(JSON.parse(%([true, "HostError", "internal error"])))
    end
  end

  it "shows scripts the message of a HostError" do
    with_context do |ctx|
      ctx.define_function("__host_fail") { |_args| raise Radbas::TSJS::HostError.new("unknown recipient") }
      ctx.eval("try { __host_fail() } catch (e) { e.name + ': ' + e.message }").should eq("HostError: unknown recipient")
      error = expect_raises(Radbas::TSJS::HostError, "HostError: unknown recipient") { ctx.eval("__host_fail()") }
      error.cause.should be_nil
    end
  end

  it "raises a HostError with the original exception as cause when uncaught" do
    with_context do |ctx|
      ctx.define_function("__host_fail") { |_args| raise ArgumentError.new("bad input") }
      error = expect_raises(Radbas::TSJS::HostError, "HostError: internal error") { ctx.eval("function f() { __host_fail() }\nf()") }
      error.cause.should be_a(ArgumentError)
      error.cause.try(&.message).should eq("bad input")

      ctx.eval("async function g() { await null; __host_fail() }")
      error = expect_raises(Radbas::TSJS::HostError, "HostError: internal error") { ctx.call("g") }
      error.cause.should be_a(ArgumentError)
    end
  end

  it "maps only the latest thrown error back to its exception" do
    with_context do |ctx|
      ctx.define_function("__host_fail") { |args| raise ArgumentError.new(args[0].as_s) }
      error = expect_raises(Radbas::TSJS::ScriptError, "HostError: internal error") do
        ctx.eval("let first; try { __host_fail('a') } catch (e) { first = e }\ntry { __host_fail('b') } catch {}\nthrow first")
      end
      error.cause.should be_nil
      error = expect_raises(Radbas::TSJS::HostError) { ctx.eval("try { __host_fail('c') } catch (e) { throw e }") }
      error.cause.try(&.message).should eq("c")
    end
  end

  it "refuses to run once the budget is spent" do
    with_context(timeout: 50.milliseconds) do |ctx|
      calls = 0
      ctx.define_function("__host_slow") do |_args|
        calls += 1
        sleep 100.milliseconds
        nil
      end
      expect_raises(Radbas::TSJS::TimeoutError) { ctx.eval("__host_slow(); try { __host_slow() } catch {} 'swallowed'") }
      calls.should eq(1)
    end
  end

  it "throws a ConversionError for arguments JSON can't represent" do
    with_context do |ctx|
      ctx.define_function("__host_any") { |_args| 1 }
      ctx.eval("try { __host_any(() => 1) } catch (e) { e.name }").should eq("ConversionError")
    end
  end

  it "supports nested JavaScript and Crystal calls" do
    with_context do |ctx|
      ctx.eval("function double(x) { return x * 2 }")
      ctx.define_function("__host_double_via_js") { |args| ctx.call("double", [args[0]]).as_i + 1 }
      ctx.eval("__host_double_via_js(20)").should eq(41)

      ctx.eval("function fact(n) { return n <= 1 ? 1 : n * __host_fact(n - 1) }")
      ctx.define_function("__host_fact") { |args| ctx.call("fact", [args[0]]) }
      ctx.eval("fact(10)").should eq(3628800)
    end
  end

  it "makes a timeout in a nested call uncatchable" do
    with_context(timeout: 50.milliseconds) do |ctx|
      ctx.eval("function spin() { for (;;) {} }")
      ctx.define_function("__host_spin") { |_args| ctx.call("spin") }
      expect_raises(Radbas::TSJS::TimeoutError) do
        ctx.eval("for (let i = 0; i < 3; i++) { try { __host_spin() } catch (e) {} } 'swallowed'")
      end
    end
  end

  it "raises a TimeoutError from a host function even if the engine rejects a promise with it" do
    with_context do |ctx|
      ctx.define_function("__host_timeout") { |_args| raise Radbas::TSJS::TimeoutError.new("lease lost") }
      expect_raises(Radbas::TSJS::TimeoutError, "lease lost") do
        ctx.eval("(async () => { try { await null; __host_timeout() } catch (e) { return 'caught' } })()")
      end
      expect_raises(Radbas::TSJS::TimeoutError, "lease lost") { ctx.eval("1") }
    end
  end

  it "survives GC between definition and call" do
    with_context do |ctx|
      10.times do |i|
        ctx.define_function("__host_#{i}") { |args| "#{i}:#{args[0]}" }
      end
      GC.collect
      ctx.eval("Array.from({length: 10}, (_, i) => globalThis['__host_' + i](i)).join(',')")
        .should eq((0...10).map { |i| "#{i}:#{i}" }.join(","))
    end
  end

  it "only blocks its own fiber while waiting" do
    with_context do |ctx|
      ticks = 0
      done = Channel(Nil).new
      spawn do
        5.times do
          ticks += 1
          sleep 2.milliseconds
        end
        done.send(nil)
      end
      ctx.define_function("__host_wait") do |_args|
        reader, writer = IO.pipe
        spawn do
          sleep 30.milliseconds
          writer.puts "ready"
        end
        line = reader.gets
        reader.close
        writer.close
        line
      end
      ctx.eval("__host_wait()").should eq("ready")
      ticks.should eq(5)
      done.receive
    end
  end

  it "refuses to run after the context ends" do
    with_runtime do |runtime|
      calls = 0
      runtime.with_context do |ctx|
        ctx.define_function("__host_count") { |_args| calls += 1 }
        ctx.eval("Promise.resolve().then(() => __host_count()); __host_count()")
      end
      calls.should eq(1)
    end
  end
end
