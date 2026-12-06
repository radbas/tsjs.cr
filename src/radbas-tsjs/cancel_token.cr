module Radbas::TSJS
  # Cancels runs from any fiber or thread.
  #
  # Pass a token to `Runtime#with_context`; `#cancel` then stops that run
  # with a `CancelledError` as soon as possible. One token may be given to
  # several runs (e.g. every step of one workflow) to stop them all. A token
  # stays cancelled.
  #
  # ```
  # token = Radbas::TSJS::CancelToken.new
  # spawn { sleep 1.second; token.cancel }                                # e.g. when a job lease is lost
  # runtime.with_context(cancel: token) { |ctx| ctx.eval("for (;;) {}") } # raises CancelledError
  # ```
  class CancelToken
    @cancelled = Atomic(Bool).new(false)

    def cancel : Nil
      @cancelled.set(true)
    end

    def cancelled? : Bool
      @cancelled.get
    end
  end
end
