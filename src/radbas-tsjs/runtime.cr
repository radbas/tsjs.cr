module Radbas::TSJS
  # Memory statistics of a runtime (`JS_ComputeMemoryUsage`).
  record MemoryUsage,
    malloc_size : Int64,
    malloc_limit : Int64,
    memory_used_size : Int64,
    malloc_count : Int64,
    object_count : Int64,
    string_count : Int64,
    atom_count : Int64,
    function_count : Int64

  # Owns one QuickJS `JSRuntime`: a heap with a memory limit, a stack limit
  # and a time budget per run.
  #
  # A runtime is long-lived (one per worker fiber) and runs one context at a
  # time. It is not thread-safe and must not be shared between fibers: a
  # second `#with_context` while one is running raises `BusyError`.
  #
  # ```
  # runtime = Radbas::TSJS::Runtime.new(memory_limit: 64.megabytes)
  # runtime.with_context(timeout: 5.seconds) { |ctx| ctx.eval("1 + 1") } # => 2
  # runtime.close
  # ```
  class Runtime
    # :nodoc:
    enum Interrupt
      None
      Timeout
      Cancelled
      Discarding
    end

    Log = ::Log.for("radbas.tsjs")

    # At most this many leftover promise jobs are discarded after a run.
    MAX_DISCARDED_JOBS = 100_000

    DEFAULT_MEMORY_LIMIT = 64_i64 * 1024 * 1024
    DEFAULT_STACK_SIZE   = 1_i64 * 1024 * 1024

    # Heap limit in bytes (0 = none).
    getter memory_limit : Int64
    # Stack limit in bytes (0 = none).
    getter stack_size : Int64

    # :nodoc:
    getter raw : LibQuickJS::JSRuntime

    # Receives promise rejections that no handler caught by the end of a run.
    # They don't fail the run. Without a hook they are logged as warnings
    # (`Log` source "radbas.tsjs").
    property on_unhandled_rejection : Proc(Error, Nil)?

    # The context of the running `#with_context` block. Holding it here keeps
    # it reachable for the GC while C code points at it.
    protected getter current : Context?

    protected getter interrupt = Interrupt::None

    @deadline : Time::Instant?
    @in_use = Atomic(Bool).new(false)
    @cancelled = Atomic(Bool).new(false)
    @closed = false

    def initialize(memory_limit : Int = DEFAULT_MEMORY_LIMIT, stack_size : Int = DEFAULT_STACK_SIZE)
      raise ArgumentError.new("memory_limit must be >= 0") if memory_limit < 0
      raise ArgumentError.new("stack_size must be >= 0") if stack_size < 0
      @memory_limit = memory_limit.to_i64
      @stack_size = stack_size.to_i64

      @raw = LibQuickJS.JS_NewRuntime
      raise MemoryError.new("could not create a QuickJS runtime") if @raw.null?
      LibQuickJS.JS_SetMemoryLimit(@raw, @memory_limit)
      LibQuickJS.JS_SetMaxStackSize(@raw, @stack_size)

      opaque = Box.box(self)
      LibQuickJS.JS_SetRuntimeOpaque(@raw, opaque)
      LibQuickJS.JS_SetInterruptHandler(@raw, ->__tsjs_interrupt_handler, opaque)
      LibQuickJS.JS_SetHostPromiseRejectionTracker(@raw, ->__tsjs_rejection_tracker, opaque)
      LibQuickJS.JS_SetModuleLoaderFunc2(@raw, ->__tsjs_module_normalize, ->__tsjs_module_load,
        ->__tsjs_module_check_attributes, opaque)
    end

    # Sets `#on_unhandled_rejection` from a block.
    def on_unhandled_rejection(&block : Error ->) : Nil
      @on_unhandled_rejection = block
    end

    # Runs the block with a fresh context and frees the context afterwards,
    # also when the block raises. A context never outlives the block.
    #
    # *timeout* is the budget for the whole block: script execution, awaiting
    # promises and time spent in host functions all count. Host functions must
    # bound their own I/O; the budget is only checked while JavaScript runs.
    def with_context(timeout : Time::Span? = nil, & : Context -> T) : T forall T
      raise BusyError.new("runtime is closed") if @closed
      unless @in_use.compare_and_set(false, true)[1]
        raise BusyError.new("runtime is already running a context")
      end

      begin
        @cancelled.set(false)
        @interrupt = Interrupt::None
        @deadline = timeout.try { |span| Time.instant + span }
        LibQuickJS.JS_UpdateStackTop(@raw)

        context = Context.new(self)
        @current = context
        begin
          yield context
        ensure
          context.free
          @current = nil
          LibQuickJS.JS_RunGC(@raw)
        end
      ensure
        @deadline = nil
        @in_use.set(false)
      end
    end

    # Stops the current run as soon as possible: running JavaScript is
    # interrupted and the block gets a `CancelledError`. May be called from
    # another fiber or thread. Has no effect when no run is active.
    def cancel : Nil
      @cancelled.set(true) if @in_use.get
    end

    # Whether a `#with_context` block is running.
    def busy? : Bool
      @in_use.get
    end

    def closed? : Bool
      @closed
    end

    # Memory statistics of the engine heap.
    def memory_usage : MemoryUsage
      raise BusyError.new("runtime is closed") if @closed
      LibQuickJS.JS_ComputeMemoryUsage(@raw, out usage)
      MemoryUsage.new(
        malloc_size: usage.malloc_size,
        malloc_limit: usage.malloc_limit,
        memory_used_size: usage.memory_used_size,
        malloc_count: usage.malloc_count,
        object_count: usage.obj_count,
        string_count: usage.str_count,
        atom_count: usage.atom_count,
        function_count: usage.js_func_count,
      )
    end

    # Runs the engine's cycle collector.
    def gc : Nil
      raise BusyError.new("runtime is closed") if @closed
      LibQuickJS.JS_RunGC(@raw)
    end

    # Frees the engine. Raises `BusyError` while a context is running.
    def close : Nil
      return if @closed
      unless @in_use.compare_and_set(false, true)[1]
        raise BusyError.new("can't close a runtime while it runs a context")
      end
      @closed = true
      LibQuickJS.JS_FreeRuntime(@raw)
    end

    # Never frees: finalizer timing and thread are undefined, and freeing the
    # engine there could race with a run. A runtime without `#close` leaks.
    def finalize
      return if @closed
      Crystal::System.print_error("radbas-tsjs: a Radbas::TSJS::Runtime was garbage-collected without #close; its engine memory is leaked\n")
    end

    # Called by the engine's interrupt handler while JavaScript runs. Must not
    # raise. Remembers why it fired so the error becomes a TimeoutError or a
    # CancelledError, not a generic InternalError.
    #
    # :nodoc:
    def interrupt? : Bool
      return true unless @interrupt.none?
      if @cancelled.get
        @interrupt = Interrupt::Cancelled
      elsif (deadline = @deadline) && Time.instant >= deadline
        @interrupt = Interrupt::Timeout
      end
      !@interrupt.none?
    end

    # Raises if the run must stop: called before entering JavaScript and by
    # the await loop.
    protected def check_budget! : Nil
      return unless interrupt?
      if error = interrupt_error
        raise error
      end
    end

    # The error for the interrupt that fired, if any.
    protected def interrupt_error : Error?
      case @interrupt
      in .timeout?                 then TimeoutError.new
      in .cancelled?, .discarding? then CancelledError.new
      in .none?                    then nil
      end
    end

    # Empties the job queue after a run. There's no API to drop jobs, so they
    # run with the interrupt forced on: each stops at its first interrupt
    # poll, host functions refuse to run, and errors are dropped.
    protected def discard_jobs : Nil
      previous = @interrupt
      @interrupt = Interrupt::Discarding
      count = 0
      while LibQuickJS.JS_IsJobPending(@raw)
        if count >= MAX_DISCARDED_JOBS
          Log.warn { "gave up discarding promise jobs after #{count}; they stay queued" }
          break
        end
        if LibQuickJS.JS_ExecutePendingJob(@raw, out job_context) < 0
          LibQuickJS.JS_FreeValue(job_context, LibQuickJS.JS_GetException(job_context))
        end
        count += 1
      end
    ensure
      @interrupt = previous if previous
    end

    protected def report_unhandled_rejection(error : Error) : Nil
      if hook = @on_unhandled_rejection
        hook.call(error)
      else
        Log.warn(exception: error) { "unhandled promise rejection: #{error.message}" }
      end
    rescue ex
      Log.error(exception: ex) { "on_unhandled_rejection hook raised" }
    end
  end
end

# Interrupt handler (`JSInterruptHandler`). Polled by the engine while
# JavaScript runs; a non-zero result throws an uncatchable "interrupted" error.
fun __tsjs_interrupt_handler(ctx : Radbas::TSJS::LibQuickJS::JSContext, opaque : Void*) : LibC::Int
  begin
    Box(Radbas::TSJS::Runtime).unbox(opaque).interrupt? ? 1 : 0
  rescue
    1
  end
end
