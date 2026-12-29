require "spec"
require "../src/sync"

private class Echoer < H2code::Sync::GenServer(String, String, Nil)
  def handle_call(request : String) : String
    "echo:#{request}"
  end
end

private class Counter < H2code::Sync::GenServer(Int32, Int32, Nil)
  @total = 0

  def handle_call(request : Int32) : Int32
    @total += request
    @total
  end

  def handle_cast(request : Int32) : Nil
    @total += request
  end
end

private class SlowEcho < H2code::Sync::GenServer(String, String, Nil)
  property delay : Time::Span = 0.seconds

  def handle_call(request : String) : String
    sleep @delay
    "echo:#{request}"
  end
end

private class Bomber < H2code::Sync::GenServer(String, String, Nil)
  def handle_call(request : String) : String
    raise "boom: #{request}" if request == "boom"
    "ok:#{request}"
  end
end

private class CastBomber < H2code::Sync::GenServer(String, String, Nil)
  def handle_call(request : String) : String
    "ok:#{request}"
  end

  def handle_cast(request : String) : Nil
    raise "cast boom"
  end
end

# Cooperative handler: polls the cancel token between work units and
# unwinds early instead of running to completion.
private class CancellableEcho < H2code::Sync::GenServer(String, String, Nil)
  def handle_call(request : String) : String
    200.times do
      return "cancelled" if cancelled?
      sleep 5.milliseconds
    end
    "echo:#{request}"
  end
end

# Heavy setup that cannot run in a constructor belongs in handle_continue;
# the token .start(continue_with:) hands it proves the plumbing.
private class ContinueSetup < H2code::Sync::GenServer(String, String, String)
  @ready = false

  def handle_continue(token : String) : Nil
    @ready = token == "go"
  end

  def handle_call(request : String) : String
    @ready ? "ready" : "not-ready"
  end
end

# Counts terminate invocations and records the reason, to prove the hook
# runs exactly once with :normal.
private class Terminating < H2code::Sync::GenServer(String, String, Nil)
  getter terminate_count = 0
  property terminate_reason : Symbol? = nil

  def terminate(reason : Symbol) : Nil
    @terminate_count += 1
    @terminate_reason = reason
  end

  def handle_call(request : String) : String
    "ok"
  end
end

# Exposes the internal pending table to assert the reply-path cleanup.
private class PendingProbe < H2code::Sync::GenServer(String, String, Nil)
  def handle_call(request : String) : String
    raise "boom" if request == "boom"
    "echo:#{request}"
  end

  def pending_count : Int32
    @pending.size
  end
end

describe H2code::Sync::GenServer do
  # The start contract: an object that was never `.start`ed fails loudly
  # instead of hanging callers on a fiber that does not exist; stopping
  # it is a quiet no-op.
  it "raises NotStartedError when call or cast precedes start" do
    server = Echoer.new
    expect_raises(H2code::Sync::NotStartedError) { server.call("x") }
    expect_raises(H2code::Sync::NotStartedError) { server.cast("x") }
    server.stop
    server.stopped?.should be_false
  end

  it "replies to call" do
    server = Echoer.start
    server.call("hi").should eq "echo:hi"
    server.stop
  end

  # Class D from the audit: shared state mutated from concurrent fibers.
  # All increments must land on the owner fiber, serialized, none lost.
  it "processes calls one at a time on the owner fiber" do
    server = Counter.start
    replies = H2code::Sync.channel(Int32, 5)
    5.times do
      spawn { replies.send(server.call(1)) }
    end
    totals = (1..5).map { replies.receive }
    totals.sort.should eq [1, 2, 3, 4, 5]
    server.stop
  end

  # Classes A/F (the JSON-RPC reader wedge): a late reply after the caller
  # timed out must be dropped, never park the actor — the follow-up call
  # proves the actor kept serving.
  it "times out instead of wedging, and the late reply is dropped" do
    server = SlowEcho.start
    server.delay = 300.milliseconds
    expect_raises(H2code::Sync::TimeoutError) do
      server.call("slow", timeout: 50.milliseconds)
    end
    sleep 350.milliseconds # let the abandoned handler finish its (dropped) deliver
    server.delay = 0.seconds
    server.call("fast", timeout: 200.milliseconds).should eq "echo:fast"
    server.stop
  end

  it "turns a raising handler into ServerError and keeps serving" do
    server = Bomber.start
    ex = expect_raises(H2code::Sync::ServerError) { server.call("boom") }
    ex.error.message.not_nil!.should contain "boom"
    server.call("ok").should eq "ok:ok"
    server.stop
  end

  # Class B (the resident @done crash): a caller parked in call must wake
  # with DownError when the server stops — not hang, not raise ClosedError.
  it "fails a parked caller with DownError when stopped" do
    server = SlowEcho.start
    server.delay = 30.seconds
    result = H2code::Sync.channel(Exception?, 1)
    spawn do
      server.call("stuck", timeout: 25.seconds)
      result.send(nil)
    rescue ex : Exception
      result.send(ex)
    end
    sleep 30.milliseconds # let the caller register and park
    server.stop(timeout: 200.milliseconds)
    ex = result.receive.not_nil!
    ex.should be_a(H2code::Sync::DownError)
    server.stopped?.should be_true
  end

  it "raises DownError immediately on call after stop, stop is idempotent" do
    server = Echoer.start
    server.call("warm").should eq "echo:warm"
    server.stop
    server.stopped?.should be_true
    expect_raises(H2code::Sync::DownError) { server.call("x") }
    server.cast("x") # silent drop, never raises
    server.stop
  end

  # Cooperative cancellation: stop() closes the cancel token, a handler
  # that polls #cancelled? unwinds early and replies — the actor exits
  # cleanly instead of the caller waiting out the stop timeout.
  it "lets a cooperative handler unwind on stop" do
    server = CancellableEcho.start
    result = H2code::Sync.channel(String?, 1)
    spawn do
      result.send(server.call("work"))
    rescue ex : Exception
      result.send(nil)
    end
    sleep 30.milliseconds # let the handler start polling
    server.cancelled?.should be_false
    server.stop(timeout: 2.seconds)
    result.receive.should eq "cancelled"
    server.cancelled?.should be_true
    server.stopped?.should be_true
  end

  # Deferred initialization: handle_continue runs before the first mailbox
  # item, and only when a continue token was given (Elixir semantics).
  it "runs handle_continue with its token before the first mailbox item" do
    server = ContinueSetup.start(continue_with: "go")
    server.call("x").should eq "ready"
    server.stop
  end

  it "skips handle_continue when no continue token was given" do
    server = ContinueSetup.start
    server.call("x").should eq "not-ready"
    server.stop
  end

  # The shutdown hook runs exactly once, on the actor fiber, with :normal.
  it "runs terminate exactly once when the actor exits" do
    server = Terminating.start
    server.call("x").should eq "ok"
    server.stop
    server.terminate_count.should eq 1
    server.terminate_reason.should eq :normal
    server.stop # idempotent — terminate must not run again
    server.terminate_count.should eq 1
  end

  # Name registration: whereis finds a started actor; the name is released
  # when the fiber exits; a duplicate name fails loudly at start.
  it "finds a named actor via whereis and frees the name on exit" do
    server = Echoer.start(name: "spec-echo-1")
    Echoer.whereis("spec-echo-1").should eq server
    server.stop
    Echoer.whereis("spec-echo-1").should be_nil
  end

  it "rejects a duplicate name at start" do
    server = Echoer.start(name: "spec-echo-2")
    expect_raises(H2code::Sync::NameTakenError) { Echoer.start(name: "spec-echo-2") }
    server.stop
  end

  # A reply must not leak its slot: every terminal path of `call` removes
  # the pending entry, or a long-lived actor's @pending grows unboundedly.
  it "removes the pending slot on every terminal path of call" do
    server = PendingProbe.start
    10.times { server.call("x") }
    server.pending_count.should eq 0
    expect_raises(H2code::Sync::ServerError) { server.call("boom") }
    server.pending_count.should eq 0
    server.stop
  end

  # Contain, don't crash — for casts too: a raising handle_cast has no
  # caller to reply to, so it is logged and the actor keeps serving.
  it "contains a raising cast and keeps serving" do
    server = CastBomber.start
    server.cast("boom")
    server.call("after").should eq "ok:after" # FIFO: the cast ran (and failed) first
    server.stopped?.should be_false
    server.stop
  end

  # Class E: casts queue up without blocking the caller and drain in order.
  it "processes casts in order without ever blocking the caller" do
    server = Counter.start
    50.times { |i| server.cast(i + 1) }
    server.call(0, timeout: 2.seconds).should eq 1275 # 1+2+...+50
    server.stop
  end

  # Class F (the sudo-approval mispairing): concurrent callers must each
  # get their own reply, FIFO pairing preserved.
  it "pairs concurrent callers with their own replies" do
    server = Echoer.start
    results = H2code::Sync.channel({String, String}, 8)
    payloads = (0...8).map { |i| "p#{i}" }
    payloads.each do |p|
      spawn do
        r = server.call(p)
        results.send({p, r})
      rescue
        results.send({p, "FAILED"})
      end
    end
    answers = {} of String => String
    8.times do
      p, r = results.receive
      answers[p] = r
    end
    payloads.each do |p|
      answers[p].should eq "echo:#{p}"
    end
    server.stop
  end
end
