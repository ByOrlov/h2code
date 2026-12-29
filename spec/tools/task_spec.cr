require "../spec_helper"
require "../../src/tools/task"

def make_task(id : String, status : H2code::Tools::AgentTaskStatus = H2code::Tools::AgentTaskStatus::Running,
              description : String = "test task",
              started_at : Int64 = 1_i64,
              command : String? = nil,
              pid : Int64? = nil,
              exit_code : Int32? = nil,
              stop_reason : String? = nil,
              ended_at : Int64? = nil) : H2code::Tools::AgentTaskInfo
  H2code::Tools::AgentTaskInfo.new(
    task_id: id,
    description: description,
    status: status,
    started_at: started_at,
    ended_at: ended_at,
    stop_reason: stop_reason,
    command: command,
    pid: pid,
    exit_code: exit_code,
  )
end

describe H2code::Tools::TaskList do
  before_each do
    H2code::Tools::Task.service = H2code::Tools::InMemoryTaskService.new
  end
  after_each do
    H2code::Tools::Task.service = nil
  end

  it "exposes JS-name and identical schema" do
    tool = H2code::Tools::TaskList.new
    tool.name.should eq(H2code::Tools::Names::TASK_LIST)
    props = tool.parameters["properties"].as_h
    props.has_key?("active_only").should be_true
    props.has_key?("limit").should be_true
    tool.parameters["additionalProperties"].as_bool.should be_false
  end

  it "returns 'No background tasks' when empty" do
    tool = H2code::Tools::TaskList.new
    result = tool.execute(JSON.parse(%({})))
    result.is_error?.should be_false
    result.content.should eq("active_background_tasks: 0\nNo background tasks found.")
  end

  it "uses 'background_tasks' label when active_only=false" do
    tool = H2code::Tools::TaskList.new
    result = tool.execute(JSON.parse(%({ "active_only": false })))
    result.is_error?.should be_false
    result.content.should contain("background_tasks: 0")
    result.content.should_not contain("active_background_tasks")
  end

  it "lists tasks with all key fields" do
    service = H2code::Tools::Task.service || raise "Task.service not initialized"
    service.register(make_task(
      id: "bash-1",
      description: "npm run build",
      command: "npm run build",
      pid: 12345_i64,
    ))
    tool = H2code::Tools::TaskList.new
    result = tool.execute(JSON.parse(%({})))
    result.is_error?.should be_false
    result.content.should contain("active_background_tasks: 1")
    result.content.should contain("task_id: bash-1")
    result.content.should contain("description: npm run build")
    result.content.should contain("status: running")
    result.content.should contain("command: npm run build")
    result.content.should contain("pid: 12345")
  end

  it "filters out terminal tasks when active_only=true (default)" do
    service = H2code::Tools::Task.service || raise "Task.service not initialized"
    service.register(make_task(id: "bash-1"))
    service.register(make_task(id: "bash-2", status: H2code::Tools::AgentTaskStatus::Completed))
    tool = H2code::Tools::TaskList.new
    result = tool.execute(JSON.parse(%({})))
    result.content.should contain("active_background_tasks: 1")
    result.content.should contain("task_id: bash-1")
    result.content.should_not contain("task_id: bash-2")
  end

  it "includes terminal tasks when active_only=false" do
    service = H2code::Tools::Task.service || raise "Task.service not initialized"
    service.register(make_task(id: "bash-1"))
    service.register(make_task(id: "bash-2", status: H2code::Tools::AgentTaskStatus::Completed))
    tool = H2code::Tools::TaskList.new
    result = tool.execute(JSON.parse(%({ "active_only": false })))
    result.content.should contain("background_tasks: 2")
  end

  it "respects limit parameter" do
    service = H2code::Tools::Task.service || raise "Task.service not initialized"
    service.register(make_task(id: "bash-1"))
    service.register(make_task(id: "bash-2"))
    service.register(make_task(id: "bash-3"))
    tool = H2code::Tools::TaskList.new
    result = tool.execute(JSON.parse(%({ "limit": 2 })))
    result.content.should contain("active_background_tasks: 2")
  end

  it "rejects limit=0 (clamped to 1)" do
    service = H2code::Tools::Task.service || raise "Task.service not initialized"
    service.register(make_task(id: "bash-1"))
    tool = H2code::Tools::TaskList.new
    result = tool.execute(JSON.parse(%({ "limit": 0 })))
    result.is_error?.should be_false
    result.content.should contain("active_background_tasks: 1")
  end

  it "records separated by ---" do
    service = H2code::Tools::Task.service || raise "Task.service not initialized"
    service.register(make_task(id: "bash-1"))
    service.register(make_task(id: "bash-2"))
    tool = H2code::Tools::TaskList.new
    result = tool.execute(JSON.parse(%({})))
    result.content.should contain("\n---\n")
  end

  it "converts CamelCase keys to snake_case" do
    service = H2code::Tools::Task.service || raise "Task.service not initialized"
    service.register(make_task(id: "bash-1", pid: 123_i64, command: "x", exit_code: nil, stop_reason: "killed"))
    tool = H2code::Tools::TaskList.new
    result = tool.execute(JSON.parse(%({})))
    result.content.should contain("task_id:")
    result.content.should contain("started_at:")
    result.content.should contain("stop_reason: killed")
  end

  it "fails when no service is registered" do
    H2code::Tools::Task.service = nil
    tool = H2code::Tools::TaskList.new
    result = tool.execute(JSON.parse(%({})))
    result.is_error?.should be_true
    result.content.should contain("not initialized")
  end
end

describe H2code::Tools::TaskOutput do
  before_each do
    H2code::Tools::Task.service = H2code::Tools::InMemoryTaskService.new
  end
  after_each do
    H2code::Tools::Task.service = nil
  end

  it "exposes JS-name and identical schema" do
    tool = H2code::Tools::TaskOutput.new
    tool.name.should eq(H2code::Tools::Names::TASK_OUTPUT)
    props = tool.parameters["properties"].as_h
    props.has_key?("task_id").should be_true
    props.has_key?("block").should be_true
    props.has_key?("timeout").should be_true
    tool.parameters["required"].as_a.map(&.as_s).should eq(["task_id"])
    tool.parameters["additionalProperties"].as_bool.should be_false
  end

  it "returns not_ready for running task (default block=false)" do
    service = H2code::Tools::Task.service || raise "Task.service not initialized"
    service.register(make_task(id: "bash-1"))
    tool = H2code::Tools::TaskOutput.new
    result = tool.execute(JSON.parse(%({ "task_id": "bash-1" })))
    result.is_error?.should be_false
    result.content.should contain("retrieval_status: not_ready")
    result.content.should contain("status: running")
  end

  it "returns timeout for running task with block=true" do
    service = H2code::Tools::Task.service || raise "Task.service not initialized"
    service.register(make_task(id: "bash-1"))
    tool = H2code::Tools::TaskOutput.new
    result = tool.execute(JSON.parse(%({ "task_id": "bash-1", "block": true })))
    result.is_error?.should be_false
    result.content.should contain("retrieval_status: timeout")
    result.content.should contain("next_step:")
    result.content.should contain("Do not block on it again")
  end

  it "returns success for terminal task" do
    service = H2code::Tools::Task.service || raise "Task.service not initialized"
    service.register(make_task(id: "bash-1", status: H2code::Tools::AgentTaskStatus::Completed, exit_code: 0))
    tool = H2code::Tools::TaskOutput.new
    result = tool.execute(JSON.parse(%({ "task_id": "bash-1" })))
    result.content.should contain("retrieval_status: success")
    result.content.should contain("status: completed")
    result.content.should contain("exit_code: 0")
  end

  it "emits terminal_reason=stopped for killed task with stop_reason" do
    service = H2code::Tools::Task.service || raise "Task.service not initialized"
    service.register(make_task(id: "bash-1",
      status: H2code::Tools::AgentTaskStatus::Killed,
      stop_reason: "Killed manually"))
    tool = H2code::Tools::TaskOutput.new
    result = tool.execute(JSON.parse(%({ "task_id": "bash-1" })))
    result.content.should contain("terminal_reason: stopped")
    result.content.should contain("stop_reason: Killed manually")
  end

  it "emits terminal_reason=timed_out for TimedOut task" do
    service = H2code::Tools::Task.service || raise "Task.service not initialized"
    service.register(make_task(id: "bash-1", status: H2code::Tools::AgentTaskStatus::TimedOut))
    tool = H2code::Tools::TaskOutput.new
    result = tool.execute(JSON.parse(%({ "task_id": "bash-1" })))
    result.content.should contain("terminal_reason: timed_out")
  end

  it "omits terminal_reason for plain completed exit" do
    service = H2code::Tools::Task.service || raise "Task.service not initialized"
    service.register(make_task(id: "bash-1",
      status: H2code::Tools::AgentTaskStatus::Completed,
      exit_code: 0))
    tool = H2code::Tools::TaskOutput.new
    result = tool.execute(JSON.parse(%({ "task_id": "bash-1" })))
    result.content.should_not contain("terminal_reason")
  end

  it "emits truncation banner when truncated with output_path" do
    service = H2code::Tools::Task.service || raise "Task.service not initialized"
    service.register(make_task(id: "bash-1",
      status: H2code::Tools::AgentTaskStatus::Completed,
      exit_code: 0))
    service.set_output("bash-1",
      "a" * (H2code::Tools::Task::OUTPUT_PREVIEW_BYTES + 100),
      output_path: "/tmp/x.log",
      full_output_available: true,
      truncated: true)
    tool = H2code::Tools::TaskOutput.new
    result = tool.execute(JSON.parse(%({ "task_id": "bash-1" })))
    result.content.should contain("[Truncated. Full output: /tmp/x.log]")
    result.content.should contain("output_truncated: true")
    result.content.should contain("full_output_available: true")
    result.content.should contain("full_output_tool: Read")
    result.content.should contain("full_output_hint:")
  end

  it "emits no-full-log banner when truncated without persisted log" do
    service = H2code::Tools::Task.service || raise "Task.service not initialized"
    service.register(make_task(id: "bash-1",
      status: H2code::Tools::AgentTaskStatus::Completed,
      exit_code: 0))
    service.set_output("bash-1",
      "a" * (H2code::Tools::Task::OUTPUT_PREVIEW_BYTES + 100),
      output_path: nil,
      full_output_available: false,
      truncated: true)
    tool = H2code::Tools::TaskOutput.new
    result = tool.execute(JSON.parse(%({ "task_id": "bash-1" })))
    result.content.should contain("[Truncated. No persisted full log is available for this task.]")
  end

  it "emits [no output available] when preview is empty" do
    service = H2code::Tools::Task.service || raise "Task.service not initialized"
    service.register(make_task(id: "bash-1",
      status: H2code::Tools::AgentTaskStatus::Completed,
      exit_code: 0))
    tool = H2code::Tools::TaskOutput.new
    result = tool.execute(JSON.parse(%({ "task_id": "bash-1" })))
    result.content.should contain("[output]")
    result.content.should contain("[no output available]")
  end

  it "renders preview after [output] marker" do
    service = H2code::Tools::Task.service || raise "Task.service not initialized"
    service.register(make_task(id: "bash-1",
      status: H2code::Tools::AgentTaskStatus::Completed,
      exit_code: 0))
    service.set_output("bash-1", "Hello world")
    tool = H2code::Tools::TaskOutput.new
    result = tool.execute(JSON.parse(%({ "task_id": "bash-1" })))
    result.content.should contain("[output]\nHello world")
  end

  it "returns Task not found for unknown id" do
    tool = H2code::Tools::TaskOutput.new
    result = tool.execute(JSON.parse(%({ "task_id": "nope" })))
    result.is_error?.should be_true
    result.content.should contain("Task not found: nope")
  end
end

describe H2code::Tools::TaskStop do
  before_each do
    H2code::Tools::Task.service = H2code::Tools::InMemoryTaskService.new
  end
  after_each do
    H2code::Tools::Task.service = nil
  end

  it "exposes JS-name and identical schema" do
    tool = H2code::Tools::TaskStop.new
    tool.name.should eq(H2code::Tools::Names::TASK_STOP)
    props = tool.parameters["properties"].as_h
    props.has_key?("task_id").should be_true
    props.has_key?("reason").should be_true
    tool.parameters["required"].as_a.map(&.as_s).should eq(["task_id"])
    tool.parameters["additionalProperties"].as_bool.should be_false
  end

  it "stops a running task with default reason" do
    service = H2code::Tools::Task.service || raise "Task.service not initialized"
    service.register(make_task(id: "bash-1"))
    tool = H2code::Tools::TaskStop.new
    result = tool.execute(JSON.parse(%({ "task_id": "bash-1" })))
    result.is_error?.should be_false
    result.content.should contain("task_id: bash-1")
    result.content.should contain("status: killed")
    result.content.should contain("reason: Stopped by TaskStop")
  end

  it "stops a running task with custom reason" do
    service = H2code::Tools::Task.service || raise "Task.service not initialized"
    service.register(make_task(id: "bash-1"))
    tool = H2code::Tools::TaskStop.new
    result = tool.execute(JSON.parse(%({ "task_id": "bash-1", "reason": "User killed" })))
    result.content.should contain("reason: User killed")
  end

  it "treats whitespace-only reason as default" do
    service = H2code::Tools::Task.service || raise "Task.service not initialized"
    service.register(make_task(id: "bash-1"))
    tool = H2code::Tools::TaskStop.new
    result = tool.execute(JSON.parse(%({ "task_id": "bash-1", "reason": "   " })))
    result.content.should contain("reason: Stopped by TaskStop")
  end

  it "returns status when task already terminal" do
    service = H2code::Tools::Task.service || raise "Task.service not initialized"
    service.register(make_task(id: "bash-1",
      status: H2code::Tools::AgentTaskStatus::Completed,
      exit_code: 0))
    tool = H2code::Tools::TaskStop.new
    result = tool.execute(JSON.parse(%({ "task_id": "bash-1" })))
    result.is_error?.should be_false
    result.content.should contain("task_id: bash-1")
    result.content.should contain("status: completed")
    result.content.should contain("reason: Task already in terminal state")
  end

  it "uses stored stop_reason when task already terminal and has one" do
    service = H2code::Tools::Task.service || raise "Task.service not initialized"
    service.register(make_task(id: "bash-1",
      status: H2code::Tools::AgentTaskStatus::Failed,
      stop_reason: "timed out"))
    tool = H2code::Tools::TaskStop.new
    result = tool.execute(JSON.parse(%({ "task_id": "bash-1" })))
    result.content.should contain("reason: timed out")
  end

  it "suppresses terminal notification before stopping" do
    service = H2code::Tools::Task.service || raise "Task.service not initialized"
    info = service.register(make_task(id: "bash-1"))
    info.terminal_notification_suppressed.should be_nil
    tool = H2code::Tools::TaskStop.new
    tool.execute(JSON.parse(%({ "task_id": "bash-1" })))
    info.terminal_notification_suppressed.should be_true
  end

  it "returns Task not found for unknown id" do
    tool = H2code::Tools::TaskStop.new
    result = tool.execute(JSON.parse(%({ "task_id": "nope" })))
    result.is_error?.should be_true
    result.content.should contain("Task not found: nope")
  end

  it "fails when no service is registered" do
    H2code::Tools::Task.service = nil
    tool = H2code::Tools::TaskStop.new
    result = tool.execute(JSON.parse(%({ "task_id": "x" })))
    result.is_error?.should be_true
    result.content.should contain("not initialized")
  end
end

describe "H2code::Tools::AgentTaskStatus" do
  it "to_wire emits snake_case" do
    H2code::Tools::AgentTaskStatus::Running.to_wire.should eq("running")
    H2code::Tools::AgentTaskStatus::Completed.to_wire.should eq("completed")
    H2code::Tools::AgentTaskStatus::Failed.to_wire.should eq("failed")
    H2code::Tools::AgentTaskStatus::TimedOut.to_wire.should eq("timed_out")
    H2code::Tools::AgentTaskStatus::Killed.to_wire.should eq("killed")
    H2code::Tools::AgentTaskStatus::Lost.to_wire.should eq("lost")
  end

  it "terminal? returns true for non-Running statuses" do
    H2code::Tools::AgentTaskStatus::Running.terminal?.should be_false
    H2code::Tools::AgentTaskStatus::Completed.terminal?.should be_true
    H2code::Tools::AgentTaskStatus::Failed.terminal?.should be_true
    H2code::Tools::AgentTaskStatus::TimedOut.terminal?.should be_true
    H2code::Tools::AgentTaskStatus::Killed.terminal?.should be_true
    H2code::Tools::AgentTaskStatus::Lost.terminal?.should be_true
  end
end

describe "H2code::Tools.render_notification_xml" do
  it "renders a full notification block" do
    xml = H2code::Tools.render_notification_xml({
      "id"          => JSON::Any.new("task-1"),
      "category"    => JSON::Any.new("task_completion"),
      "type"        => JSON::Any.new("agent_completed"),
      "source_kind" => JSON::Any.new("agent"),
      "source_id"   => JSON::Any.new("agent-1"),
      "agent_id"    => JSON::Any.new("agent-1"),
      "title"       => JSON::Any.new("Subagent completed"),
      "severity"    => JSON::Any.new("info"),
      "body"        => JSON::Any.new("Result: ok"),
    } of String => JSON::Any)
    xml.should contain(%(<notification id="task-1" category="task_completion" type="agent_completed" source_kind="agent" source_id="agent-1" agent_id="agent-1">))
    xml.should contain("Title: Subagent completed")
    xml.should contain("Severity: info")
    xml.should contain("Result: ok")
    xml.should contain("</notification>")
  end

  it "falls back to 'unknown' for missing required attrs" do
    xml = H2code::Tools.render_notification_xml({} of String => JSON::Any)
    xml.should contain(%(id="unknown"))
    xml.should contain(%(category="unknown"))
    xml.should contain(%(type="unknown"))
    xml.should contain(%(source_kind="unknown"))
    xml.should contain(%(source_id="unknown"))
    xml.should_not contain("agent_id=")
    xml.should_not contain("Title:")
    xml.should_not contain("Severity:")
  end

  it "escapes XML special chars in attribute values" do
    xml = H2code::Tools.render_notification_xml({
      "id"   => JSON::Any.new(%(a "b" & <c>)),
      "type" => JSON::Any.new("x"),
    } of String => JSON::Any)
    xml.should contain(%(id="a &quot;b&quot; &amp; &lt;c&gt;"))
  end

  it "renders children when provided" do
    xml = H2code::Tools.render_notification_xml({
      "id"       => JSON::Any.new("x"),
      "children" => JSON::Any.new([JSON::Any.new("line1"), JSON::Any.new("line2")] of JSON::Any),
    } of String => JSON::Any)
    xml.should contain("line1")
    xml.should contain("line2")
  end
end

describe "H2code::Tools.snake_case_key" do
  it "converts CamelCase to snake_case" do
    H2code::Tools.snake_case_key("taskId").should eq("task_id")
    H2code::Tools.snake_case_key("outputPath").should eq("output_path")
    H2code::Tools.snake_case_key("startedAt").should eq("started_at")
    H2code::Tools.snake_case_key("fullOutputAvailable").should eq("full_output_available")
    H2code::Tools.snake_case_key("simple").should eq("simple")
  end
end

describe H2code::Tools::AgentTaskInfo do
  it "round-trips through JSON serialization" do
    info = make_task("bash-1",
      status: H2code::Tools::AgentTaskStatus::Completed,
      command: "echo hello",
      pid: 12345_i64,
      exit_code: 0,
      ended_at: 999_i64,
    )
    json = info.to_json_str
    parsed = JSON.parse(json)
    parsed["task_id"].to_s.should eq("bash-1")
    parsed["status"].to_s.should eq("completed")
    parsed["command"].to_s.should eq("echo hello")
    parsed["pid"].as_i64.should eq(12345)
    parsed["exit_code"].as_i.should eq(0)

    restored = H2code::Tools::AgentTaskInfo.from_json_obj(parsed)
    restored.task_id.should eq("bash-1")
    restored.status.should eq(H2code::Tools::AgentTaskStatus::Completed)
    restored.command.should eq("echo hello")
    restored.pid.should eq(12345)
    restored.exit_code.should eq(0)
  end

  it "handles nil fields in JSON round-trip" do
    info = make_task("agent-2",
      status: H2code::Tools::AgentTaskStatus::Running,
    )
    json = info.to_json_str
    parsed = JSON.parse(json)
    parsed.as_h.has_key?("ended_at").should be_false
    parsed.as_h.has_key?("command").should be_false

    restored = H2code::Tools::AgentTaskInfo.from_json_obj(parsed)
    restored.ended_at.should be_nil
    restored.command.should be_nil
  end
end

describe H2code::Tools::InMemoryTaskService do
  it "persists task metadata to the store" do
    Dir.tempdir.tap do |tmp|
      store = H2code::Session::Store.new(File.join(tmp, "task-persist-#{Random::Secure.hex(4)}"))
      svc = H2code::Tools::InMemoryTaskService.new(store)

      info = make_task("bash-1", status: H2code::Tools::AgentTaskStatus::Running, command: "sleep 10")
      svc.register(info)

      path = store.task_meta_path("bash-1")
      File.exists?(path).should be_true
      parsed = store.read_task_meta("bash-1") || raise "read_task_meta should not be nil"
      parsed["task_id"].to_s.should eq("bash-1")
      parsed["status"].to_s.should eq("running")
    end
  end

  it "marks non-terminal tasks as lost on resume" do
    Dir.tempdir.tap do |tmp|
      store = H2code::Session::Store.new(File.join(tmp, "task-lost-#{Random::Secure.hex(4)}"))

      # Simulate a previous session writing a Running task.
      info = make_task("bash-old", status: H2code::Tools::AgentTaskStatus::Running)
      store.write_task_meta("bash-old", info.to_json_str)

      # New session: load + reconcile.
      svc = H2code::Tools::InMemoryTaskService.new(store)
      lost = svc.mark_lost_on_resume

      lost.size.should eq(1)
      lost.first.task_id.should eq("bash-old")
      lost.first.status.should eq(H2code::Tools::AgentTaskStatus::Lost)
      svc.get_task("bash-old").try(&.status.lost?).should be_true
    end
  end

  it "does not mark terminal tasks as lost on resume" do
    Dir.tempdir.tap do |tmp|
      store = H2code::Session::Store.new(File.join(tmp, "task-term-#{Random::Secure.hex(4)}"))

      info = make_task("bash-done", status: H2code::Tools::AgentTaskStatus::Completed, exit_code: 0)
      store.write_task_meta("bash-done", info.to_json_str)

      svc = H2code::Tools::InMemoryTaskService.new(store)
      lost = svc.mark_lost_on_resume

      lost.empty?.should be_true
      svc.get_task("bash-done").try(&.status.completed?).should be_true
    end
  end

  it "kills a real process on stop" do
    Dir.tempdir.tap do |tmp|
      store = H2code::Session::Store.new(File.join(tmp, "task-kill-#{Random::Secure.hex(4)}"))
      svc = H2code::Tools::InMemoryTaskService.new(store)

      # Spawn a real sleep process.
      process = Process.new("sleep", ["100"], input: Process::Redirect::Close,
        output: Process::Redirect::Close, error: Process::Redirect::Close)
      exit_ch = Channel(Process::Status).new

      info = make_task("bash-proc", status: H2code::Tools::AgentTaskStatus::Running, pid: process.pid.to_i64)
      svc.register(info)
      svc.register_process("bash-proc", process, exit_ch)

      spawn { exit_ch.send(process.wait) }

      svc.stop("bash-proc", "test kill")
      info.status.terminal?.should be_true
    end
  end

  it "does not raise Channel::ClosedError when stopping a task whose monitor already closed the channel" do
    Dir.tempdir.tap do |tmp|
      store = H2code::Session::Store.new(File.join(tmp, "task-closed-#{Random::Secure.hex(4)}"))
      svc = H2code::Tools::InMemoryTaskService.new(store)

      process = Process.new("true", [] of String, input: Process::Redirect::Close,
        output: Process::Redirect::Close, error: Process::Redirect::Close)
      exit_ch = Channel(Process::Status).new(1)

      info = make_task("bash-closed", status: H2code::Tools::AgentTaskStatus::Running, pid: process.pid.to_i64)
      svc.register(info)
      svc.register_process("bash-closed", process, exit_ch)

      # Simulate the monitor publishing + closing the channel while the
      # recorded status is still Running — the pre-fix race window.
      status = process.wait
      exit_ch.send(status)
      exit_ch.close

      stopped = svc.stop("bash-closed", "test stop after close")
      stopped.try(&.status.terminal?).should be_true
    end
  end

  it "returns the task from wait when the channel is already closed" do
    Dir.tempdir.tap do |tmp|
      store = H2code::Session::Store.new(File.join(tmp, "task-wait-#{Random::Secure.hex(4)}"))
      svc = H2code::Tools::InMemoryTaskService.new(store)

      process = Process.new("true", [] of String, input: Process::Redirect::Close,
        output: Process::Redirect::Close, error: Process::Redirect::Close)
      exit_ch = Channel(Process::Status).new(1)

      info = make_task("bash-wait", status: H2code::Tools::AgentTaskStatus::Running, pid: process.pid.to_i64)
      svc.register(info)
      svc.register_process("bash-wait", process, exit_ch)

      status = process.wait
      exit_ch.send(status)
      exit_ch.close

      svc.wait("bash-wait").should_not be_nil
      svc.wait("bash-wait", 1000).should_not be_nil
    end
  end
end

describe H2code::Session::Store do
  it "writes and reads cron tasks atomically" do
    Dir.tempdir.tap do |tmp|
      store = H2code::Session::Store.new(File.join(tmp, "cron-store-#{Random::Secure.hex(4)}"))
      store.write_cron_tasks(%([{"id":"abc","cron":"* * * * *","prompt":"hi","recurring":true,"created_at":1000}]))

      tasks = store.read_cron_tasks
      tasks.size.should eq(1)
      tasks.first["id"].to_s.should eq("abc")
      tasks.first["cron"].to_s.should eq("* * * * *")
    end
  end

  it "returns empty array for missing cron file" do
    Dir.tempdir.tap do |tmp|
      store = H2code::Session::Store.new(File.join(tmp, "cron-missing-#{Random::Secure.hex(4)}"))
      store.read_cron_tasks.should be_empty
    end
  end

  it "writes and reads task metadata" do
    Dir.tempdir.tap do |tmp|
      store = H2code::Session::Store.new(File.join(tmp, "meta-store-#{Random::Secure.hex(4)}"))
      store.write_task_meta("task-1", %({"task_id":"task-1","status":"running"}))

      meta = store.read_task_meta("task-1") || raise "read_task_meta should not be nil"
      meta["task_id"].to_s.should eq("task-1")
      meta["status"].to_s.should eq("running")
    end
  end

  it "lists all task metadata files" do
    Dir.tempdir.tap do |tmp|
      store = H2code::Session::Store.new(File.join(tmp, "list-store-#{Random::Secure.hex(4)}"))
      store.write_task_meta("task-1", %({"task_id":"task-1","status":"running"}))
      store.write_task_meta("task-2", %({"task_id":"task-2","status":"completed"}))

      metas = store.read_task_metas
      ids = metas.map { |(id, _)| id }
      ids.should contain("task-1")
      ids.should contain("task-2")
    end
  end
end
