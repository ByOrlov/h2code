require "../spec_helper"
require "../../src/loop/network_monitor"

describe H2code::Loop::NetworkMonitor do
  # Specs run on the real OS backend (darwin/linux registration succeeds),
  # with events injected through the same channel the backend uses.
  monitor = H2code::Loop::NetworkMonitor.new

  it "defaults to the On state" do
    monitor.state.should eq(H2code::Loop::NetworkState::On)
  end

  it "wakeups on a network-change event" do
    m = H2code::Loop::NetworkMonitor.new
    spawn do
      sleep 20.milliseconds # let wait_event arm and park
      m.inject_event
    end
    m.wait_event { }.should be_true
  end

  it "runs the on_wait callback only when actually parking" do
    m = H2code::Loop::NetworkMonitor.new
    called = false
    spawn do
      sleep 20.milliseconds # let wait_event arm and park
      m.inject_event
    end
    m.wait_event { called = true }
    called.should be_true
  end

  it "returns false immediately when already aborted" do
    abort = H2code::Loop::AbortController.new
    abort.abort
    monitor.wait_event(abort) { }.should be_false
  end

  it "aborts the parked wait from another fiber" do
    m = H2code::Loop::NetworkMonitor.new
    abort = H2code::Loop::AbortController.new
    spawn do
      sleep 50.milliseconds
      abort.abort
    end
    started = Time.monotonic
    m.wait_event(abort) { }.should be_false
    (Time.monotonic - started).should be < 1.second
  end

  it "does not park without a live event source" do
    m = H2code::Loop::NetworkMonitor.new(backend: false)
    m.wait_event { }.should be_false
  end

  describe "auto_resume? state machine" do
    it "flips Off while armed and On after the event, capped at 3 consecutive" do
      m = H2code::Loop::NetworkMonitor.new

      3.times do
        spawn do
          sleep 20.milliseconds # let wait_event arm and park
          m.inject_event
        end
        m.auto_resume? { }.should be_true
        m.state.should eq(H2code::Loop::NetworkState::On)
      end

      # Budget exhausted: refuses without waiting.
      refused = m.auto_resume? { }
      refused.should be_false
      m.state.should eq(H2code::Loop::NetworkState::Off)
    end
  end

  describe ".resume_delay" do
    it "returns a random 1–2 second delay" do
      20.times do
        delay = H2code::Loop::NetworkMonitor.resume_delay
        delay.should be >= 1.second
        delay.should be < 2.001.seconds
      end
    end
  end

  describe ".online?" do
    it "returns false for nil and unparseable URLs" do
      H2code::Loop::NetworkMonitor.online?(nil).should be_false
      H2code::Loop::NetworkMonitor.online?("not a url").should be_false
    end
  end
end
