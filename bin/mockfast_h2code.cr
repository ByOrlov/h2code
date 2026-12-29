#!/usr/bin/env crystal
#
# mockfast-h2code — standalone test binary that drives the real TUI with
# simulated LLM output. Runs just a couple of tool calls (plus one big
# plan block into the Log zone) so you can quickly eyeball rendering
# without waiting through 100 iterations like mock-h2code.
#
# Build:   crystal build bin/mockfast_h2code.cr -o bin/mockfast_h2code --release
# Run:     ./bin/mock-h2code

require "../src/version"
require "genagent/version_compare"
require "../src/upgrader"
require "genagent/exception_handler"
require "genagent/llm/types"
require "genagent/llm/token_counter"
require "genagent/llm/http_transport"
require "genagent/llm/provider"
require "genagent/llm/openai_chat_provider"
require "genagent/llm/moonshot_provider"
require "genagent/llm/zai_provider"
require "genagent/llm/ollama_provider"
require "genagent/llm/lmstudio_provider"
require "genagent/llm/mock_provider"
require "genagent/tools/tool"
require "genagent/tools/registry"
require "genagent/tools/line_endings"
require "genagent/tools/path_access"
require "genagent/tools/run_rg"
require "genagent/tools/bash"
require "genagent/tools/read"
require "genagent/tools/write"
require "genagent/tools/edit"
require "genagent/tools/glob"
require "genagent/tools/grep"
require "genagent/tools/todo_list"
require "genagent/tools/agent_swarm"
require "genagent/tools/agent"
require "genagent/tools/ask_user_question"
require "genagent/tools/fetch_url"
require "genagent/tools/web_search"
require "genagent/tools/skill"
require "genagent/tools/plan_mode"
require "genagent/tools/goal"
require "genagent/tools/task"
require "genagent/tools/cron"
require "genagent/tools/read_media"
require "genagent/tools/select_tools"
require "genagent/mcp/types"
require "genagent/mcp/tool_naming"
require "genagent/mcp/transport"
require "genagent/mcp/jsonrpc"
require "genagent/mcp/config"
require "genagent/mcp/client"
require "genagent/mcp/proxy_tool"
require "genagent/mcp/manager"
require "genagent/mcp/http_transport"
require "genagent/context/memory"
require "genagent/context/budget"
require "genagent/context/undo"
require "genagent/context/overflow"
require "genagent/context/compaction"
require "genagent/profiled_memory"
require "genagent/permission/manager"
require "genagent/permission/danger"
require "genagent/permission/policies"
require "genagent/loop/events"
require "genagent/loop/abort"
require "genagent/loop/dedup"
require "genagent/loop/tool_batch"
require "genagent/loop/agent"
require "../src/remote/sync"
require "genagent/loop/subagent_registry"
require "genagent/loop/subagent_agent_runner"
require "genagent/loop/subagent_swarm_runner"
require "genagent/prompt/template"
require "genagent/prompt/agents_md"
require "genagent/prompt/system_prompt"
require "genagent/session/store"
require "genagent/session/index"
require "../src/h2code_core"
require "genagent/session/lifecycle"
require "../src/tui/theme"
require "../src/tui/terminal"
require "../src/tui/char_width"
require "../src/tui/markdown"
require "../src/tui/input_wait"
require "../src/tui/input"
require "../src/tui/component"
require "../src/tui/text"
require "../src/tui/spinner"
require "../src/tui/agent_status"
require "../src/tui/editor"
require "../src/tui/fuzzy"
require "../src/tui/select_list"
require "../src/tui/help_panel"
require "../src/tui/commands"
require "../src/tui/question_dialog"
require "../src/tui/plan_review_dialog"
require "../src/tui/undo_dialog"
require "../src/tui/tasks_browser"
require "../src/tui/setup_controller"
require "../src/tui/command_controller"
require "../src/tui/app_models"
require "../src/tui/telemetry"
require "../src/tui/event_controller"
require "../src/tui/input_controller"
require "../src/tui/turn_controller"
require "../src/tui/render_controller"
require "../src/tui/message_renderer"
require "../src/tui/ui_panels"
require "../src/tui/terminal_port"
require "../src/tui/terminal_mock"
require "../src/tui/ansi_terminal_port"
require "../src/tui/log_zone"
require "../src/tui/active_zone"
require "../src/tui/zones"
require "../src/tui/app"
require "../src/tui/diff"
require "../src/tui/usage_panel"
require "../src/setup/wizard"
require "genagent/notify/config"
require "../src/notify/status"
require "../src/notify/terminal"
require "../src/notify/player"
require "../src/notify/webhook"
require "../src/notify/dispatcher"
require "genagent/config/config"
require "../src/i18n/i18n"
require "genagent/hooks/engine"
require "../src/plugin/types"
require "../src/plugin/store"
require "../src/plugin/source"
require "../src/plugin/manifest"
require "../src/plugin/commands"
require "../src/plugin/manager"

H2code::I18n.init("en")

module H2code
  module MockFastH2code
    # Just a couple of tool calls — enough to eyeball rendering without
    # waiting through the full 100-iteration mock-h2code run.
    TOOLS = [
      {"Read", %({"path": "src/store/auth.ts"}), "1  import { defineStore } from 'pinia'\n2  import { ref, computed } from 'vue'\n3  \n4  export const useAuthStore = defineStore('auth', () => {\n5    const token = ref<string | null>(null)\n6    const isActive = computed(() => !!token.value)\n7    return { token, isActive }\n8  })"},
      {"Grep", %({"pattern": "isActive", "path": "src"}), "src/store/auth.ts:6:  const isActive = computed(() => !!token.value)\nsrc/components/Header.vue:12:  const { isActive } = useAuth()\nsrc/views/Dashboard.vue:8:  v-if=\"isActive\""},
    ]

    THINKING_SNIPPETS = [
      "The isActive computed only checks token presence, not expiry. I need to add an expiry check.",
      "Grep confirms isActive is used in Header.vue and Dashboard.vue, so a centralized fix will propagate everywhere.",
    ]

    TEXT_SNIPPETS = [
      "Let me read the auth store to see how the key validation works.",
      "I'll grep for isActive to find every consumer of the computed property.",
    ]

    # Build an assistant response whose rendered height comfortably exceeds
    # the terminal viewport. Unlike build_big_plan, this one is meant to be
    # STREAMED word-by-word via text_delta into the Active zone — not flushed
    # as a finished block into the Log. This reproduces the architectural bug
    # where a long streamed LLM answer (the chat-icon block) overflows the
    # Active area and produces redraw artifacts.
    def self.build_big_streamed_response : String
      rows = H2code::TUI::Terminal.current.rows
      target = (rows * 2) + 20
      String.build do |s|
        s << "Here is a detailed explanation that is intentionally longer than the viewport "
        s << "(#{target} lines, viewport #{rows}) so we can watch the Active zone overflow "
        s << "while it streams.\n\n"
        target.times do |i|
          marker = (i + 1).even? ? "+" : "----"
          s << "Line #{i + 1} of #{target}: streamed assistant token, rendered inside the active chat block. #{marker}\n"
        end
      end
    end

    # Build a plan whose rendered height comfortably exceeds 2× the
    # terminal viewport, so the Log zone receives a chunk bigger than the
    # screen — used to exercise large-block emission and scroll behavior.
    def self.build_big_plan : String
      rows = H2code::TUI::Terminal.current.rows
      target = (rows * 2) + 30
      String.build do |s|
        s << "## Plan — large render test (#{target} lines, viewport #{rows})\n"
        s << "A plan block larger than 2× the viewport, written into the Log.\n\n"
        target.times do |i|
          marker = (i + 1).even? ? "+" : "----"
          s << "#{i + 1}. Step number #{i + 1}: validate rendering at log line #{i + 1} of #{target}. #{marker}\n"
        end
      end
    end

    def self.run : Nil
      config = H2code::Config::Config.load

      app = H2code::TUI::App.new
      app.model = "mock-model"
      app.provider_name = "mock"
      app.permission_mode = "yolo"
      app.work_dir = Dir.current
      app.debug_zones = config.debug_zones?

      puts "mockfast-h2code: simulating a couple of tool calls. Press Ctrl+C to exit."

      app.run(initial_prompt: "Fix the frontend key validation — key should become invalid when the deadline passes.") do |_text, _persisted|
        spawn do
          # Emit a plan block larger than 2× the viewport straight into the Log
          # zone. It must NOT be streamed via text_delta: the Active zone is only
          # for the small repainted region (spinner, live preview, editor), and a
          # viewport-sized streaming block violates the two-zone model.
          plan = build_big_plan
          app.on_event(H2code::Loop::Event.step_begin(0))
          sleep 80.milliseconds
          app.on_event(H2code::Loop::Event.assistant_text(plan))
          sleep 50.milliseconds

          # Reproduce the Active-zone overflow bug: stream a large assistant
          # answer via text_delta (word-by-word) instead of flushing it as a
          # finished block. The Active area holds the in-progress chat-icon
          # block, and a response taller than the viewport causes redraw
          # artifacts as the repainted region exceeds its budget.
          app.on_event(H2code::Loop::Event.step_begin(0))
          sleep 80.milliseconds
          big_response = build_big_streamed_response
          big_response.split(" ").each_with_index do |word, wi|
            app.on_event(H2code::Loop::Event.text_delta(word + (wi == 0 ? "" : " ")))
            sleep 15.milliseconds
          end
          sleep 50.milliseconds
          app.on_event(H2code::Loop::Event.assistant_text(big_response))
          sleep 50.milliseconds

          TOOLS.each_with_index do |tool, i|
            tool_name = tool[0]
            tool_args = tool[1]
            tool_result_text = tool[2]
            step = i

            # Step begin
            app.on_event(H2code::Loop::Event.step_begin(step))
            sleep 80.milliseconds

            # Thinking (stream a few tokens)
            thinking = THINKING_SNIPPETS[i % THINKING_SNIPPETS.size]
            thinking.split(" ").each_with_index do |word, wi|
              app.on_event(H2code::Loop::Event.thinking_delta(word + (wi == 0 ? "" : " ")))
              sleep 30.milliseconds
            end
            sleep 50.milliseconds

            # Short assistant text before tool
            text = TEXT_SNIPPETS[i % TEXT_SNIPPETS.size]
            words = text.split(" ")
            words.each_with_index do |word, wi|
              app.on_event(H2code::Loop::Event.text_delta(word + (wi == words.size - 1 ? "" : " ")))
              sleep 25.milliseconds
            end
            sleep 50.milliseconds

            # Tool call
            tool_id = "tc_#{i}"
            app.on_event(H2code::Loop::Event.tool_call_start(tool_id, tool_name, tool_args))
            sleep 100.milliseconds

            # Tool result
            app.on_event(H2code::Loop::Event.tool_result(tool_id, tool_result_text, false))
            sleep 80.milliseconds
          end

          # Final assistant text
          final = "Done. The frontend now validates key expiry — when the deadline passes, the key becomes invalid."
          final.split(" ").each_with_index do |word, wi|
            app.on_event(H2code::Loop::Event.text_delta(word + (wi == 0 ? "" : " ")))
            sleep 30.milliseconds
          end
          sleep 50.milliseconds

          app.on_event(H2code::Loop::Event.assistant_text(final))
          app.on_event(H2code::Loop::Event.turn_end)
        end
      end
    end
  end
end

H2code::MockFastH2code.run
