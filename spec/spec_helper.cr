require "spec"
require "../src/radbas-tsjs"

# Yields a runtime. Every run frees its own engine; with the debug engine
# (-Dtsjs_debug), freeing asserts that no JavaScript objects leaked.
def with_runtime(**options, &)
  yield Radbas::TSJS::Runtime.new(**options)
end

# Shorthand: one runtime, one context.
def with_context(timeout : Time::Span? = nil, cancel : Radbas::TSJS::CancelToken? = nil, **options, &)
  with_runtime(**options) do |runtime|
    runtime.with_context(timeout: timeout || runtime.timeout, cancel: cancel) { |ctx| yield ctx }
  end
end

# A module loader over an in-memory file tree.
def serve(ctx : Radbas::TSJS::Context, files : Hash(String, String)) : Nil
  ctx.module_loader = ->(name : String) {
    files[name]?.try { |code| Radbas::TSJS::Source.for(name, code) }
  }
end

# Runs the block on another thread and fails if it doesn't finish in time.
def within(span : Time::Span, &block : -> T) : T forall T
  done = Channel(T | Exception).new(1)
  Fiber::ExecutionContext::Isolated.new("within") do
    done.send(block.call)
  rescue ex
    done.send(ex)
  end
  select
  when result = done.receive
    raise result if result.is_a?(Exception)
    result
  when timeout(span)
    fail "didn't finish within #{span}"
  end
end
