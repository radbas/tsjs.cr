module Radbas::TSJS
  # The time budget and cancellation of a context. Internal.
  #
  # The engine polls `#interrupt?` while JavaScript runs. Once it fires, the
  # reason sticks until the next `#start`: every later call fails the same
  # way, and JavaScript can't catch it.
  #
  # :nodoc:
  class Budget
    enum Reason
      None
      Timeout
      Cancelled
      # The run is over (teardown): nothing may run anymore.
      Ended
    end

    getter deadline : Time::Instant?
    @token : CancelToken?
    @reason = Reason::None

    def start(timeout : Time::Span, token : CancelToken? = nil) : Nil
      @deadline = Time.instant + timeout
      @token = token
      @reason = Reason::None
    end

    def end! : Nil
      @reason = Reason::Ended
    end

    def remaining : Time::Span
      deadline = @deadline || return Time::Span.zero
      span = deadline - Time.instant
      span.negative? ? Time::Span.zero : span
    end

    def cancelled? : Bool
      @reason.cancelled? || !!@token.try(&.cancelled?)
    end

    # Whether the run must stop. Must not raise: the engine calls it.
    def interrupt? : Bool
      return true unless @reason.none?
      if @token.try(&.cancelled?)
        @reason = Reason::Cancelled
      elsif (deadline = @deadline) && Time.instant >= deadline
        @reason = Reason::Timeout
      end
      !@reason.none?
    end

    # The error for the interrupt that fired, if any. Doesn't poll.
    def error : Error?
      case @reason
      in .none?      then nil
      in .timeout?   then TimeoutError.new
      in .cancelled? then CancelledError.new
      in .ended?     then CancelledError.new("the run has ended")
      end
    end

    # Raises if the run must stop.
    def check! : Nil
      return unless interrupt?
      if error = self.error
        raise error
      end
    end
  end
end
