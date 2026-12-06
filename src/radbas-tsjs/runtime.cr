module Radbas::TSJS
  Log = ::Log.for("radbas.tsjs")

  # Memory statistics of a run's engine heap (`JS_ComputeMemoryUsage`).
  record MemoryUsage,
    malloc_size : Int64,
    malloc_limit : Int64,
    memory_used_size : Int64,
    malloc_count : Int64,
    object_count : Int64,
    string_count : Int64,
    atom_count : Int64,
    function_count : Int64

  # Limits and settings for runs.
  #
  # Every `#with_context` gets a fresh engine (heap, global scope, module
  # cache, job queue) that is freed when the block ends, so runs share
  # nothing. A runtime holds no engine itself: any number of fibers and
  # threads may use one runtime, also at the same time.
  #
  # ```
  # runtime = Radbas::TSJS::Runtime.new(memory_limit: 64 * 1024 * 1024, timeout: 5.seconds)
  # runtime.with_context { |ctx| ctx.eval("1 + 1") } # => 2
  # ```
  class Runtime
    # Turns a TypeScript module source into JavaScript:
    # `(source, module name, run deadline) -> code`.
    alias Transform = Proc(String, String, Time::Instant?, String)

    DEFAULT_MEMORY_LIMIT = 64_i64 * 1024 * 1024
    DEFAULT_STACK_SIZE   = 1_i64 * 1024 * 1024
    # Crystal fiber stacks are 8 MiB. The JS stack lives on the fiber's
    # stack, with host function frames and a nested transform on top.
    MAX_STACK_SIZE  = 4_i64 * 1024 * 1024
    DEFAULT_TIMEOUT = 30.seconds

    # Heap limit per run, in bytes.
    getter memory_limit : Int64
    # JavaScript stack limit per run, in bytes.
    getter stack_size : Int64
    # Default time budget of a run.
    getter timeout : Time::Span
    # How TypeScript modules become JavaScript; nil rejects them.
    getter transform : Transform?

    # Receives promise rejections that no handler caught by the end of a run.
    # They don't fail the run. Without a hook they are logged as warnings
    # (`Log` source "radbas.tsjs"). Set it before runs start.
    property on_unhandled_rejection : Proc(Error, Nil)?

    # *transform* defaults to the bundled Sucrase pool and its cache
    # (`Radbas::TSJS.transform_cached`). Pass `nil` to reject TypeScript
    # modules, e.g. when sources are transformed when they are saved
    # (`Radbas::TSJS.check`) and the module loader serves JavaScript.
    def initialize(memory_limit : Int = DEFAULT_MEMORY_LIMIT, stack_size : Int = DEFAULT_STACK_SIZE,
                   timeout : Time::Span = DEFAULT_TIMEOUT,
                   @transform : Transform? = ->Radbas::TSJS.transform_cached(String, String, Time::Instant?))
      raise ArgumentError.new("memory_limit must be > 0") unless memory_limit > 0
      raise ArgumentError.new("stack_size must be > 0 and <= #{MAX_STACK_SIZE}") unless 0 < stack_size <= MAX_STACK_SIZE
      Runtime.validate_timeout(timeout)
      @memory_limit = memory_limit.to_i64
      @stack_size = stack_size.to_i64
      @timeout = timeout
    end

    # Sets `#on_unhandled_rejection` from a block.
    def on_unhandled_rejection(&block : Error ->) : Nil
      @on_unhandled_rejection = block
    end

    # Runs the block with a fresh context and frees it afterwards, also when
    # the block raises. A context never outlives the block.
    #
    # *timeout* is the budget for the whole block: script execution, awaiting
    # promises and time spent in host functions all count. Host functions must
    # bound their own I/O (`Context#remaining`); the budget is only checked
    # while JavaScript runs. *cancel* stops the run when cancelled.
    def with_context(timeout : Time::Span = @timeout, cancel : CancelToken? = nil, & : Context -> T) : T forall T
      Runtime.validate_timeout(timeout)
      context = Context.new(self)
      begin
        context.run(timeout, cancel) { yield context }
      ensure
        context.free
      end
    end

    protected def self.validate_timeout(timeout : Time::Span) : Nil
      raise ArgumentError.new("timeout must be > 0") unless timeout.positive?
    end
  end
end
