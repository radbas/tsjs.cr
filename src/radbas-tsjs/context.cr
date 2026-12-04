require "log"

module Radbas::TSJS
  # One QuickJS `JSContext`: a fresh global scope and module cache per run.
  #
  # Contexts only exist inside `Runtime#with_context`, which frees them when
  # the block ends. Don't keep a reference to one beyond the block.
  class Context
    # The engine's built-in objects that every context gets.
    #
    # BaseObjects already includes BigInt, and RegExp includes the RegExp
    # compiler. Eval is needed by `JS_Eval`. Left out: WeakRef and
    # FinalizationRegistry (behaviour depends on the GC), Performance,
    # DOMException and atob/btoa.
    INTRINSICS = %w[BaseObjects Date Eval RegExp JSON Proxy MapSet TypedArrays Promise]

    alias ModuleResolver = String -> Source?

    getter runtime : Runtime

    # Called with a module name (`flows/notify.ts`); returns its source, or
    # nil if there is no such module. Without a resolver, nothing can be
    # imported.
    property module_loader : ModuleResolver?

    # :nodoc:
    getter raw : LibQuickJS::JSContext

    @allowed_modules = Set(String).new
    @sources = {} of String => Source
    @namespaces = [] of LibQuickJS::JSValue
    # Rejected promises without a handler yet: promise address => {promise, reason}.
    @rejections = {} of UInt64 => {LibQuickJS::JSValue, LibQuickJS::JSValue}
    # JS error objects thrown for Crystal errors: object address => {object, error}.
    # Maps the object back to the original error if it ends up uncaught.
    @thrown = {} of UInt64 => {LibQuickJS::JSValue, Error}
    @closing = false
    @freed = false

    protected def initialize(@runtime : Runtime)
      @raw = LibQuickJS.JS_NewContextRaw(runtime.raw)
      raise MemoryError.new("could not create a context") if @raw.null?
      {% for name in INTRINSICS %}
        if LibQuickJS.JS_AddIntrinsic{{ name.id }}(@raw) < 0
          LibQuickJS.JS_FreeContext(@raw)
          raise MemoryError.new("could not create a context")
        end
      {% end %}
      LibQuickJS.JS_SetContextOpaque(@raw, Box.box(self))
    end

    # :nodoc:
    def self.from(raw : LibQuickJS::JSContext) : Context
      opaque = LibQuickJS.JS_GetContextOpaque(raw)
      raise Error.new("context has no Radbas::TSJS::Context") if opaque.null?
      Box(Context).unbox(opaque)
    end

    # Sets `#module_loader` from a block.
    def module_loader(&block : String -> Source?) : Nil
      @module_loader = block
    end

    # Allows importing the bare specifier *name* (`import x from "name"`). The
    # module loader is asked for it like for any other module name. This is
    # how a consumer offers its own virtual modules.
    def allow_module(name : String) : Nil
      raise ArgumentError.new("not a bare specifier: #{name}") if ModuleLoader.relative?(name)
      @allowed_modules << name
    end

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
      take_json(await(check(LibQuickJS.JS_EvalFunction(@raw, compiled)))).tap { check_fatal! }
    end

    # Loads, links and evaluates the module *name* and returns its namespace.
    # Top-level `await` is awaited.
    #
    # *name* is relative to the module root (`flows/notify.ts`) or an allowed
    # bare specifier, and used as written, like an import specifier.
    def import(name : String) : Module
      enter!
      specifier = root_specifier(name)
      code = "import(#{specifier.to_json})"
      compiled = compile(code, "<import>", LibQuickJS::JS_EVAL_TYPE_GLOBAL)
      namespace = await(check(LibQuickJS.JS_EvalFunction(@raw, compiled)))
      @namespaces << namespace
      check_fatal!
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

    private def call_function(function : LibQuickJS::JSValue, label : String, args : Array) : JSON::Any
      argv = [] of LibQuickJS::JSValue
      begin
        unless LibQuickJS.JS_IsFunction(@raw, function)
          raise ScriptError.new("TypeError", "#{label} is not a function")
        end
        args.each { |arg| argv << to_js(arg) }
        result = LibQuickJS.JS_Call(@raw, function, QJS::JS_UNDEFINED, argv.size, argv.to_unsafe)
      ensure
        argv.each { |value| LibQuickJS.JS_FreeValue(@raw, value) }
        LibQuickJS.JS_FreeValue(@raw, function)
      end
      take_json(await(check(result))).tap { check_fatal! }
    end

    private def root_specifier(name : String) : String
      if ModuleLoader.relative?(name) || @allowed_modules.includes?(name) ||
         name.starts_with?('/') || name.includes?(':')
        name
      else
        "./#{name}"
      end
    end

    # --- lifecycle -------------------------------------------------------------------

    # Frees the context and every value it still owns. Called by
    # `Runtime#with_context`.
    protected def free : Nil
      return if @freed
      report_unhandled_rejections
      @closing = true
      # Promise jobs are queued per runtime; left in the queue they would run
      # in the next context's await loop.
      @runtime.discard_jobs
      @rejections.each_value do |(promise, reason)|
        LibQuickJS.JS_FreeValue(@raw, promise)
        LibQuickJS.JS_FreeValue(@raw, reason)
      end
      @rejections.clear
      @thrown.each_value { |(object, _)| LibQuickJS.JS_FreeValue(@raw, object) }
      @thrown.clear
      @namespaces.each { |namespace| LibQuickJS.JS_FreeValue(@raw, namespace) }
      @namespaces.clear
      @freed = true
      LibQuickJS.JS_FreeContext(@raw)
    end

    private def enter! : Nil
      raise BusyError.new("context was freed: it can't be used outside Runtime#with_context") if @freed || @closing
      @runtime.check_budget!
      check_fatal!
    end

    # --- running JavaScript -----------------------------------------------------------

    # Compiles without running. A syntax error in this source becomes a
    # `SyntaxError` with its location. Modules resolve their imports here.
    private def compile(code : String, filename : String, flags : Int32) : LibQuickJS::JSValue
      value = LibQuickJS.JS_Eval(@raw, code, code.bytesize, filename,
        flags | LibQuickJS::JS_EVAL_FLAG_COMPILE_ONLY)
      return value unless QJS.exception?(value)
      raise take_exception(compiling: filename)
    end

    # Returns *value*, or raises the pending exception if it is JS_EXCEPTION.
    private def check(value : LibQuickJS::JSValue) : LibQuickJS::JSValue
      raise take_exception if QJS.exception?(value)
      value
    end

    # Runs the job queue until *value* settles, replacing quickjs-libc's
    # `js_std_await`. Takes ownership of *value* and returns the owned result.
    # A value that isn't a promise is returned as is.
    #
    # Raises `ScriptError` for a rejection, `TimeoutError`/`CancelledError`
    # when the budget runs out, and `UnsettledPromiseError` when the promise
    # is pending and no jobs are left that could settle it.
    protected def await(value : LibQuickJS::JSValue) : LibQuickJS::JSValue
      return value unless LibQuickJS.JS_IsPromise(value)
      promise = value
      begin
        loop do
          @runtime.check_budget!
          case LibQuickJS.JS_PromiseState(@raw, promise)
          when .fulfilled?
            return LibQuickJS.JS_PromiseResult(@raw, promise)
          when .rejected?
            # Awaiting it here counts as handling it.
            forget_rejection(promise)
            reason = LibQuickJS.JS_PromiseResult(@raw, promise)
            begin
              raise exception_to_error(reason)
            ensure
              LibQuickJS.JS_FreeValue(@raw, reason)
            end
          when .pending?
            raise UnsettledPromiseError.new unless LibQuickJS.JS_IsJobPending(@runtime.raw)
            if LibQuickJS.JS_ExecutePendingJob(@runtime.raw, out job_context) < 0
              raise Context.from(job_context).take_exception
            end
          else
            return LibQuickJS.JS_DupValue(@raw, promise)
          end
        end
      ensure
        LibQuickJS.JS_FreeValue(@raw, promise)
      end
    end

    # --- JSON conversion ----------------------------------------------------------------

    # Converts *value* to JSON and frees it.
    protected def take_json(value : LibQuickJS::JSValue) : JSON::Any
      to_json_any(value)
    ensure
      LibQuickJS.JS_FreeValue(@raw, value)
    end

    # Converts a JavaScript value to JSON. Doesn't take ownership.
    #
    # `undefined` becomes `nil`. Functions, symbols, BigInt values and cycles
    # raise `ConversionError`. Inside objects and arrays, the rules of
    # `JSON.stringify` apply (functions are dropped, NaN becomes null).
    protected def to_json_any(value : LibQuickJS::JSValue) : JSON::Any
      return JSON::Any.new(nil) if QJS.undefined?(value)
      raise ConversionError.new("a function can't be converted to JSON") if LibQuickJS.JS_IsFunction(@raw, value)
      raise ConversionError.new("a symbol can't be converted to JSON") if QJS.symbol?(value)
      raise ConversionError.new("a BigInt can't be converted to JSON") if QJS.big_int?(value)

      json = LibQuickJS.JS_JSONStringify(@raw, value, QJS::JS_UNDEFINED, QJS::JS_UNDEFINED)
      if QJS.exception?(json)
        error = take_exception
        raise error unless error.is_a?(ScriptError)
        raise ConversionError.new(error.js_message, cause: error)
      end
      begin
        return JSON::Any.new(nil) if QJS.undefined?(json)
        text = to_crystal_string(json) || raise take_exception
        JSONReader.parse(text)
      rescue ex : JSON::ParseException
        raise ConversionError.new("value can't be converted to JSON: #{ex.message}", cause: ex)
      ensure
        LibQuickJS.JS_FreeValue(@raw, json)
      end
    end

    # Converts a JSON-serializable Crystal value (`JSON::Any`, `Hash`,
    # `Array`, `String`, numbers, `Bool`, `nil`, ...) to an owned JavaScript
    # value.
    protected def to_js(value) : LibQuickJS::JSValue
      json = value.to_json
      check(LibQuickJS.JS_ParseJSON(@raw, json, json.bytesize, "<json>"))
    end

    # `String(value)`; nil if that throws (the exception is cleared).
    protected def to_crystal_string(value : LibQuickJS::JSValue) : String?
      len = uninitialized LibC::SizeT
      ptr = QJS.to_cstring_len(@raw, pointerof(len), value)
      if ptr.null?
        clear_exception
        return
      end
      String.new(ptr, len).tap { LibQuickJS.JS_FreeCString(@raw, ptr) }
    end

    # --- modules (called by the engine's module hooks) -------------------------------------

    # :nodoc:
    def normalize_module(base : String, specifier : String) : LibC::Char*
      raise BusyError.new("context is closing") if @closing
      name = @permissive_imports ? specifier : resolve_module(base, specifier)
      LibQuickJS.js_strdup(@raw, name)
    rescue ex
      throw_error(ex)
      Pointer(LibC::Char).null
    end

    # :nodoc:
    def load_module(name : String, attributes : LibQuickJS::JSValue) : LibQuickJS::JSModuleDef
      raise BusyError.new("context is closing") if @closing
      return compile_module(name, "") if @permissive_imports
      source = @sources[name]? || resolve_source(name) || raise ModuleNotFoundError.new(name)
      if import_type(attributes) == "json" && !source.kind.json?
        raise ScriptError.new("TypeError", "#{name} isn't a JSON module but was imported with type: \"json\"")
      end
      compile_module(name, module_code(name, source))
    rescue ex
      throw_error(ex)
      Pointer(Void).null
    end

    # :nodoc:
    def check_import_attributes(attributes : LibQuickJS::JSValue) : Int32
      attrs = to_json_any(attributes).as_h? || {} of String => JSON::Any
      return 0 if attrs.empty? || attrs == {"type" => JSON::Any.new("json")}
      raise ScriptError.new("TypeError", "unsupported import attributes #{attrs.to_json}: only { type: \"json\" } is supported")
    rescue ex
      throw_error(ex)
      -1
    end

    private def resolve_module(base : String, specifier : String) : String
      name = ModuleLoader.resolve(base, specifier, @allowed_modules)
      return name if @sources.has_key?(name)
      if source = resolve_source(name)
        @sources[name] = source
        return name
      end
      if ModuleLoader.relative?(specifier) && File.extname(name).empty?
        raise ModuleNotFoundError.new(specifier, "module not found: #{specifier} (relative specifiers need the file extension, e.g. #{specifier}.ts)")
      end
      raise ModuleNotFoundError.new(specifier)
    end

    private def resolve_source(name : String) : Source?
      resolver = @module_loader
      raise ModuleNotFoundError.new(name, "no module loader is set, so #{name} can't be imported") unless resolver
      resolver.call(name)
    end

    private def import_type(attributes : LibQuickJS::JSValue) : String?
      string_property(attributes, "type") if QJS.object?(attributes)
    end

    private def module_code(name : String, source : Source) : String
      case source.kind
      in .javascript?
        source.code
      in .typescript?
        Radbas::TSJS.transform_cached(source.code, filename: name)
      in .json?
        begin
          JSONReader.parse(source.code)
        rescue ex : JSON::ParseException
          raise SyntaxError.new(ex.message.to_s.sub(/ at line \d+, column \d+$/, ""), name, ex.line_number, ex.column_number)
        end
        # JSON.parse at runtime, not a literal: `{"__proto__": …}` must stay
        # an own property.
        "export default JSON.parse(#{source.code.to_json});\n"
      end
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
        remember_thrown(exception, exception_to_error(exception, compiling: name)) unless thrown?(exception)
        LibQuickJS.JS_Throw(@raw, exception)
        return Pointer(Void).null
      end
      definition = QJS.value_get_ptr(value)
      LibQuickJS.JS_FreeValue(@raw, value)
      definition
    end

    # --- unhandled rejections ---------------------------------------------------------------

    # :nodoc:
    def track_rejection(promise : LibQuickJS::JSValue, reason : LibQuickJS::JSValue, handled : Bool) : Nil
      return if @closing
      if handled
        forget_rejection(promise)
      else
        key = promise.u
        return if @rejections.has_key?(key)
        @rejections[key] = {LibQuickJS.JS_DupValue(@raw, promise), LibQuickJS.JS_DupValue(@raw, reason)}
      end
    end

    private def forget_rejection(promise : LibQuickJS::JSValue) : Nil
      if entry = @rejections.delete(promise.u)
        LibQuickJS.JS_FreeValue(@raw, entry[0])
        LibQuickJS.JS_FreeValue(@raw, entry[1])
      end
    end

    private def report_unhandled_rejections : Nil
      @rejections.each_value do |(_, reason)|
        @runtime.report_unhandled_rejection(exception_to_error(reason))
      end
    end

    # --- errors ------------------------------------------------------------------------------

    # Throws *ex* into JavaScript as an `Error` object and returns
    # JS_EXCEPTION. If the object ends up uncaught, `#exception_to_error`
    # maps it back to *ex* (non-TSJS exceptions become a `ScriptError` named
    # HostError, with *ex* as cause).
    #
    # With *uncatchable*, JavaScript `catch` and `finally` can't stop it
    # (used for timeouts and memory errors from nested calls).
    protected def throw_error(ex : Exception, uncatchable : Bool = false) : LibQuickJS::JSValue
      error = ex.is_a?(Error) ? ex : ScriptError.new("HostError", ex.message || ex.class.name, cause: ex)
      name, message = case error
                      when ScriptError then {error.name.presence || "Error", error.js_message}
                      else                  {error.class.name.split("::").last, error.message || ""}
                      end
      object = LibQuickJS.JS_NewError(@raw)
      return object if QJS.exception?(object)
      LibQuickJS.JS_SetPropertyStr(@raw, object, "name", QJS.new_string(@raw, name))
      LibQuickJS.JS_SetPropertyStr(@raw, object, "message", QJS.new_string(@raw, message))
      remember_thrown(object, error)
      LibQuickJS.JS_SetUncatchableError(@raw, object) if uncatchable
      LibQuickJS.JS_Throw(@raw, object)
    end

    private def remember_thrown(object : LibQuickJS::JSValue, error : Error) : Nil
      return unless QJS.object?(object)
      @thrown[object.u] ||= {LibQuickJS.JS_DupValue(@raw, object), error}
    end

    private def thrown?(object : LibQuickJS::JSValue) : Bool
      QJS.object?(object) && @thrown.has_key?(object.u)
    end

    # Takes the pending exception and returns the matching Crystal error.
    # With *compiling*, a JavaScript SyntaxError becomes a `Radbas::TSJS::SyntaxError`
    # located in that file.
    protected def take_exception(compiling : String? = nil) : Error
      exception = LibQuickJS.JS_GetException(@raw)
      begin
        exception_to_error(exception, compiling)
      ensure
        LibQuickJS.JS_FreeValue(@raw, exception)
      end
    end

    # Maps a thrown JavaScript value to a Crystal error. Doesn't take
    # ownership.
    protected def exception_to_error(exception : LibQuickJS::JSValue, compiling : String? = nil) : Error
      if error = @runtime.interrupt_error || @fatal
        return error
      end
      if QJS.object?(exception) && (entry = @thrown[exception.u]?)
        return entry[1]
      end
      # The engine throws null when it runs out of memory while building the
      # out-of-memory error.
      return MemoryError.new if QJS.null?(exception) || QJS.uninitialized?(exception)

      unless LibQuickJS.JS_IsError(exception)
        return ScriptError.new("", to_crystal_string(exception) || "uncaught exception")
      end
      error_object_to_error(exception, compiling)
    end

    private def error_object_to_error(exception : LibQuickJS::JSValue, compiling : String?) : Error
      name = string_property(exception, "name") || "Error"
      message = string_property(exception, "message") || ""
      stack = string_property(exception, "stack")

      if name == "InternalError" && message == "out of memory"
        MemoryError.new
      elsif name == "RangeError" && message == "Maximum call stack size exceeded"
        StackOverflowError.new(stack: stack)
      elsif compiling && name == "SyntaxError"
        syntax_error(message, stack, compiling)
      else
        ScriptError.new(name, message, stack)
      end
    end

    # The engine puts a syntax error's location only in its stack:
    # "    at file.ts:2:5".
    private def syntax_error(message : String, stack : String?, filename : String) : SyntaxError
      if stack && (match = stack.match(/at (.*):(\d+):(\d+)/))
        SyntaxError.new(message, match[1], match[2].to_i, match[3].to_i)
      else
        SyntaxError.new(message, filename)
      end
    end

    # `String(obj[name])`; nil if missing or if reading it throws.
    private def string_property(object : LibQuickJS::JSValue, name : String) : String?
      value = LibQuickJS.JS_GetPropertyStr(@raw, object, name)
      if QJS.exception?(value)
        clear_exception
        return
      end
      begin
        QJS.undefined?(value) ? nil : to_crystal_string(value)
      ensure
        LibQuickJS.JS_FreeValue(@raw, value)
      end
    end

    private def clear_exception : Nil
      LibQuickJS.JS_FreeValue(@raw, LibQuickJS.JS_GetException(@raw))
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

# Host promise rejection tracker (`JSHostPromiseRejectionTracker`).
fun __tsjs_rejection_tracker(ctx : Radbas::TSJS::LibQuickJS::JSContext, promise : Radbas::TSJS::LibQuickJS::JSValue, reason : Radbas::TSJS::LibQuickJS::JSValue, is_handled : Bool, opaque : Void*) : Nil
  begin
    Radbas::TSJS::Context.from(ctx).track_rejection(promise, reason, is_handled)
  rescue
  end
end
