require "spec"
require "../src/tsjs"

# Runs the block with a fresh runtime and closes it afterwards. With the debug
# engine (-Dtsjs_debug), closing asserts that no JavaScript objects leaked.
def with_runtime(**options, &)
  runtime = TSJS::Runtime.new(**options)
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
