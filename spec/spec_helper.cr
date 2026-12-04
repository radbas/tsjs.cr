require "spec"
require "../src/radbas-tsjs"

# Runs the block with a fresh runtime and closes it afterwards. With the debug
# engine (-Dtsjs_debug), closing asserts that no JavaScript objects leaked.
def with_runtime(**options, &)
  runtime = Radbas::TSJS::Runtime.new(**options)
  begin
    yield runtime
  ensure
    runtime.close
  end
end

# Shorthand: one runtime, one context.
def with_context(timeout : Time::Span? = nil, **options, &)
  with_runtime(**options) do |runtime|
    runtime.with_context(timeout: timeout) { |ctx| yield ctx }
  end
end

# A module loader over an in-memory file tree.
def serve(ctx : Radbas::TSJS::Context, files : Hash(String, String)) : Nil
  ctx.module_loader = ->(name : String) {
    files[name]?.try { |code| Radbas::TSJS::Source.for(name, code) }
  }
end
