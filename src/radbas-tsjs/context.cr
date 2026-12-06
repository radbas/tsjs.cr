require "log"

module Radbas::TSJS
  # One run: its own QuickJS engine (heap, global scope, module cache, job
  # queue), created for a `Runtime#with_context` block and freed with it.
  # Nothing is shared with other runs.
  #
  # A context belongs to the fiber that runs the block. Using it from another
  # fiber, or after the block, raises `UsageError`.
  class Context
    # The engine's built-in objects that every context gets.
    #
    # BaseObjects already includes BigInt, and RegExp includes the RegExp
    # compiler. Eval is needed by `JS_Eval`. Left out: WeakRef and
    # FinalizationRegistry (behaviour depends on the GC), Performance,
    # DOMException and atob/btoa.
    INTRINSICS = %w[BaseObjects Date Eval RegExp JSON Proxy MapSet TypedArrays Promise]

    alias ModuleResolver = String -> Source?

    # :nodoc:
    getter raw : LibQuickJS::JSContext
    # :nodoc:
    getter host_functions : HostFunctions
    # :nodoc:
    getter rejections : RejectionTracker

    @rt : LibQuickJS::JSRuntime
    @budget : Budget
    @errors : ErrorBridge
    @json : JSONBridge
    @modules : Modules
    @on_unhandled_rejection : Proc(Error, Nil)?
    @fiber : Fiber
    @namespaces = [] of LibQuickJS::JSValue
    @running = false
    @freed = false

    protected def initialize(runtime : Runtime, modules : Modules? = nil)
      @budget = Budget.new
      @modules = modules || VirtualModules.new(runtime.transform, @budget)
      @on_unhandled_rejection = runtime.on_unhandled_rejection
      @fiber = Fiber.current
      @rt, @raw = Context.create_engine(runtime)
      @errors = ErrorBridge.new(@raw, @budget)
      @json = JSONBridge.new(@raw, @errors)
      @host_functions = HostFunctions.new(@budget, @errors, @json)
      @rejections = RejectionTracker.new(@raw, @errors)

      opaque = Box.box(self)
      LibQuickJS.JS_SetContextOpaque(@raw, opaque)
      LibQuickJS.JS_SetInterruptHandler(@rt, ->__tsjs_interrupt_handler, opaque)
      LibQuickJS.JS_SetHostPromiseRejectionTracker(@rt, ->__tsjs_rejection_tracker, opaque)
      LibQuickJS.JS_SetModuleLoaderFunc2(@rt, ->__tsjs_module_normalize, ->__tsjs_module_load,
        ->__tsjs_module_check_attributes, opaque)
    end

    protected def self.create_engine(runtime : Runtime) : {LibQuickJS::JSRuntime, LibQuickJS::JSContext}
      rt = LibQuickJS.JS_NewRuntime
      raise MemoryError.new("could not create a QuickJS runtime") if rt.null?
      LibQuickJS.JS_SetMemoryLimit(rt, runtime.memory_limit)
      LibQuickJS.JS_SetMaxStackSize(rt, runtime.stack_size)
      ctx = LibQuickJS.JS_NewContextRaw(rt)
      ok = !ctx.null?
      {% for name in INTRINSICS %}
        ok &&= LibQuickJS.JS_AddIntrinsic{{ name.id }}(ctx) >= 0
      {% end %}
      unless ok
        LibQuickJS.JS_FreeContext(ctx) unless ctx.null?
        LibQuickJS.JS_FreeRuntime(rt)
        raise MemoryError.new("could not create a context")
      end
      {rt, ctx}
    end

    # :nodoc:
    def self.from(raw : LibQuickJS::JSContext) : Context
      opaque = LibQuickJS.JS_GetContextOpaque(raw)
      raise Error.new("context has no Radbas::TSJS::Context") if opaque.null?
      Box(Context).unbox(opaque)
    end

    # --- lifecycle -------------------------------------------------------------------

    # Binds the context to the calling fiber and runs the block within a
    # fresh budget of *timeout*.
    protected def run(timeout : Time::Span, cancel : CancelToken? = nil, &)
      raise UsageError.new("context was freed") if @freed
      raise UsageError.new("context is already running") if @running
      @fiber = Fiber.current
      LibQuickJS.JS_UpdateStackTop(@rt)
      @budget.start(timeout, cancel)
      @running = true
      begin
        yield
      ensure
        @running = false
      end
    end

    # Reports unhandled rejections, then frees the engine and everything in
    # it. Pending promise jobs are dropped without running.
    protected def free : Nil
      return if @freed
      @freed = true
      # No user JavaScript may run from here on: a getter that the reporting
      # reads is interrupted at its first poll.
      @budget.end!
      @rejections.close(@on_unhandled_rejection)
      @errors.clear
      @namespaces.each { |namespace| LibQuickJS.JS_FreeValue(@raw, namespace) }
      @namespaces.clear
      LibQuickJS.JS_FreeContext(@raw)
      LibQuickJS.JS_FreeRuntime(@rt)
    end

    private def ensure_usable! : Nil
      raise UsageError.new("context was freed: it can't be used outside Runtime#with_context") if @freed
      raise UsageError.new("context isn't running: it can't be used outside Runtime#with_context") unless @running
      raise UsageError.new("context belongs to another fiber") unless Fiber.current.same?(@fiber)
    end

    private def enter! : Nil
      ensure_usable!
      @budget.check!
      @errors.check_fatal!
    end

    # --- budget ------------------------------------------------------------------------

    # When the run's time budget ends. Host functions use it to bound their
    # own I/O. May be read from any fiber.
    def deadline : Time::Instant
      @budget.deadline || raise UsageError.new("context isn't running")
    end

    # The time left until `#deadline` (zero once it has passed). May be read
    # from any fiber.
    def remaining : Time::Span
      @budget.remaining
    end

    # Whether the run's `CancelToken` was cancelled. May be read from any
    # fiber.
    def cancelled? : Bool
      @budget.cancelled?
    end

    # Memory statistics of this run's engine heap.
    def memory_usage : MemoryUsage
      ensure_usable!
      LibQuickJS.JS_ComputeMemoryUsage(@rt, out usage)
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

    # --- modules ------------------------------------------------------------------------

    # Called with a module name (`flows/notify.ts`); returns its source, or
    # nil if there is no such module. Without a resolver, nothing can be
    # imported.
    def module_loader : ModuleResolver?
      virtual_modules.resolver
    end

    def module_loader=(resolver : ModuleResolver?)
      virtual_modules.resolver = resolver
    end

    # Sets `#module_loader` from a block.
    def module_loader(&block : String -> Source?) : Nil
      virtual_modules.resolver = block
    end

    # Allows importing the bare specifier *name* (`import x from "name"`). The
    # module loader is asked for it like for any other module name. This is
    # how a consumer offers its own virtual modules.
    def allow_module(name : String) : Nil
      virtual_modules.allow(name)
    end

    private def virtual_modules : VirtualModules
      @modules.as?(VirtualModules) || raise UsageError.new("this context has no module loader")
    end

    # --- running JavaScript -----------------------------------------------------------

    # Runs *code* and returns its completion value as JSON (`undefined`
    # becomes `nil`). A promise completion value is awaited.
    #
    # With `module: true`, *code* runs as an ES module named *filename*: it
    # may import other modules (relative to *filename*) and use top-level
    # `await`. A module has no completion value, so the result is `nil`.
    def eval(code : String, filename : String = "<eval>", *, module is_module : Bool = false) : JSON::Any
      enter!
      type = is_module ? LibQuickJS::JS_EVAL_TYPE_MODULE : LibQuickJS::JS_EVAL_TYPE_GLOBAL
      compiled = compile(code, filename, type)
      @json.take(await(check(LibQuickJS.JS_EvalFunction(@raw, compiled)))).tap { @errors.check_fatal! }
    end

    # Loads, links and evaluates the module *name* and returns its namespace.
    # Top-level `await` is awaited.
    #
    # *name* is relative to the module root (`flows/notify.ts`) or an allowed
    # bare specifier, and used as written, like an import specifier.
    def import(name : String) : Module
      enter!
      specifier = virtual_modules.root_specifier(name)
      code = "import(#{specifier.to_json})"
      compiled = compile(code, "<import>", LibQuickJS::JS_EVAL_TYPE_GLOBAL)
      namespace = await(check(LibQuickJS.JS_EvalFunction(@raw, compiled)))
      @namespaces << namespace
      @errors.check_fatal!
      Module.new(self, name, namespace)
    end

    # Calls the function exported as *export* by *mod* with JSON arguments
    # and returns its result as JSON. A returned promise is awaited.
    #
    # *args* may hold anything that serializes to JSON (`JSON::Any`, `Hash`,
    # `String`, numbers, ...).
    def call(mod : Module, export : String, args : Array = [] of JSON::Any) : JSON::Any
      enter!
      raise ArgumentError.new("module #{mod.name} belongs to another context") unless mod.context.same?(self)
      function = check(LibQuickJS.JS_GetPropertyStr(@raw, mod.namespace, export))
      call_function(function, "export '#{export}' of #{mod.name}", args)
    end

    # Calls the global function *name*.
    def call(name : String, args : Array = [] of JSON::Any) : JSON::Any
      enter!
      global = LibQuickJS.JS_GetGlobalObject(@raw)
      function = LibQuickJS.JS_GetPropertyStr(@raw, global, name)
      LibQuickJS.JS_FreeValue(@raw, global)
      call_function(check(function), name, args)
    end

    # Defines the global function *name*. JavaScript arguments arrive as JSON;
    # the block's result is converted back with `to_json` (`nil` becomes
    # `undefined`, `JSON::Any.new(nil)` becomes `null`).
    #
    # ```
    # ctx.define_function("__host_add") { |args| args[0].as_i + args[1].as_i }
    # ctx.eval("__host_add(40, 2)") # => 42
    # ```
    #
    # Raise a `HostError` to fail with a message that scripts see; any other
    # exception reaches them as `HostError: internal error`. Uncaught, both
    # surface as a `HostError`, with the original exception as `cause`.
    # `TimeoutError`, `CancelledError` and `MemoryError` (e.g. from a nested
    # `#call`) can't be caught by scripts.
    #
    # The block may block (HTTP, database): only the calling fiber waits. The
    # time budget isn't checked while it runs, so it must bound its own I/O,
    # e.g. with `#remaining`. Arguments that JSON can't represent (functions,
    # symbols) make the call throw a ConversionError in JavaScript.
    def define_function(name : String, &block : Array(JSON::Any) -> T) : Nil forall T
      enter!
      wrapped = ->(args : Array(JSON::Any)) : String? {
        result = block.call(args)
        result.nil? ? nil : result.to_json
      }
      data = [QJS.new_int32(@host_functions.add(name, wrapped))]
      function = check(LibQuickJS.JS_NewCFunctionData2(@raw, ->__tsjs_host_trampoline, name, 0, 0, 1, data.to_unsafe))
      global = LibQuickJS.JS_GetGlobalObject(@raw)
      begin
        # Takes ownership of function.
        raise @errors.take if LibQuickJS.JS_SetPropertyStr(@raw, global, name, function) < 0
      ensure
        LibQuickJS.JS_FreeValue(@raw, global)
      end
    end

    # Compiles *code* as a module without running it; raises `SyntaxError`.
    protected def compile_only(code : String, filename : String) : Nil
      enter!
      LibQuickJS.JS_FreeValue(@raw, compile(code, filename, LibQuickJS::JS_EVAL_TYPE_MODULE))
    end

    private def call_function(function : LibQuickJS::JSValue, label : String, args : Array) : JSON::Any
      argv = [] of LibQuickJS::JSValue
      begin
        unless LibQuickJS.JS_IsFunction(@raw, function)
          raise ScriptError.new("TypeError", "#{label} is not a function")
        end
        args.each { |arg| argv << @json.to_js(arg) }
        result = LibQuickJS.JS_Call(@raw, function, QJS::JS_UNDEFINED, argv.size, argv.to_unsafe)
      ensure
        argv.each { |value| LibQuickJS.JS_FreeValue(@raw, value) }
        LibQuickJS.JS_FreeValue(@raw, function)
      end
      @json.take(await(check(result))).tap { @errors.check_fatal! }
    end

    # Compiles without running. A syntax error in this source becomes a
    # `SyntaxError` with its location. Modules load their imports here.
    private def compile(code : String, filename : String, flags : Int32) : LibQuickJS::JSValue
      value = LibQuickJS.JS_Eval(@raw, code, code.bytesize, filename,
        flags | LibQuickJS::JS_EVAL_FLAG_COMPILE_ONLY)
      return value unless QJS.exception?(value)
      raise @errors.take(compiling: filename)
    end

    # Returns *value*, or raises the pending exception if it is JS_EXCEPTION.
    private def check(value : LibQuickJS::JSValue) : LibQuickJS::JSValue
      raise @errors.take if QJS.exception?(value)
      value
    end

    # Runs the job queue until *value* settles, replacing quickjs-libc's
    # `js_std_await`. Takes ownership of *value* and returns the owned result.
    # A value that isn't a promise is returned as is.
    #
    # Raises `ScriptError` for a rejection, `TimeoutError`/`CancelledError`
    # when the budget runs out, and `UnsettledPromiseError` when the promise
    # is pending and no jobs are left that could settle it.
    private def await(value : LibQuickJS::JSValue) : LibQuickJS::JSValue
      return value unless LibQuickJS.JS_IsPromise(value)
      promise = value
      begin
        loop do
          @budget.check!
          case LibQuickJS.JS_PromiseState(@raw, promise)
          when .fulfilled?
            return LibQuickJS.JS_PromiseResult(@raw, promise)
          when .rejected?
            # Awaiting it here counts as handling it.
            @rejections.forget(promise)
            reason = LibQuickJS.JS_PromiseResult(@raw, promise)
            begin
              raise @errors.to_error(reason)
            ensure
              LibQuickJS.JS_FreeValue(@raw, reason)
            end
          when .pending?
            raise UnsettledPromiseError.new unless LibQuickJS.JS_IsJobPending(@rt)
            # The engine has only this context, so a failing job's exception
            # is pending here.
            raise @errors.take if LibQuickJS.JS_ExecutePendingJob(@rt, out _) < 0
          else
            return LibQuickJS.JS_DupValue(@raw, promise)
          end
        end
      ensure
        LibQuickJS.JS_FreeValue(@raw, promise)
      end
    end

    # --- engine hooks ------------------------------------------------------------------

    # :nodoc:
    def interrupt? : Bool
      @budget.interrupt?
    end

    # :nodoc:
    def normalize_module(base : String, specifier : String) : LibC::Char*
      @budget.check!
      LibQuickJS.js_strdup(@raw, @modules.normalize(base, specifier))
    rescue ex
      @errors.throw(ex)
      Pointer(LibC::Char).null
    end

    # :nodoc:
    def load_module(name : String, attributes : LibQuickJS::JSValue) : LibQuickJS::JSModuleDef
      @budget.check!
      type = QJS.string_property?(@raw, attributes, "type") if QJS.object?(attributes)
      compile_module(name, @modules.load(name, type))
    rescue ex
      @errors.throw(ex)
      Pointer(Void).null
    end

    # :nodoc:
    def check_import_attributes(attributes : LibQuickJS::JSValue) : Int32
      @modules.check_attributes(@json.to_json_any(attributes).as_h? || {} of String => JSON::Any)
      0
    rescue ex
      @errors.throw(ex)
      -1
    end

    # Compiles a module for the loader. The engine already holds a reference
    # to the module, so the value is freed and the definition returned.
    private def compile_module(name : String, code : String) : LibQuickJS::JSModuleDef
      value = LibQuickJS.JS_Eval(@raw, code, code.bytesize, name,
        LibQuickJS::JS_EVAL_TYPE_MODULE | LibQuickJS::JS_EVAL_FLAG_COMPILE_ONLY)
      if QJS.exception?(value)
        # Keep the engine's error object, but remember the Crystal error
        # (e.g. a SyntaxError with its location) for when it ends up uncaught.
        exception = LibQuickJS.JS_GetException(@raw)
        @errors.remember(exception, @errors.describe(exception, compiling: name)) unless @errors.known?(exception)
        LibQuickJS.JS_Throw(@raw, exception)
        return Pointer(Void).null
      end
      definition = QJS.value_get_ptr(value)
      LibQuickJS.JS_FreeValue(@raw, value)
      definition
    end
  end

  # The namespace of a module loaded with `Context#import`. Valid only within
  # its context's `Runtime#with_context` block.
  class Module
    getter name : String
    protected getter context : Context
    protected getter namespace : LibQuickJS::JSValue

    protected def initialize(@context : Context, @name : String, @namespace : LibQuickJS::JSValue)
    end
  end
end

# Interrupt handler (`JSInterruptHandler`). Polled by the engine while
# JavaScript runs; a non-zero result throws an uncatchable "interrupted" error.
fun __tsjs_interrupt_handler(ctx : Radbas::TSJS::LibQuickJS::JSContext, opaque : Void*) : LibC::Int
  begin
    Box(Radbas::TSJS::Context).unbox(opaque).interrupt? ? 1 : 0
  rescue
    1
  end
end
