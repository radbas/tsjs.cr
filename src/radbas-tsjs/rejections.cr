module Radbas::TSJS
  # Tracks promise rejections that have no handler, and reports those still
  # unhandled when the run ends. Internal; one per context.
  #
  # :nodoc:
  class RejectionTracker
    # Rejections beyond this many are only counted: every tracked one holds
    # host memory that the engine's limit doesn't cover.
    MAX_TRACKED = 1_000

    # promise address => {promise, reason}, both owned.
    @entries = {} of UInt64 => {LibQuickJS::JSValue, LibQuickJS::JSValue}
    @untracked = 0
    @closed = false

    def initialize(@raw : LibQuickJS::JSContext, @errors : ErrorBridge)
    end

    def track(promise : LibQuickJS::JSValue, reason : LibQuickJS::JSValue, handled : Bool) : Nil
      return if @closed
      if handled
        forget(promise)
      elsif !@entries.has_key?(promise.u)
        if @entries.size >= MAX_TRACKED
          @untracked += 1
        else
          @entries[promise.u] = {LibQuickJS.JS_DupValue(@raw, promise), LibQuickJS.JS_DupValue(@raw, reason)}
        end
      end
    end

    def forget(promise : LibQuickJS::JSValue) : Nil
      return if @closed
      if entry = @entries.delete(promise.u)
        LibQuickJS.JS_FreeValue(@raw, entry[0])
        LibQuickJS.JS_FreeValue(@raw, entry[1])
      end
    end

    # Reports every rejection still unhandled to *hook*, or logs it, then
    # frees them. Stops tracking: describing a reason may run JavaScript
    # (the caller forces the interrupt, so it can't run for long).
    def close(hook : Proc(Error, Nil)?) : Nil
      return if @closed
      @closed = true
      @entries.each_value { |(_, reason)| report(hook, @errors.describe(reason)) }
      if @untracked > 0
        Log.warn { "#{@untracked} more unhandled promise rejections weren't tracked" }
      end
      @entries.each_value do |(promise, reason)|
        LibQuickJS.JS_FreeValue(@raw, promise)
        LibQuickJS.JS_FreeValue(@raw, reason)
      end
      @entries.clear
    end

    private def report(hook : Proc(Error, Nil)?, error : Error) : Nil
      if hook
        hook.call(error)
      else
        Log.warn(exception: error) { "unhandled promise rejection: #{error.message}" }
      end
    rescue ex
      Log.error(exception: ex) { "on_unhandled_rejection hook raised" }
    end
  end
end

# Host promise rejection tracker (`JSHostPromiseRejectionTracker`).
fun __tsjs_rejection_tracker(
  ctx : Radbas::TSJS::LibQuickJS::JSContext,
  promise : Radbas::TSJS::LibQuickJS::JSValue,
  reason : Radbas::TSJS::LibQuickJS::JSValue,
  is_handled : Bool,
  opaque : Void*,
) : Nil
  begin
    Box(Radbas::TSJS::Context).unbox(opaque).rejections.track(promise, reason, is_handled)
  rescue
  end
end
