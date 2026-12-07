require "../spec_helper"
require "../../src/tui/terminal_mock"
require "../../src/tui/app"

# Spec-only wrapper exposing the private submit path so messages can be
# queued the way the real Enter key does.
class SubmitApp < H2code::TUI::App
  def submit(text : String) : Nil
    submit_message(text)
  end
end

# Spec-only wrapper toggling the busy flag without driving a real turn.
class BusyApp < H2code::TUI::App
  def set_busy(flag : Bool) : Nil
    @agent_busy = flag
  end
end

# Manual /compact runs outside a regular turn, so no TurnEnd follows it.
# Regression: the completion events used to leave @agent_status stuck on
# Busy (the frozen "⠴ Busy: Context compacted…" line) and messages queued
# while compaction was in flight were never drained — the queue only
# drains on TurnEnd.
describe "manual /compact" do
  it "returns the UI to idle when the compaction completes" do
    H2code::I18n.init("en")
    app = H2code::TUI::App.new

    app.on_event(H2code::Loop::Event.compaction_started)
    app.@agent_status.should eq(H2code::TUI::AgentStatus::Busy)
    app.agent_busy?.should be_true

    app.on_event(H2code::Loop::Event.compaction_completed(200, 10, "note"))
    app.on_event(H2code::Loop::Event.info("Context compacted (2 → 1 messages)"))

    app.@agent_status.should eq(H2code::TUI::AgentStatus::Done)
    app.agent_busy?.should be_false
    app.@is_compacting.should be_false
    app.@defer_user_messages.should be_false

    # The new-chat marker must not flip the idle UI back to Busy.
    app.on_event(H2code::Loop::Event.info("STARTING NEW CHAT"))
    app.@agent_status.should eq(H2code::TUI::AgentStatus::Done)
  end

  it "returns the UI to idle when the compaction fails" do
    H2code::I18n.init("en")
    app = H2code::TUI::App.new

    app.on_event(H2code::Loop::Event.compaction_started)
    app.on_event(H2code::Loop::Event.compaction_cancelled)
    app.on_event(H2code::Loop::Event.info("Compaction failed — keeping full history"))

    app.@agent_status.should eq(H2code::TUI::AgentStatus::Done)
    app.agent_busy?.should be_false
  end

  it "keeps the turn's Busy through a mid-turn auto-compaction" do
    H2code::I18n.init("en")
    app = H2code::TUI::App.new
    app.run_turn_cb = ->(_text : String, _persisted : Bool, _parts : Array(H2code::LLM::ContentPart)?) { nil }

    app.deliver_external_prompt("start a turn")
    deadline = Time.monotonic + 2.seconds
    while !app.@agent_busy && Time.monotonic < deadline
      sleep 5.milliseconds
    end
    app.@agent_busy.should be_true

    app.on_event(H2code::Loop::Event.compaction_started)
    app.on_event(H2code::Loop::Event.compaction_completed(200, 10, "note"))
    app.on_event(H2code::Loop::Event.info("Context compacted (2 → 1 messages)"))

    # The turn is still running — Busy must stay until its own TurnEnd.
    app.@agent_status.should eq(H2code::TUI::AgentStatus::Busy)
    app.on_event(H2code::Loop::Event.turn_end(false))
    app.@agent_status.should eq(H2code::TUI::AgentStatus::Done)
  end

  it "sends messages queued during a manual compaction once it completes" do
    H2code::I18n.init("en")
    app = SubmitApp.new
    received = Channel({String, Bool}).new
    app.run_turn_cb = ->(text : String, persisted : Bool, _parts : Array(H2code::LLM::ContentPart)?) do
      received.send({text, persisted})
      nil
    end

    app.on_event(H2code::Loop::Event.compaction_started)
    app.submit("Привет")
    app.@queue.map(&.text).should eq(["Привет"])

    app.on_event(H2code::Loop::Event.compaction_completed(200, 10, "note"))
    app.on_event(H2code::Loop::Event.info("Context compacted (2 → 1 messages)"))
    app.resume_after_compaction(nil)

    outcome = select
    when t = received.receive
      t
    when timeout(2.seconds)
      {"", true}
    end
    outcome[0].should eq("Привет")
    # Queued messages were already persisted on enqueue — no duplicate write.
    outcome[1].should be_true
    app.@queue.should be_empty
  end

  it "replays the compacted-chat dump as the first turn of the new chat" do
    H2code::I18n.init("en")
    app = H2code::TUI::App.new
    received = Channel({String, Bool}).new
    app.run_turn_cb = ->(text : String, persisted : Bool, _parts : Array(H2code::LLM::ContentPart)?) do
      received.send({text, persisted})
      nil
    end

    app.resume_after_compaction("Привет")

    outcome = select
    when t = received.receive
      t
    when timeout(2.seconds)
      {"", true}
    end
    outcome[0].should eq("Привет")
    # persisted=false → the run_turn block writes the turn.prompt record.
    outcome[1].should be_false
  end

  it "starts the dump turn first and drains the queue at its end" do
    H2code::I18n.init("en")
    app = SubmitApp.new
    received = Channel(String).new
    app.run_turn_cb = ->(text : String, _persisted : Bool, _parts : Array(H2code::LLM::ContentPart)?) do
      received.send(text)
      nil
    end

    # A message typed while compaction was in flight.
    app.on_event(H2code::Loop::Event.compaction_started)
    app.submit("Погода в Минске?")
    app.on_event(H2code::Loop::Event.compaction_completed(200, 10, "note"))
    app.on_event(H2code::Loop::Event.info("Context compacted (2 → 1 messages)"))

    # The compacted chat goes first — the queued message waits for the
    # turn_end drain, otherwise it would run without the compacted history.
    app.resume_after_compaction("[compact dump] … Please continue.")
    first = select
    when t = received.receive
      t
    when timeout(2.seconds)
      ""
    end
    first.should eq("[compact dump] … Please continue.")
    app.@queue.map(&.text).should eq(["Погода в Минске?"])

    # The dump turn ends → the queued message is drained.
    app.on_event(H2code::Loop::Event.turn_end(false))
    second = select
    when t = received.receive
      t
    when timeout(2.seconds)
      ""
    end
    second.should eq("Погода в Минске?")
  end

  it "does nothing when a turn is already running" do
    H2code::I18n.init("en")
    app = BusyApp.new
    app.set_busy(true)
    called = false
    app.run_turn_cb = ->(_text : String, _persisted : Bool, _parts : Array(H2code::LLM::ContentPart)?) do
      called = true
      nil
    end

    app.resume_after_compaction("Привет")
    app.@queue.should be_empty

    deadline = Time.monotonic + 300.milliseconds
    while !called && Time.monotonic < deadline
      sleep 5.milliseconds
    end
    called.should be_false
  end
end
