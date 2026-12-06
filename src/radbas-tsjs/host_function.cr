module Radbas::TSJS
  # A Crystal block callable from JavaScript. It returns the result as JSON
  # text, or nil for `undefined`.
  #
  # :nodoc:
  record HostFunction, name : String, block : Proc(Array(JSON::Any), String?)

  # The host functions of a context. Internal. A function's index here is
  # stored in its JS function object (`func_data[0]`).
  #
  # :nodoc:
  class HostFunctions
    @functions = [] of HostFunction

    def initialize(@budget : Budget, @errors : ErrorBridge, @json : JSONBridge)
    end

    # Registers *block* and returns its index.
    def add(name : String, block : Proc(Array(JSON::Any), String?)) : Int32
      @functions << HostFunction.new(name, block)
      @functions.size - 1
    end

    # Runs function *id* for the trampoline. Never raises: every Crystal
    # exception becomes a JavaScript exception (JS_EXCEPTION is returned).
    # Refuses to run once the budget is spent, the run is cancelled or over.
    def call(id : Int32, argc : Int32, argv : LibQuickJS::JSValue*) : LibQuickJS::JSValue
      @budget.check!
      function = @functions[id]
      args = Array(JSON::Any).new(argc) { |i| @json.to_json_any(argv[i]) }
      if json = function.block.call(args)
        @json.parse(json, "<host>")
      else
        QJS::JS_UNDEFINED
      end
    rescue ex
      @errors.throw(ex)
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
    Radbas::TSJS::Context.from(ctx).host_functions.call(Radbas::TSJS::QJS.value_get_int(func_data[0]), argc, argv)
  rescue
    Radbas::TSJS::LibQuickJS.JS_Throw(ctx, Radbas::TSJS::LibQuickJS.JS_NewError(ctx))
  end
end
