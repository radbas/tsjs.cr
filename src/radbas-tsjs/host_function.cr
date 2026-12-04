module Radbas::TSJS
  # A Crystal block callable from JavaScript. Internal: its index in the
  # context's registry is stored in the JS function (`func_data[0]`).
  #
  # The block returns the result as JSON text, or nil for `undefined`.
  record HostFunction, name : String, block : Proc(Array(JSON::Any), String?)

  class Context
    @host_functions = [] of HostFunction
    # A timeout, cancellation or memory error raised inside a host function.
    # Thrown into JavaScript as uncatchable, and raised again in Crystal when
    # control is back, even if the engine turned it into a rejection.
    @fatal : Error?

    # Defines the global function *name*. JavaScript arguments arrive as JSON;
    # the block's result is converted back with `to_json` (`nil` becomes
    # `undefined`, `JSON::Any.new(nil)` becomes `null`).
    #
    # ```
    # ctx.define_function("__host_add") { |args| args[0].as_i + args[1].as_i }
    # ctx.eval("__host_add(40, 2)") # => 42
    # ```
    #
    # An exception in the block becomes a JavaScript `Error` named HostError
    # that scripts can catch; uncaught, it surfaces as a `ScriptError` with
    # the original exception as `cause`. `TimeoutError`, `CancelledError` and
    # `MemoryError` (e.g. from a nested `#call`) can't be caught by scripts.
    #
    # The block may block (HTTP, database): only the calling fiber waits. The
    # time budget isn't checked while it runs, so it must bound its own I/O.
    # Arguments that JSON can't represent (functions, symbols) make the call
    # throw a ConversionError in JavaScript.
    def define_function(name : String, &block : Array(JSON::Any) -> T) : Nil forall T
      enter!
      wrapped = ->(args : Array(JSON::Any)) : String? {
        result = block.call(args)
        result.nil? ? nil : result.to_json
      }
      id = @host_functions.size
      @host_functions << HostFunction.new(name, wrapped)

      data = [QJS.new_int32(id)]
      function = check(LibQuickJS.JS_NewCFunctionData2(@raw, ->__tsjs_host_trampoline, name, 0, 0, 1, data.to_unsafe))
      global = LibQuickJS.JS_GetGlobalObject(@raw)
      begin
        # Takes ownership of function.
        raise take_exception if LibQuickJS.JS_SetPropertyStr(@raw, global, name, function) < 0
      ensure
        LibQuickJS.JS_FreeValue(@raw, global)
      end
    end

    # Runs host function *id* for the trampoline. Never raises: every Crystal
    # exception becomes a JavaScript exception (JS_EXCEPTION is returned).
    #
    # :nodoc:
    def call_host(id : Int32, argc : Int32, argv : LibQuickJS::JSValue*) : LibQuickJS::JSValue
      return throw_error(CancelledError.new("the run has ended"), uncatchable: true) if @closing
      function = @host_functions[id]
      args = Array(JSON::Any).new(argc) { |i| to_json_any(argv[i]) }
      if json = function.block.call(args)
        check(LibQuickJS.JS_ParseJSON(@raw, json, json.bytesize, "<host>"))
      else
        QJS::JS_UNDEFINED
      end
    rescue ex : TimeoutError | CancelledError | MemoryError
      @fatal ||= ex
      throw_error(ex, uncatchable: true)
    rescue ex
      throw_error(ex)
    end

    # Raises a fatal error from a host function, if there was one.
    private def check_fatal! : Nil
      if error = @fatal
        raise error
      end
    end
  end
end

# The one C entry point of all host functions (`JSCFunctionData`). The host
# function's registry index is `func_data[0]`. No Crystal exception may unwind
# through the engine's frames.
fun __tsjs_host_trampoline(ctx : Radbas::TSJS::LibQuickJS::JSContext, this_val : Radbas::TSJS::LibQuickJS::JSValue, argc : LibC::Int,
                           argv : Radbas::TSJS::LibQuickJS::JSValue*, magic : LibC::Int,
                           func_data : Radbas::TSJS::LibQuickJS::JSValue*) : Radbas::TSJS::LibQuickJS::JSValue
  begin
    Radbas::TSJS::Context.from(ctx).call_host(Radbas::TSJS::QJS.value_get_int(func_data[0]), argc, argv)
  rescue
    Radbas::TSJS::LibQuickJS.JS_Throw(ctx, Radbas::TSJS::LibQuickJS.JS_NewError(ctx))
  end
end
