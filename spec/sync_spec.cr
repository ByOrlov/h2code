require "spec"
require "../src/sync"

describe H2code::Sync do
  describe ".channel" do
    it "creates a buffered channel that accepts a send without any receiver" do
      ch = H2code::Sync.channel(Int32, 1)
      ch.send(42) # would block forever if unbuffered
      ch.receive.should eq 42
    end
  end

  describe H2code::Sync::Slot do
    it "hands the value to a waiter that arrives after deliver" do
      slot = H2code::Sync::Slot(Int32).new
      slot.deliver(7)
      slot.wait.should eq 7
    end

    it "hands the value to a waiter that was already parked" do
      slot = H2code::Sync::Slot(Int32).new
      result = H2code::Sync.channel(Int32?, 1)
      spawn { result.send(slot.wait) }
      sleep 10.milliseconds # let the waiter park
      slot.deliver(3)
      result.receive.should eq 3
    end

    it "returns the value to exactly one waiter, nil to later ones" do
      slot = H2code::Sync::Slot(Int32).new
      slot.deliver(7)
      slot.wait.should eq 7
      slot.wait.should be_nil # closed and drained — a legal "already finished"
    end

    # The resident-crash class (src/remote/resident.cr#run): close while a
    # receiver is parked must be a legal exit, never Channel::ClosedError.
    it "close wakes a parked waiter with nil instead of raising" do
      slot = H2code::Sync::Slot(Nil).new
      spawn { sleep 10.milliseconds; slot.close }
      slot.wait.should be_nil
    end

    it "wait with timeout returns nil on an open empty slot" do
      slot = H2code::Sync::Slot(Int32).new
      slot.wait(5.milliseconds).should be_nil
    end

    # The leaked-sender class: a late deliver after the waiter left via
    # timeout must not park the publisher forever.
    it "late deliver after an abandoned wait does not block" do
      slot = H2code::Sync::Slot(Int32).new
      slot.wait(5.milliseconds).should be_nil
      done = H2code::Sync.channel(Bool, 1)
      spawn do
        slot.deliver(1)
        done.send(true)
      end
      select
      when done.receive
      when timeout(1.second)
        fail "deliver blocked after the receiver left"
      end
      slot.closed?.should be_true
    end

    it "deliver is idempotent: the first value wins, the second is dropped" do
      slot = H2code::Sync::Slot(Int32).new
      slot.deliver(1)
      slot.deliver(2)
      slot.wait.should eq 1
    end

    it "wait with timeout still sees a value parked before it" do
      slot = H2code::Sync::Slot(Int32).new
      slot.deliver(9)
      slot.wait(1.second).should eq 9
    end
  end

  describe ".spawn_monitor" do
    it "calls the finalizer when the body raises" do
      errors = H2code::Sync.channel(Exception?, 1)
      H2code::Sync.spawn_monitor("spec-monitor", ->(ex : Exception) { errors.send(ex) }) do
        raise "boom"
      end
      ex = errors.receive.not_nil!
      ex.message.not_nil!.should contain "boom"
    end

    it "runs the body to completion without touching the finalizer" do
      done = H2code::Sync.channel(String, 1)
      errors = H2code::Sync.channel(Exception?, 1)
      H2code::Sync.spawn_monitor("spec-monitor", ->(ex : Exception) { errors.send(ex) }) do
        done.send("finished")
      end
      done.receive.should eq "finished"
      select
      when errors.receive
        fail "finalizer ran without an exception"
      else
        nil
      end
    end
  end
end
