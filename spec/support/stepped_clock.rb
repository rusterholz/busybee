# frozen_string_literal: true

# A monotonic time source for Runner::TeardownClock.new(now:) that moves only
# when a spec advances it, from any thread: code "takes" exactly the seconds its
# spec says, however slow or loaded the machine running it.
class SteppedClock
  def initialize
    @lock = Mutex.new
    @seconds = 0.0
  end

  def call = @lock.synchronize { @seconds }
  def advance(seconds) = @lock.synchronize { @seconds += seconds }
end
