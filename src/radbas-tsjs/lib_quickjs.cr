{% if flag?(:tsjs_debug) %}
  {% unless file_exists?("#{__DIR__}/../../ext/libquickjs-debug.a") %}
    {% raise "radbas-tsjs: ext/libquickjs-debug.a is missing. Build it with `make -C ext debug`." %}
  {% end %}
{% else %}
  {% unless file_exists?("#{__DIR__}/../../ext/libquickjs.a") %}
    {% raise "radbas-tsjs: ext/libquickjs.a is missing. Build it with `make -C lib/radbas-tsjs/ext` (or `make -C ext` inside tsjs.cr)." %}
  {% end %}
{% end %}

module Radbas::TSJS
  # Raw bindings for the vendored QuickJS-ng engine core
  # (vendor/quickjs/quickjs.h, version in vendor/quickjs/VERSION).
  #
  # Only the exported API that the wrappers use is bound. The header's
  # `static inline` helpers (value constructors, tag checks) are ported to
  # Crystal in lib_quickjs/value.cr. Ownership rules are documented on the
  # wrappers, not here.
  #
  # The variadic `JS_Throw*Error(ctx, fmt, ...)` functions are deliberately not
  # bound: passing user text as `fmt` would be a format string injection. Errors
  # are thrown by building the error object (`JS_NewError` + properties +
  # `JS_Throw`).
  #
  # `-Dtsjs_debug` links ext/libquickjs-debug.a, the build with assertions on.
  {% if flag?(:tsjs_debug) %}
    @[Link(ldflags: "#{__DIR__}/../../ext/libquickjs-debug.a -lm")]
  {% else %}
    @[Link(ldflags: "#{__DIR__}/../../ext/libquickjs.a -lm")]
  {% end %}
  lib LibQuickJS
    # --- opaque handles --------------------------------------------------------

    type JSRuntime = Void*
    type JSContext = Void*
    alias JSModuleDef = Void*

    alias JSAtom = UInt32

    # --- values ------------------------------------------------------------------

    # `struct { union { uint64; double; void*; int32 } u; int64_t tag; }` on
    # 64-bit targets (no NaN boxing).
    #
    # Declared as two 64-bit integers, not as a Crystal union: the C union holds
    # a pointer, so x86_64 SysV classifies the struct as INTEGER/INTEGER, the
    # same as two `UInt64`. On aarch64 it is a non-HFA 16-byte composite passed
    # in two registers either way. Doubles are bit-cast from `u`, int32 is its
    # low 32 bits (`JS_MKVAL` zero-extends it to all 64). spec/abi_spec.cr
    # checks this against the engine.
    struct JSValue
      u : UInt64
      tag : Int64
    end

    # --- eval flags --------------------------------------------------------------

    JS_EVAL_TYPE_GLOBAL            = 0
    JS_EVAL_TYPE_MODULE            = 1
    JS_EVAL_FLAG_STRICT            = 1 << 3
    JS_EVAL_FLAG_COMPILE_ONLY      = 1 << 5
    JS_EVAL_FLAG_BACKTRACE_BARRIER = 1 << 6

    # --- promises ----------------------------------------------------------------

    enum JSPromiseStateEnum
      NotAPromise = -1
      Pending     =  0
      Fulfilled
      Rejected
    end

    # --- memory usage ------------------------------------------------------------

    struct JSMemoryUsage
      malloc_size : Int64
      malloc_limit : Int64
      memory_used_size : Int64
      malloc_count : Int64
      memory_used_count : Int64
      atom_count : Int64
      atom_size : Int64
      str_count : Int64
      str_size : Int64
      obj_count : Int64
      obj_size : Int64
      prop_count : Int64
      prop_size : Int64
      shape_count : Int64
      shape_size : Int64
      js_func_count : Int64
      js_func_size : Int64
      js_func_code_size : Int64
      js_func_pc2line_count : Int64
      js_func_pc2line_size : Int64
      c_func_count : Int64
      array_count : Int64
      fast_array_count : Int64
      fast_array_elements : Int64
      binary_object_count : Int64
      binary_object_size : Int64
    end

    # --- callbacks -----------------------------------------------------------------

    alias JSInterruptHandler = JSContext, Void* -> LibC::Int
    alias JSHostPromiseRejectionTracker = JSContext, JSValue, JSValue, Bool, Void* -> Void
    alias JSModuleNormalizeFunc = JSContext, LibC::Char*, LibC::Char*, Void* -> LibC::Char*
    alias JSModuleLoaderFunc2 = JSContext, LibC::Char*, Void*, JSValue -> JSModuleDef
    alias JSModuleCheckSupportedImportAttributes = JSContext, Void*, JSValue -> LibC::Int
    alias JSCFunctionData = JSContext, JSValue, LibC::Int, JSValue*, LibC::Int, JSValue* -> JSValue

    # --- runtime -------------------------------------------------------------------

    fun JS_GetVersion : LibC::Char*

    fun JS_NewRuntime : JSRuntime
    fun JS_FreeRuntime(rt : JSRuntime) : Void
    fun JS_SetMemoryLimit(rt : JSRuntime, limit : LibC::SizeT) : Void
    fun JS_SetMaxStackSize(rt : JSRuntime, stack_size : LibC::SizeT) : Void
    fun JS_UpdateStackTop(rt : JSRuntime) : Void
    fun JS_GetRuntimeOpaque(rt : JSRuntime) : Void*
    fun JS_SetRuntimeOpaque(rt : JSRuntime, opaque : Void*) : Void
    fun JS_RunGC(rt : JSRuntime) : Void
    fun JS_ComputeMemoryUsage(rt : JSRuntime, s : JSMemoryUsage*) : Void
    fun JS_SetInterruptHandler(rt : JSRuntime, cb : JSInterruptHandler, opaque : Void*) : Void
    fun JS_SetHostPromiseRejectionTracker(rt : JSRuntime, cb : JSHostPromiseRejectionTracker, opaque : Void*) : Void
    fun JS_SetModuleLoaderFunc2(rt : JSRuntime, module_normalize : JSModuleNormalizeFunc,
                                module_loader : JSModuleLoaderFunc2,
                                module_check_attrs : JSModuleCheckSupportedImportAttributes,
                                opaque : Void*) : Void

    # --- jobs ------------------------------------------------------------------------

    fun JS_IsJobPending(rt : JSRuntime) : Bool
    fun JS_ExecutePendingJob(rt : JSRuntime, pctx : JSContext*) : LibC::Int

    # --- context ---------------------------------------------------------------------

    fun JS_NewContextRaw(rt : JSRuntime) : JSContext
    fun JS_FreeContext(ctx : JSContext) : Void
    fun JS_GetRuntime(ctx : JSContext) : JSRuntime
    fun JS_GetContextOpaque(ctx : JSContext) : Void*
    fun JS_SetContextOpaque(ctx : JSContext, opaque : Void*) : Void

    fun JS_AddIntrinsicBaseObjects(ctx : JSContext) : LibC::Int
    fun JS_AddIntrinsicDate(ctx : JSContext) : LibC::Int
    fun JS_AddIntrinsicEval(ctx : JSContext) : LibC::Int
    fun JS_AddIntrinsicRegExp(ctx : JSContext) : LibC::Int
    fun JS_AddIntrinsicJSON(ctx : JSContext) : LibC::Int
    fun JS_AddIntrinsicProxy(ctx : JSContext) : LibC::Int
    fun JS_AddIntrinsicMapSet(ctx : JSContext) : LibC::Int
    fun JS_AddIntrinsicTypedArrays(ctx : JSContext) : LibC::Int
    fun JS_AddIntrinsicPromise(ctx : JSContext) : LibC::Int

    # --- values ------------------------------------------------------------------------

    fun JS_FreeValue(ctx : JSContext, v : JSValue) : Void
    fun JS_DupValue(ctx : JSContext, v : JSValue) : JSValue

    fun JS_NewStringLen(ctx : JSContext, str : LibC::Char*, len : LibC::SizeT) : JSValue
    fun JS_ToCStringLen2(ctx : JSContext, plen : LibC::SizeT*, val : JSValue, cesu8 : Bool) : LibC::Char*
    fun JS_FreeCString(ctx : JSContext, ptr : LibC::Char*) : Void
    fun js_strdup(ctx : JSContext, str : LibC::Char*) : LibC::Char*

    fun JS_NewObject(ctx : JSContext) : JSValue
    fun JS_GetGlobalObject(ctx : JSContext) : JSValue
    fun JS_GetPropertyStr(ctx : JSContext, this_obj : JSValue, prop : LibC::Char*) : JSValue
    fun JS_SetPropertyStr(ctx : JSContext, this_obj : JSValue, prop : LibC::Char*, val : JSValue) : LibC::Int

    fun JS_IsFunction(ctx : JSContext, val : JSValue) : Bool
    fun JS_IsError(val : JSValue) : Bool
    fun JS_IsPromise(val : JSValue) : Bool

    fun JS_ParseJSON(ctx : JSContext, buf : LibC::Char*, buf_len : LibC::SizeT, filename : LibC::Char*) : JSValue
    fun JS_JSONStringify(ctx : JSContext, obj : JSValue, replacer : JSValue, space0 : JSValue) : JSValue

    # --- exceptions ----------------------------------------------------------------------

    fun JS_Throw(ctx : JSContext, obj : JSValue) : JSValue
    fun JS_GetException(ctx : JSContext) : JSValue
    fun JS_HasException(ctx : JSContext) : Bool
    fun JS_NewError(ctx : JSContext) : JSValue
    fun JS_SetUncatchableError(ctx : JSContext, val : JSValue) : Void
    fun JS_IsUncatchableError(val : JSValue) : Bool

    # --- eval, call, modules -------------------------------------------------------------

    # *input* must be NUL-terminated (`input[input_len] == '\0'`).
    fun JS_Eval(ctx : JSContext, input : LibC::Char*, input_len : LibC::SizeT,
                filename : LibC::Char*, eval_flags : LibC::Int) : JSValue
    # Takes ownership of *fun_obj*.
    fun JS_EvalFunction(ctx : JSContext, fun_obj : JSValue) : JSValue
    fun JS_ResolveModule(ctx : JSContext, obj : JSValue) : LibC::Int
    fun JS_GetModuleNamespace(ctx : JSContext, m : JSModuleDef) : JSValue
    fun JS_Call(ctx : JSContext, func_obj : JSValue, this_obj : JSValue,
                argc : LibC::Int, argv : JSValue*) : JSValue

    fun JS_PromiseState(ctx : JSContext, promise : JSValue) : JSPromiseStateEnum
    fun JS_PromiseResult(ctx : JSContext, promise : JSValue) : JSValue

    # --- C functions -----------------------------------------------------------------------

    fun JS_NewCFunctionData2(ctx : JSContext, func : JSCFunctionData, name : LibC::Char*,
                             length : LibC::Int, magic : LibC::Int, data_len : LibC::Int,
                             data : JSValue*) : JSValue
  end
end
