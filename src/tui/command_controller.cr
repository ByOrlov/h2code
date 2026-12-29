require "../tips/tips"
require "genagent/config/config"
require "genagent/permission/manager"
require "genagent/session/cleanup"
require "genagent/session/index"
require "genagent/session/lifecycle"
require "genagent/tools/bash"
require "genagent/tools/ci"
require "genagent/tools/zai_vision"
require "genagent/worktree"
# Slash-command handlers, mixed into `TUI::App`. Owns the per-command logic
# that was previously a single ~400-line `case` inside `handle_slash_command`.
# The dispatcher stays in `App#handle_slash_command`; each branch delegates
# here. Methods keep direct ivar access, matching `SetupController`.
module H2code
  module TUI
    module CommandController
      private def cmd_exit : Nil
        @exit_confirm = true
        @exit_key = "CTRL+D"
        @dirty = true
      end

      private def cmd_new : Nil
        if @agent_busy
          emit_to_log(Message.new("error", H2code.t("ui.busy_new_session")))
        else
          @on_new_session.try(&.call)
          @messages.clear
          @media_store.clear
          @show_welcome = true
          emit_to_log(Message.new("system", H2code.t("ui.new_session_started")))
        end
      end

      private def cmd_sessions : Nil
        if @agent_busy
          emit_to_log(Message.new("error", H2code.t("ui.busy_switch_sessions")))
        else
          open_session_selector(:resume)
        end
      end

      private def cmd_restore : Nil
        if @agent_busy
          emit_to_log(Message.new("error", H2code.t("ui.busy_restore")))
        else
          open_session_selector(:restore)
        end
      end

      # Global session search: unlike /resume (current workspace only) this
      # lists sessions from every workspace, archived included.
      private def cmd_search : Nil
        if @agent_busy
          emit_to_log(Message.new("error", H2code.t("ui.busy_search")))
        else
          open_session_selector(:search)
        end
      end

      # `/fork` — fork the session into an isolated sandbox clone: a fresh
      # branch `h2code-<session-id>` is cut from the CURRENT branch and
      # checked out under `~/.h2code/worktree/<project-path>/<branch>`.
      # The host callback creates the sandbox clone, forks the session and
      # retargets the path-bound tools; it reports success/failure itself.
      # `/fork list`, `/fork clean` and `/fork forceclean` manage existing
      # sandboxes instead, `/fork go <id>` switches the session into an
      # existing one.
      private def cmd_fork(args : String) : Nil
        parts = args.strip.split(/\s+/, limit: 2, remove_empty: true)
        case parts[0]?
        when "list"
          cmd_fork_list
        when "clean"
          cmd_fork_clean
        when "forceclean"
          cmd_fork_forceclean
        when "go"
          if (id = parts[1]?.try(&.strip)) && !id.empty?
            cmd_fork_go(id)
          else
            emit_to_log(Message.new("error", H2code.t("ui.fork_usage")))
          end
        when nil, ""
          if @agent_busy
            emit_to_log(Message.new("error", H2code.t("ui.fork_busy")))
          elsif cb = @on_fork
            cb.call
          else
            emit_to_log(Message.new("error", H2code.t("ui.fork_not_wired")))
          end
        else
          emit_to_log(Message.new("error", H2code.t("ui.fork_usage")))
        end
      end

      # `/fork` — every h2code sandbox with its merge/dirty status. Rows are
      # numbered so `/fork go <n>` can address them by index. Under each
      # sandbox the sessions linked to it via state.json's `sandbox_folder`
      # (the forked conversation itself, plus any `/fork go` / `/new`
      # sessions that entered it).
      private def cmd_fork_list : Nil
        infos = H2code::Worktree.list(@home)
        if infos.empty?
          emit_to_log(Message.new("system", H2code.t("ui.fork_list_empty")))
          return
        end
        # Sessions per sandbox: group the Index by sandbox_folder. Archived
        # and empty sessions are included — this is a management view of the
        # link, not a picker.
        by_sandbox = Hash(String, Array(Session::SessionEntry)).new
        Session::Index.new(@home)
          .list(include_archived: true, include_empty: true)
          .reject(&.sandbox_folder.empty?)
          .each do |entry|
            key = File.expand_path(entry.sandbox_folder)
            (by_sandbox[key] ||= [] of Session::SessionEntry) << entry
          end
        rows = infos.map_with_index do |info, i|
          status = info.merged? ? H2code.t("ui.fork_wt_merged") : H2code.t("ui.fork_wt_unmerged")
          status += ", #{H2code.t("ui.fork_wt_dirty")}" if info.dirty?
          age_days = ((Time.utc - info.last_used) / 1.day).to_i
          row = "  #{i + 1}. #{info.branch}  [#{status}]  #{age_days}d  #{info.path}"
          linked = by_sandbox[File.expand_path(info.path)]?
          if linked && !linked.empty?
            linked.sort_by! { |e| -e.updated_at.to_unix }
            linked.each { |e| row += "\n      #{fork_session_line(e)}" }
          else
            row += "\n      —"
          end
          row
        end
        emit_to_log(Message.new("system", "#{H2code.t("ui.fork_list_header")}\n#{rows.join("\n")}"))
      end

      # One-line label for a session linked to a fork sandbox: its FIRST
      # user prompt (what the session is about), falling back to the title
      # and then the bare id. Whitespace is collapsed so a multi-line prompt
      # cannot break the row layout.
      private def fork_session_line(entry : Session::SessionEntry) : String
        desc = fork_session_preview(entry)[0...80]
        id8 = entry.id[0...8]
        named = desc.empty? ? id8 : "#{desc} (#{id8})"
        age_days = ((Time.utc - entry.updated_at) / 1.day).to_i
        archived = entry.archived? ? " [#{H2code.t("ui.fork_wt_session_archived")}]" : ""
        "• #{named}, #{age_days}d#{archived}"
      end

      # First user prompt of a session, read straight from its wire log.
      # The opening question tells what a fork session is about — more
      # telling than the auto title ("Forked session") or the bare id.
      # Unlike Index#preview this skips leading bookkeeping lines instead
      # of giving up when the log does not start with a prompt.
      private def fork_session_preview(entry : Session::SessionEntry) : String
        prompt = ""
        File.each_line(entry.wire_path) do |line|
          next if line.strip.empty?
          begin
            parsed = JSON.parse(line)
          rescue JSON::ParseException
            next
          end
          if parsed["type"]?.to_s == "turn.prompt"
            prompt = parsed["data"]?.try(&.["prompt"]?).try(&.to_s) || ""
            break
          end
        end
        prompt = entry.title if prompt.strip.empty?
        prompt.gsub(/\s+/, " ").strip
      rescue File::Error
        entry.title
      end

      # `/fork go <id>` — switch the session into an existing fork sandbox.
      # `<id>` is the 1-based index from `/fork list`, the full branch name
      # (`h2code-<session-id>`) or the bare session id. The host callback
      # retargets the path-bound tools and the session cwd.
      private def cmd_fork_go(id : String) : Nil
        if @agent_busy
          emit_to_log(Message.new("error", H2code.t("ui.fork_busy")))
          return
        end
        infos = H2code::Worktree.list(@home)
        candidates = infos.select do |info|
          info.branch == id || info.branch == "#{H2code::Worktree::BRANCH_PREFIX}#{id}"
        end
        if candidates.empty? && (index = id.to_i?) && index >= 1 && (info = infos[index - 1]?)
          candidates << info
        end
        case candidates.size
        when 0
          emit_to_log(Message.new("error", H2code.t("ui.fork_go_not_found", id: id)))
        when 1
          info = candidates.first
          if cb = @on_fork_go
            cb.call(info.path)
            emit_to_log(Message.new("system", H2code.t("ui.fork_go_done", branch: info.branch, path: info.path)))
          else
            emit_to_log(Message.new("error", H2code.t("ui.fork_not_wired")))
          end
        else
          branches = candidates.map(&.branch).join(", ")
          emit_to_log(Message.new("error", H2code.t("ui.fork_go_ambiguous", id: id, branches: branches)))
        end
      end

      # `/fork clean` — remove fully merged, clean sandboxes; keep (and
      # report) the unmerged or dirty ones.
      private def cmd_fork_clean : Nil
        result = H2code::Worktree.clean(@home)
        lines = [H2code.t("ui.fork_clean_done", removed: result.removed.size, kept: result.kept.size)]
        result.removed.each { |path| lines << "  ✓ #{path}" }
        result.kept.each { |entry| lines << "  • #{entry}" }
        emit_to_log(Message.new("system", lines.join("\n")))
      end

      # `/fork forceclean` — remove EVERY sandbox, merged or not, dirty or
      # not, and unlink (never delete) the sessions that lived in them:
      # each linked session's `sandbox_folder` is cleared, so the session
      # survives and resumes in its plain checkout cwd. The sandbox the
      # current session works in is kept.
      private def cmd_fork_forceclean : Nil
        result = H2code::Worktree.forceclean(@home, skip: @work_dir)
        unlinked = Session::Lifecycle.new(@home).unlink_sandboxes(result.removed)
        lines = [H2code.t("ui.fork_forceclean_done",
          removed: result.removed.size, unlinked: unlinked, kept: result.kept.size)]
        result.removed.each { |path| lines << "  ✓ #{path}" }
        result.kept.each { |entry| lines << "  • #{entry}" }
        emit_to_log(Message.new("system", lines.join("\n")))
      end

      # `/merge` — inject a prompt asking the agent to fold the current
      # fork sandbox branch back into the original repository. When that
      # turn ends, `finish_pending_merge` removes the sandbox (if fully
      # merged) and retargets the tools back to the main checkout.
      private def cmd_merge : Nil
        if @agent_busy
          emit_to_log(Message.new("error", H2code.t("ui.merge_busy")))
          return
        end
        dir = @work_dir
        unless H2code::Worktree.fork_sandbox?(dir, @home)
          emit_to_log(Message.new("error", H2code.t("ui.merge_not_in_worktree")))
          return
        end
        main_repo = H2code::Worktree.main_repo(dir)
        branch = H2code::Worktree.current_branch(dir)
        unless main_repo && branch
          emit_to_log(Message.new("error", H2code.t("ui.merge_no_repo")))
          return
        end
        @pending_merge = H2code::Worktree::PendingMerge.new(dir, branch, main_repo)
        # The merge turn is the one sanctioned moment a fork session may
        # write into the original repository: lift the Sandbox write
        # confinement for this turn only (lowered at turn end).
        Sandbox.merge_active = true
        emit_to_log(Message.new("system", H2code.t("ui.merge_started", branch: branch, repo: main_repo)))
        deliver_external_prompt(merge_prompt(dir, branch, main_repo))
      end

      # The synthetic user message driving the merge turn.
      private def merge_prompt(worktree : String, branch : String, main_repo : String) : String
        <<-PROMPT
        You are working in an isolated sandbox clone at #{worktree} on branch "#{branch}". Merge this branch back into the original repository at #{main_repo}.

        Use the Bash tool with cwd="#{main_repo}" for every git command. Steps:
        1. Check git status and the current branch in the original repository.
        2. The sandbox is a standalone clone, so the branch does not exist in the original repository yet — bring it over with `git fetch #{worktree} +#{branch}:#{branch}`.
        3. Run `git merge #{branch} --no-edit`.
        4. If there are conflicts, resolve them carefully — the sandbox branch holds the feature work, the original branch may have moved on; preserve the intent of both sides — then commit.
        5. When the project has a test suite or build, run it and report the merge result.

        Do NOT delete the sandbox or the branch: cleanup happens automatically after this turn.
        PROMPT
      end

      # Called from the TurnEnd handler: fold the just-finished `/merge`
      # back into the session — auto-remove a fully merged sandbox and
      # switch the tools home, or keep it and tell the user why.
      private def finish_pending_merge : Nil
        # The merge turn is over — the fork-sandbox write confinement
        # holds again from here on, whether or not a merge ran.
        Sandbox.merge_active = false
        pm = @pending_merge
        return unless pm
        @pending_merge = nil
        begin
          if H2code::Worktree.branch_merged?(pm.main_repo, pm.branch)
            if H2code::Worktree.dirty?(pm.worktree)
              emit_to_log(Message.new("system", H2code.t("ui.merge_kept_dirty", path: pm.worktree)))
            elsif error = H2code::Worktree.remove(pm.main_repo, pm.worktree, pm.branch)
              emit_to_log(Message.new("error", H2code.t("ui.merge_remove_failed", error: error)))
            else
              @on_worktree_exit.try(&.call(pm.main_repo))
              emit_to_log(Message.new("system", H2code.t("ui.merge_done", branch: pm.branch, repo: pm.main_repo)))
            end
          else
            emit_to_log(Message.new("system", H2code.t("ui.merge_kept", branch: pm.branch, path: pm.worktree)))
          end
        rescue ex
          emit_to_log(Message.new("error", H2code.t("ui.merge_remove_failed", error: ex.message.to_s)))
        end
      end

      private def cmd_archive : Nil
        if @agent_busy
          emit_to_log(Message.new("error", H2code.t("ui.busy_archive")))
        elsif cb = @on_archive
          cb.call
          emit_to_log(Message.new("system", H2code.t("ui.session_archived")))
        else
          emit_to_log(Message.new("error", H2code.t("ui.archive_not_wired")))
        end
      end

      private def cmd_rename(args : String) : Nil
        if args.empty?
          emit_to_log(Message.new("system", H2code.t("ui.usage_rename")))
        elsif cb = @on_rename
          cb.call(args)
          emit_to_log(Message.new("system", H2code.t("ui.title_set", title: args)))
        else
          emit_to_log(Message.new("error", H2code.t("ui.rename_not_wired")))
        end
      end

      private def cmd_clear : Nil
        if @agent_busy
          emit_to_log(Message.new("error", H2code.t("ui.busy_clear")))
        else
          @on_clear.try(&.call)
          @messages.clear
          @media_store.clear
          @show_welcome = true
          emit_to_log(Message.new("system", H2code.t("ui.conversation_cleared")))
        end
      end

      private def cmd_compact : Nil
        if @agent_busy
          emit_to_log(Message.new("error", H2code.t("ui.busy_compact")))
        else
          emit_to_log(Message.new("system", H2code.t("ui.compacting")))
          @is_compacting = true
          @status = "Compacting..."
          start_spinner
          @dirty = true
          @on_compact.try(&.call)
        end
      end

      private def cmd_status : Nil
        stats = String.build do |s|
          s << "#{H2code.t("ui.status_model")}: #{@model}\n"
          s << "#{H2code.t("ui.permission_label")}: #{@permission_mode}\n"
          if @max_context_tokens > 0
            s << "#{H2code.t("ui.context_label")}: #{build_context_status.split(": ", 2)[1]? || ""}\n"
          else
            s << "#{H2code.t("ui.context_label")}: #{@context_percent.round(1)}%\n"
          end
          s << "#{H2code.t("ui.messages_label")}: #{@messages.size}\n"
          s << "#{H2code.t("ui.queue_label")}: #{@queue.size}\n"
        end
        emit_to_log(Message.new("system", stats.strip))
      end

      private def cmd_undo(args : String) : Nil
        if @agent_busy
          emit_to_log(Message.new("error", H2code.t("ui.cannot_undo_busy")))
        elsif args.strip.empty?
          open_undo_selector
        else
          count = args.strip.to_i? || 1
          @on_undo.try(&.call)
          emit_to_log(Message.new("system", H2code.t("ui.undo_last_count", count: count)))
        end
      end

      private def cmd_queue(args : String) : Nil
        if args.strip == "clear"
          @queue.clear
          emit_to_log(Message.new("system", H2code.t("ui.queue_cleared")))
        elsif @queue.empty?
          emit_to_log(Message.new("system", H2code.t("ui.queue_empty")))
        else
          preview = @queue.map_with_index { |qm, i| "  #{i + 1}. #{truncate_preview(qm.text)}" }.join("\n")
          emit_to_log(Message.new("system", H2code.t("ui.queue_listing", count: @queue.size, preview: preview, hint: queue_hint)))
        end
      end

      # /yolo on|off — toggle the persistent YOLO default. Beyond the current
      # session this flips several things at once via apply_permission_mode /
      # on_permission_mode_change: the live Permission::Manager, the plan-mode
      # permission reference, and the `permission.mode` default in config.json
      # (so h2code starts in yolo on every launch, no CLI flags needed).
      private def cmd_yolo(args : String) : Nil
        case args.strip.downcase
        when "on"
          apply_permission_mode("yolo")
          emit_to_log(Message.new("system", H2code.t("ui.yolo_on")))
        when "off"
          apply_permission_mode("manual")
          emit_to_log(Message.new("system", H2code.t("ui.yolo_off")))
        when ""
          state = @permission_mode == "yolo" ? "on" : "off"
          emit_to_log(Message.new("system", H2code.t("ui.yolo_state", state: state)))
        else
          emit_to_log(Message.new("error", H2code.t("ui.yolo_usage", args: args)))
        end
      end

      private def cmd_auto : Nil
        apply_permission_mode("auto")
      end

      private def cmd_manual : Nil
        apply_permission_mode("manual")
      end

      private def cmd_export_md(args : String) : Nil
        path = args.empty? ? "session-#{Time.utc.to_unix}.md" : args
        @on_export.try(&.call(path))
        emit_to_log(Message.new("system", H2code.t("ui.exported_to", path: path)))
      end

      private def cmd_add_dir(args : String) : Nil
        if args.empty?
          emit_to_log(Message.new("system", H2code.t("ui.usage_add_dir")))
        else
          path = File.expand_path(args.strip, @work_dir)
          if Dir.exists?(path)
            if @additional_dirs.includes?(path)
              emit_to_log(Message.new("system", H2code.t("ui.dir_already_added", path: path)))
            else
              @additional_dirs << path
              on_additional_dirs_change.try(&.call(@additional_dirs.dup))
              emit_to_log(Message.new("system",
                H2code.t("ui.added_directory", path: path, count: @additional_dirs.size)))
            end
          else
            emit_to_log(Message.new("error", H2code.t("ui.dir_not_found", path: path)))
          end
        end
      end

      private def cmd_theme(args : String) : Nil
        if args.empty?
          open_theme_selector
        elsif args == "dark"
          @theme = Theme.dark
          emit_to_log(Message.new("system", H2code.t("ui.theme_set", name: "dark")))
        elsif args == "light"
          @theme = Theme.light
          emit_to_log(Message.new("system", H2code.t("ui.theme_set", name: "light")))
        else
          emit_to_log(Message.new("error", H2code.t("ui.theme_unknown", name: args)))
        end
      end

      private def cmd_version : Nil
        version = H2code::VERSION
        build = H2code.build_date || "dev"
        emit_to_log(Message.new("system", "h2code #{version} (#{build})\nCrystal #{Crystal::VERSION}"))
      end

      private def cmd_upgrade : Nil
        emit_to_log(Message.new("system", H2code.t("ui.upgrade_checking")))
        @dirty = true
        render
        ok, msg = H2code::Upgrader.run
        H2code::Upgrader.record_check(nil)
        emit_to_log(Message.new(ok ? "system" : "error", msg))
      end

      # /cleanup — delete sessions and voice messages older than a picked
      # period. No args opens the period selector; a valid period runs
      # directly (e.g. `/cleanup month`).
      private def cmd_cleanup(args : String) : Nil
        period = args.strip.downcase
        if period.empty?
          open_cleanup_selector
        elsif H2code::Session::Cleanup.period_days(period)
          run_cleanup(period)
        else
          emit_to_log(Message.new("error", H2code.t("ui.cleanup_unknown_period", period: period)))
        end
      end

      private def run_cleanup(period : String) : Nil
        label = H2code.t("ui.cleanup_period_#{period}")
        emit_to_log(Message.new("system", H2code.t("ui.cleanup_running", period: label)))
        @dirty = true
        render
        cleanup = H2code::Session::Cleanup.new(@home)
        result = cleanup.run(period, skip_session_ids: [@session_id])
        msg = H2code.t("ui.cleanup_done",
          sessions: result.sessions_removed,
          voice: result.voice_files_removed,
          period: label)
        if result.sessions_skipped > 0
          msg += "\n#{H2code.t("ui.cleanup_skipped", count: result.sessions_skipped)}"
        end
        emit_to_log(Message.new("system", msg))
      end

      private def cmd_usage : Nil
        @usage_panel.show
        @input.drain_pending_enters
        @show_command_hints = false
        @dirty = true
      end

      private def cmd_copy : Nil
        last_assistant = @messages.reverse.find { |m| m.role == "assistant" }
        if last_assistant
          copy_to_clipboard(last_assistant.content)
          emit_to_log(Message.new("system", H2code.t("ui.copied")))
        else
          emit_to_log(Message.new("error", H2code.t("ui.no_assistant_to_copy")))
        end
      end

      private def cmd_permission(args : String) : Nil
        case args.strip.downcase
        when "manual", "auto", "yolo"
          apply_permission_mode(args.strip.downcase)
        when ""
          open_permission_selector
        else
          emit_to_log(Message.new("error", H2code.t("ui.mode_unknown", name: args)))
        end
      end

      private def cmd_sudo(args : String) : Nil
        arg = args.strip.downcase
        if arg.empty?
          open_sudo_selector
          return
        end
        case arg
        when "off"
          apply_sudo_mode(Tools::Bash::SudoMode::Off)
          emit_to_log(Message.new("system", H2code.t("ui.sudo_off")))
        when "request"
          apply_sudo_mode(Tools::Bash::SudoMode::Request)
          emit_to_log(Message.new("system", H2code.t("ui.sudo_request")))
        when "always"
          apply_sudo_mode(Tools::Bash::SudoMode::Always)
          emit_to_log(Message.new("system", H2code.t("ui.sudo_always")))
        else
          emit_to_log(Message.new("error", H2code.t("ui.sudo_usage", mode: args)))
        end
      end

      # Applies the sudo mode to the main Bash instance and persists it
      # app-wide (config.json) so it applies to every chat, not just this one.
      private def apply_sudo_mode(mode : Tools::Bash::SudoMode) : Nil
        @bash_tool.try(&.sudo_mode=(mode))
        @on_sudo_mode_change.try(&.call(mode.to_s.downcase))
      end

      # /bash — inspect and control the shell setup: which interpreter
      # executes commands, where bash lives (Windows), deep detection and a
      # manual path override. On Windows cmd.exe always executes commands;
      # the bash location is only advertised to the model so it can invoke
      # bash explicitly for POSIX-only tasks.
      private def cmd_bash(args : String) : Nil
        parts = args.split(' ', 2)
        sub = parts[0]? || ""
        rest = parts[1]?.try(&.strip) || ""

        case sub
        when "", "status"
          port = Tools::Tool::SHELL_PORT
          line = "Shell: #{port.name} (`#{port.program}`)"
          {% if flag?(:win32) %}
            win = port.as(Win32ShellPort)
            if (b = win.bash_reference)
              src = ShellPort.bash_path ? " (configured)" : " (auto-detected)"
              line += "\nbash: #{b}#{src}"
            else
              line += "\nbash: not found (use /bash detect or /bash patch <path>)"
            end
          {% end %}
          emit_to_log(Message.new("system", line))
        when "detect"
          {% if flag?(:win32) %}
            emit_to_log(Message.new("system", H2code.t("ui.bash_detecting")))
            spawn do
              path = Win32ShellPort.detect_bash
              if path
                ShellPort.bash_path = path
                @app_config.try do |cfg|
                  cfg.bash_available = path
                  cfg.save
                end
                emit_to_log(Message.new("system", "bash found and verified: #{path} (saved to config)"))
              else
                emit_to_log(Message.new("system",
                  "No working bash found. Commands run through cmd.exe; PowerShell is invocable " \
                  "via `powershell -NoProfile -Command \"...\"`. A path can be set manually: /bash patch <path-to-bash.exe>"))
              end
            end
          {% else %}
            emit_to_log(Message.new("system", "bash detection is Windows-only; on Unix bash resolves via PATH."))
          {% end %}
        when "patch"
          {% if flag?(:win32) %}
            if rest.empty?
              emit_to_log(Message.new("error", H2code.t("ui.bash_patch_usage")))
              return
            end
            unless File.file?(rest)
              emit_to_log(Message.new("error", H2code.t("ui.bash_not_a_file", path: rest)))
              return
            end
            ShellPort.bash_path = rest
            if cfg = @app_config
              cfg.bash_available = rest
              cfg.save
            end
            emit_to_log(Message.new("system", "bash path set: #{rest} (saved to config)"))
          {% else %}
            emit_to_log(Message.new("system", "bash path override is Windows-only; on Unix bash resolves via PATH."))
          {% end %}
        when "clear"
          {% if flag?(:win32) %}
            ShellPort.bash_path = nil
            if cfg = @app_config
              cfg.bash_available = nil
              cfg.save
            end
            emit_to_log(Message.new("system", "bash path override cleared"))
          {% else %}
            emit_to_log(Message.new("system", "bash path override is Windows-only; on Unix bash resolves via PATH."))
          {% end %}
        else
          emit_to_log(Message.new("error", H2code.t("ui.bash_usage", sub: sub)))
        end
      end

      private def cmd_effort(args : String) : Nil
        if args.empty?
          open_effort_selector
        elsif cb = @on_set_effort
          normalized = args.strip.downcase
          cb.call(normalized)
          emit_to_log(Message.new("system", H2code.t("ui.effort_set", name: normalized)))
        else
          emit_to_log(Message.new("system", H2code.t("ui.effort_not_wired")))
        end
      end

      # `/retry [<n>]` — show or set how many times a transient provider
      # failure (network drop, 429, 5xx) is retried before the turn fails.
      # The value is persisted in config (`agent.max_retries`).
      private def cmd_retry(args : String) : Nil
        current = @on_get_max_retries.try(&.call) || 3
        if args.empty?
          emit_to_log(Message.new("system", H2code.t("ui.retry_status", current: current)))
          return
        end
        val = args.strip.to_i?
        if val.nil? || val < 0 || val > 50
          emit_to_log(Message.new("error", H2code.t("ui.retry_invalid", current: current)))
          return
        end
        if cb = @on_set_max_retries
          cb.call(val)
          emit_to_log(Message.new("system", H2code.t("ui.retry_set", value: val)))
        else
          emit_to_log(Message.new("system", H2code.t("ui.retry_not_wired")))
        end
      end

      # `/refresh` — rotate the provider prompt-cache key: the next request
      # is sent under a fresh cache id, so the backend builds the context on
      # a new node instead of the stalled one. History is untouched.
      private def cmd_refresh : Nil
        if cb = @on_refresh_cache
          new_key = cb.call
          emit_to_log(Message.new("system", H2code.t("ui.refresh_cache_reset", {key: new_key[0...8]})))
        else
          emit_to_log(Message.new("error", H2code.t("ui.refresh_not_wired")))
        end
      end

      # `/nonstop [on|off]` — toggle nonstop mode: when a step ends without
      # tool calls but abnormally (the stream died without a terminal
      # finish_reason chunk, the output was cut at `length`, or the response
      # is entirely empty), the agent loop injects a "Continue please" nudge
      # and keeps the turn going. A genuine end_turn still stops normally.
      # Bare `/nonstop` turns it on; `/nonstop status` shows the state.
      # The setting is persisted in config (`agent.nonstop`).
      private def cmd_nonstop(args : String) : Nil
        arg = args.strip.downcase
        arg = "on" if arg.empty?
        case arg
        when "on", "off"
          desired = arg == "on"
          if cb = @on_set_nonstop
            cb.call(desired)
            emit_to_log(Message.new("system", H2code.t(desired ? "ui.nonstop_on" : "ui.nonstop_off")))
          else
            emit_to_log(Message.new("error", H2code.t("ui.nonstop_not_wired")))
          end
        when "status"
          current = @on_get_nonstop.try(&.call) || false
          state = current ? H2code.t("ui.plan_mode_on") : H2code.t("ui.plan_mode_off")
          emit_to_log(Message.new("system",
            H2code.t("ui.nonstop_status", state: state, finish: nonstop_finish_text)))
        else
          emit_to_log(Message.new("error", H2code.t("ui.nonstop_usage")))
        end
      end

      # Human-readable "was the terminating symbol received" line for
      # `/nonstop status`, from the agent's most recent step of the current
      # turn: "incomplete" means the stream died without a finish signal,
      # any other reason means one arrived. An empty reason means the first
      # step is either still in flight ("in progress") or never ran.
      private def nonstop_finish_text : String
        reason = @on_get_nonstop_finish.try(&.call) || ""
        return H2code.t("ui.nonstop_finish_pending") if reason.empty? && turn_in_flight?
        return H2code.t("ui.nonstop_finish_none") if reason.empty?
        return H2code.t("ui.nonstop_finish_missing") if reason == "incomplete"
        H2code.t("ui.nonstop_finish_received", reason: reason)
      end

      private def turn_in_flight? : Bool
        @on_get_nonstop_busy.try(&.call) || false
      end

      private def cmd_todos(args : String) : Nil
        todos = current_todos
        if todos.nil? || todos.empty?
          emit_to_log(Message.new("system", H2code.t("ui.no_todos")))
        elsif args.strip.downcase == "clear"
          @on_clear_todos.try(&.call)
          emit_to_log(Message.new("system", H2code.t("ui.todos_cleared")))
        else
          body = todos.map_with_index do |(title, status), i|
            marker = case status
                     when "done"        then "✓"
                     when "in_progress" then "▶"
                     else                    "○"
                     end
            "  #{i + 1}. #{marker} #{title}"
          end.join("\n")
          emit_to_log(Message.new("system", H2code.t("ui.todos_listing", count: todos.size, body: body)))
        end
      end

      private def cmd_debug : Nil
        if cb = @on_debug
          cb.call
        else
          emit_to_log(Message.new("error", "/debug is not wired up."))
        end
      end

      private def cmd_feedback(args : String) : Nil
        if args.strip.empty?
          emit_to_log(Message.new("system", H2code.t("ui.usage_feedback")))
        elsif cb = @on_feedback
          cb.call(args.strip)
          emit_to_log(Message.new("system", H2code.t("ui.feedback_sent")))
        else
          # Local fallback: stash the feedback so it can be retrieved later.
          feedback_path = File.join(@home, ".h2code", "feedback.log")
          Dir.mkdir_p(File.dirname(feedback_path)) rescue nil
          File.write(feedback_path, "[#{Time.utc.to_s("%Y-%m-%dT%H:%M:%SZ")}] #{args.strip}\n", mode: "a")
          emit_to_log(Message.new("system", H2code.t("ui.feedback_saved", path: feedback_path)))
        end
      end

      private def cmd_reload : Nil
        if cb = @on_reload
          cb.call
          emit_to_log(Message.new("system", H2code.t("ui.reloaded")))
        else
          emit_to_log(Message.new("error", H2code.t("ui.reload_not_wired")))
        end
      end

      private def cmd_web : Nil
        url = "https://www.kimi.com/code?session=#{URI.encode_path(@session_id)}"
        emit_to_log(Message.new("system", H2code.t("ui.web_url", url: url)))
      end

      # `/sync [on|off|code|status]` — cloud sync with the PWA. `on`
      # enables it in config.json, tells the running daemon to connect to
      # the relay (control socket) and prints the pairing QR; `off`
      # disables it and drops the daemon's relay connection. Bare `/sync`
      # acts as `/sync code` (current QR, no rotation). The h2code-remote
      # daemon is MANUAL-ONLY (2026-09-03): hcode never spawns or stops
      # it — the daemon is a separate service. Auth is code-only
      # (plans/QrAuth.md) — no email needed.
      private def cmd_sync(args : String) : Nil
        cfg = @app_config
        case args.strip.downcase
        when "on"
          unless cfg
            emit_to_log(Message.new("error", H2code.t("ui.config_not_loaded")))
            return
          end
          cfg.sync.enabled = true
          cfg.save
          emit_to_log(Message.new("system", H2code.t("ui.sync_on", detail: Remote::Sync.set_daemon_sync_mode("on"))))
          emit_to_log(Message.new("system", Remote::Sync.qr_banner(Remote::Sync.read_or_create_code, cfg.sync.relay_url)))
        when "off"
          cfg.try { |c| c.sync.enabled = false; c.save }
          emit_to_log(Message.new("system", H2code.t("ui.sync_off", detail: Remote::Sync.set_daemon_sync_mode("off"))))
        when "code", ""
          # Bare /sync = /sync code: QR of the current pairing code (no
          # rotation; a fresh code comes from `h2code sync resync` only).
          relay = cfg.try(&.sync.relay_url) || ""
          relay = Remote::Sync::DEFAULT_RELAY_URL if relay.empty?
          emit_to_log(Message.new("system", Remote::Sync.qr_banner(Remote::Sync.read_or_create_code, relay)))
        when "status"
          emit_to_log(Message.new("system", sync_status_message(cfg)))
        else
          emit_to_log(Message.new("error", H2code.t("ui.sync_usage")))
        end
      end

      private def sync_status_message(cfg) : String
        sync = cfg.try(&.sync) || Config::SyncConfig.new
        state = sync.enabled? ? "on" : "off"
        daemon = Remote::Sync.daemon_running? ? "running (#{Remote::Sync.bridge_url})" : "stopped"
        transfer = if st = Remote::Sync.daemon_sync_status
                     "Relay transfer: #{st[0]} (#{st[1] ? "uplink running" : "uplink stopped"})"
                   else
                     "Relay transfer: unknown (daemon not answering)"
                   end
        "Cloud sync: #{state}\nDaemon: #{daemon}\n#{transfer}\nRelay: #{sync.relay_url}"
      end

      private def cmd_settings : Nil
        settings = String.build do |s|
          s << "#{H2code.t("info.provider_label", name: @provider_name)}\n"
          s << "#{H2code.t("ui.status_model")}: #{@model}\n"
          s << "#{H2code.t("ui.permission_label")}: #{@permission_mode}\n"
          s << "#{H2code.t("ui.settings_theme")}: #{@theme.name}\n"
          effort = @on_get_effort.try(&.call) || "off"
          s << "#{H2code.t("ui.settings_effort")}: #{effort}\n"
          s << "Home: #{@home}\n"
          s << "Work dir: #{@work_dir}\n"
          s << "Git branch: #{@git_branch.empty? ? "(none)" : @git_branch}\n"
        end
        emit_to_log(Message.new("system", settings.strip))
      end

      # `/set [<key> [<value>]]` — show or change a config setting. The
      # key and value are validated against `Config::SETTING_SCHEMA`
      # (allowed keys, value types, enum members) before anything is
      # applied — a typo can never corrupt config.json. Token / GitLab
      # endpoint changes also reach the live CI service (same as the
      # token wizards); most other settings are read at startup —
      # `/reload` or a restart picks them up.
      private def cmd_set(args : String) : Nil
        tokens = args.strip.split(/\s+/).reject(&.empty?)
        cfg = @app_config
        if cfg.nil?
          emit_to_log(Message.new("error", H2code.t("ui.github_token_no_config")))
          return
        end
        case tokens.size
        when 0
          lines = Config::Config::SETTING_SCHEMA.map do |spec|
            "#{spec.key} = #{setting_display(cfg, spec)} (#{Config::Config.setting_type_hint(spec)})"
          end
          emit_to_log(Message.new("system",
            "#{H2code.t("ui.set_list_title")}\n#{lines.join('\n')}"))
        when 1
          if spec = Config::Config.setting_spec(tokens[0])
            emit_to_log(Message.new("system",
              H2code.t("ui.set_current", {key: spec.key, value: setting_display(cfg, spec)})))
          else
            emit_to_log(Message.new("error", unknown_setting_message(tokens[0])))
          end
        else
          key = tokens[0]
          raw = tokens.skip(1).join(" ").strip
          if (spec = Config::Config.setting_spec(key)).nil?
            emit_to_log(Message.new("error", unknown_setting_message(key)))
            return
          end
          value = Config::Config.parse_setting_value(spec, raw)
          if value.nil?
            # Token keys get a format-specific error that never echoes
            # the (secret) input; other keys show the generic message.
            msg = case key
                  when "github.token" then H2code.t("ui.github_token_invalid")
                  when "gitlab.token" then H2code.t("ui.gitlab_token_invalid")
                  else
                    H2code.t("ui.set_bad_value",
                      {key: key, value: raw, expected: Config::Config.setting_type_hint(spec)})
                  end
            emit_to_log(Message.new("error", msg))
            return
          end
          cfg.apply_setting(key, value)
          cfg.save
          apply_live_setting(key, value)
          emit_to_log(Message.new("system", H2code.t("ui.set_saved", {key: key})))
        end
      end

      # Display form of a setting's current value — secrets are masked,
      # empty values render as "()" so unset keys stay visible.
      private def setting_display(cfg : Config::Config, spec : Config::Config::SettingSpec) : String
        value = cfg.setting_value(spec.key)
        if spec.secret
          value.empty? ? "()" : mask_secret(value)
        else
          value.empty? ? "()" : value
        end
      end

      private def unknown_setting_message(key : String) : String
        H2code.t("ui.set_unknown_key",
          {key: key, keys: Config::Config::SETTING_SCHEMA.map(&.key).join(", ")})
      end

      # Settings whose live consumers update without a reload: the CI
      # observer service reads the tokens / endpoint directly; the agent
      # step cap is pushed to the running agent.
      private def apply_live_setting(key : String, value : String) : Nil
        case key
        when "agent.max_steps" then @on_set_max_steps.try(&.call(value.to_i))
        end
        if service = Tools::Ci.service.as?(Tools::Ci::LiveCiService)
          case key
          when "github.token"    then service.github_token = value
          when "gitlab.token"    then service.gitlab_token = value
          when "gitlab.endpoint" then service.gitlab_endpoint = value
          end
        end
      end

      # `/unlim` — shorthand for `/set agent.max_steps 9999`: lift the
      # agent step cap for long autonomous runs. Goes through the same
      # path as /set — persisted to config.json and pushed to the live
      # agent without a reload.
      private def cmd_unlim : Nil
        cfg = @app_config
        if cfg.nil?
          emit_to_log(Message.new("error", H2code.t("ui.github_token_no_config")))
          return
        end
        cfg.apply_setting("agent.max_steps", "9999")
        cfg.save
        apply_live_setting("agent.max_steps", "9999")
        emit_to_log(Message.new("system", H2code.t("ui.unlim_set", value: 9999)))
      end

      # Mirrors TS `handleInitCommand` → `session.init()`: defer any user
      # messages typed during the run, then send the AGENTS.md generation
      # prompt as a regular turn. The agent walks the repo (Bash, Read, Glob)
      # and writes AGENTS.md to the project root.
      private def cmd_init : Nil
        if @agent_busy
          emit_to_log(Message.new("error", H2code.t("ui.busy_init")))
        else
          @defer_user_messages = true
          emit_to_log(Message.new("system", H2code.t("ui.init_running")))
          @dirty = true
          spawn do
            begin
              start_turn(INIT_PROMPT)
            ensure
              @defer_user_messages = false
            end
          end
        end
      end

      # Mirrors TS `handleExportDebugZipCommand`: bundle the session records
      # (wire.jsonl, state.json), a small manifest (version / provider /
      # model / timestamps), and the global log into a tar.gz the user can
      # share for debugging. Falls back to printing the session dir path if
      # tar is unavailable.
      private def cmd_export_debug_zip : Nil
        path = export_debug_bundle
        if path
          emit_to_log(Message.new("system", H2code.t("ui.debug_bundle_exported", path: path)))
        else
          emit_to_log(Message.new("error", H2code.t("ui.debug_bundle_failed")))
        end
      end

      # Mirrors TS `showExperimentsPanel`: enumerate experimental flags and
      # their current state. h2code has no registry yet — flags are env-driven
      # (H2CODE_EXPERIMENTAL_<NAME>) plus the master switch
      # H2CODE_EXPERIMENTAL_FLAG=1. Surface the env so the user knows what is
      # on.
      private def cmd_experiments : Nil
        master = @app_config.try(&.experimental_flag)
        env_flags = ENV.keys.select { |k|
          k.starts_with?("H2CODE_EXPERIMENTAL_") && k != "H2CODE_EXPERIMENTAL_FLAG"
        }.sort!
        body = String.build do |s|
          s << "Master switch (H2CODE_EXPERIMENTAL_FLAG): #{master || "off"}\n"
          if env_flags.empty?
            s << "No individual experimental flags set.\n"
          else
            s << "Active flags:\n"
            env_flags.each do |k|
              s << "  #{k} = #{ENV[k]}\n"
            end
          end
          s << "\nFlags are read at startup; restart h2code after changing them."
        end
        emit_to_log(Message.new("system", body.strip))
      end

      # Subcommands: /mcp status, /mcp update [server], /mcp configure.
      # Bare /mcp defaults to status.
      private def cmd_mcp(args : String) : Nil
        sub = args.strip.split(/\s+/).reject(&.empty?)
        case sub[0]?
        when "update"
          server = sub[1]?
          msg = server ? "Refreshing MCP server '#{server}'..." : "Refreshing all MCP servers..."
          emit_to_log(Message.new("system", msg))
          if cb = @on_mcp_update
            cb.call(server)
          else
            emit_to_log(Message.new("error", H2code.t("ui.mcp_update_unavailable")))
          end
        when "configure"
          emit_to_log(Message.new("system", H2code.t("ui.mcp_config_hint")))
        when "help"
          emit_to_log(Message.new("system", MCP_HELP_TEXT))
        else
          # Default: show status.
          status = @on_mcp_status.try(&.call) ||
                   "MCP servers: not available in this run (no client wired)."
          emit_to_log(Message.new("system", status))
        end
      end

      private def cmd_login : Nil
        if cb = @on_login
          emit_to_log(Message.new("system", H2code.t("ui.oauth_starting")))
          cb.call
        else
          cfg_path = File.join(@home, ".h2code", "config.json")
          cred_path = File.join(@home, ".kimi-code", "credentials", "kimi-code.json")
          body = String.build do |s|
            s << "Interactive login is not available in this build.\n\n"
            s << "Manual authentication options:\n"
            s << "  1. Plain token setup (no OAuth device flow):\n"
            s << "       h2code token <TOKEN>\n"
            s << "     (stores provider.moonshot.api_key in #{cfg_path})\n"
            s << "  2. API key in config.json:\n"
            s << "       [provider.moonshot]\n"
            s << "       api_key = \"sk-...\"\n"
            s << "  3. OAuth credentials (JSON from kimi-code TS login):\n"
            s << "       #{cred_path}\n"
          end
          emit_to_log(Message.new("system", body.strip))
        end
      end

      private def cmd_logout : Nil
        if cb = @on_logout
          cb.call
          emit_to_log(Message.new("system", H2code.t("ui.logged_out")))
        else
          emit_to_log(Message.new("error", H2code.t("ui.logout_not_wired")))
        end
      end

      # `/init` — mirrors TS `DEFAULT_INIT_PROMPT`
      # (`packages/agent-core/src/profile/default/init.md`).
      INIT_PROMPT = <<-TEXT
        You are a software engineering expert with many years of programming experience. Please explore the current project directory to understand the project's architecture and main details.

        Task requirements:
        1. Analyze the project structure and identify key configuration files (such as pyproject.toml, package.json, Cargo.toml, shard.yml, etc.).
        2. Understand the project's technology stack, build process and runtime architecture.
        3. Identify how the code is organized and main module divisions.
        4. Discover project-specific development conventions, testing strategies, and deployment processes.

        After the exploration, do a thorough summary of your findings and write it to the `AGENTS.md` file in the project root, replacing the file's previous content. If the file already exists, read it first and carry forward whatever is still accurate — the result should be one coherent, up-to-date file, not an append.

        For your information, `AGENTS.md` is a file intended to be read by AI coding agents. Expect the reader of this file to know nothing about the project.

        You should compose this file according to the actual project content. Do not make any assumptions or generalizations. Ensure the information is accurate and useful. You must use the natural language that is mainly used in the project's comments and documentation.

        Popular sections that people usually write in `AGENTS.md` are:

        - Project overview
        - Build and test commands
        - Code style guidelines
        - Testing instructions
        - Security considerations
      TEXT

      private def cmd_memory : Nil
        report = @profiler.try(&.format_report) ||
                 "Memory profiler not available in this mode."
        emit_to_log(Message.new("system", report))
      end

      private def cmd_telemetry(args : String) : Nil
        case args.strip.downcase
        when "on"
          @telemetry.enabled = true
          emit_to_log(Message.new("system", H2code.t("ui.telemetry_on")))
        when "off"
          @telemetry.enabled = false
          emit_to_log(Message.new("system", H2code.t("ui.telemetry_off")))
        when ""
          state = @telemetry.enabled? ? H2code.t("ui.telemetry_on_label") : H2code.t("ui.telemetry_off_label")
          counters = @telemetry.counter_names.map do |name|
            flag = @telemetry.counter_enabled?(name) ? "✓" : "✗"
            "  #{flag} #{name}"
          end.join("\n")
          emit_to_log(Message.new("system", H2code.t("ui.telemetry_status", state: state, counters: counters)))
        else
          emit_to_log(Message.new("error", H2code.t("ui.telemetry_usage")))
        end
      end

      # Sets the default voice-message language ("auto" = server-side
      # detection, which can misfire on short/noisy clips). Sent to
      # soroka-server with every transcription request.
      private def cmd_voicelang(args : String) : Nil
        lang = args.strip.downcase
        case lang
        when ""
          current = @app_config.try(&.transcription.language) || "auto"
          emit_to_log(Message.new("system",
            "Voice language: #{current}\nUsage: /voicelang <code|auto>  (e.g. ru, en, uk)"))
        when "auto"
          if cfg = @app_config
            cfg.transcription.language = "auto"
            cfg.save
          end
          emit_to_log(Message.new("system", H2code.t("ui.voicelang_auto")))
        when /^[a-z]{2}(-[a-z]{2})?$/
          if cfg = @app_config
            cfg.transcription.language = lang
            cfg.save
          end
          emit_to_log(Message.new("system", H2code.t("ui.voicelang_set", lang: lang)))
        else
          emit_to_log(Message.new("error", H2code.t("ui.voicelang_usage")))
        end
      end

      private def cmd_sounds(args : String) : Nil
        case args.strip.downcase
        when "on"
          if cfg = @app_config
            cfg.notifications.sound_enabled = true
            if disp = @notify_dispatcher
              unless disp.player
                disp.player = Notify::Player.new(
                  done_path: cfg.notifications.sound_done,
                  alert_path: cfg.notifications.sound_input_required,
                  working_path: cfg.notifications.sound_working,
                  volume: cfg.notifications.sound_volume,
                )
              end
            end
            cfg.save
          end
          emit_to_log(Message.new("system", H2code.t("ui.sounds_on")))
        when "off"
          if cfg = @app_config
            cfg.notifications.sound_enabled = false
            if disp = @notify_dispatcher
              disp.player = nil
            end
            cfg.save
          end
          emit_to_log(Message.new("system", H2code.t("ui.sounds_off")))
        when ""
          enabled = @app_config.try(&.notifications.sound_enabled?) || false
          volume = @app_config.try(&.notifications.sound_volume) || 70
          state = H2code.t(enabled ? "ui.sounds_on_label" : "ui.sounds_off_label")
          emit_to_log(Message.new("system", H2code.t("ui.sounds_status", state: state, volume: volume)))
        else
          emit_to_log(Message.new("error", H2code.t("ui.sounds_usage")))
        end
      end

      # Toggle the startup tip shown under the welcome box. Toggling also
      # applies immediately while the welcome box is still visible (the tip
      # lives in the log cache, so it must be invalidated).
      private def cmd_tips(args : String) : Nil
        case args.strip.downcase
        when "on"
          if cfg = @app_config
            cfg.show_tips = true
            cfg.save
          end
          @startup_tip = H2code::Tips.random_tip(I18n.resolve_locale(@app_config.try(&.language)))
          @log_cache_dirty = true
          emit_to_log(Message.new("system", H2code.t("ui.tip_on")))
        when "off"
          if cfg = @app_config
            cfg.show_tips = false
            cfg.save
          end
          @startup_tip = nil
          @log_cache_dirty = true
          emit_to_log(Message.new("system", H2code.t("ui.tip_off")))
        when ""
          enabled = @app_config.try(&.show_tips?) || false
          state = H2code.t(enabled ? "ui.tip_on_label" : "ui.tip_off_label")
          emit_to_log(Message.new("system", H2code.t("ui.tip_status", state: state)))
        else
          emit_to_log(Message.new("error", H2code.t("ui.tip_usage")))
        end
      end

      private def cmd_volume(args : String) : Nil
        val = args.strip.to_i?
        if val.nil? || val < 0 || val > 100
          current = @app_config.try(&.notifications.sound_volume) || 70
          emit_to_log(Message.new("error", H2code.t("ui.volume_invalid", current: current)))
          return
        end
        if cfg = @app_config
          cfg.notifications.sound_volume = val
          # Update the live player if it currently exists.
          if player = @notify_dispatcher.try(&.player)
            player.volume = val
          end
          cfg.save
        end
        emit_to_log(Message.new("system", H2code.t("ui.volume_set", value: val)))
      end

      # `/github [status|token [clear]]` — GitHub integration settings.
      # `status` (the default) reports whether a token is configured;
      # `token` starts a small wizard that collects a personal access token
      # via the input box and saves it to config `github.token`;
      # `token clear` removes it.
      private def cmd_github(args : String) : Nil
        sub = args.strip.split(/\s+/).reject(&.empty?)
        case sub[0]?
        when nil, "", "status"
          emit_to_log(Message.new("system", github_status_message))
        when "token"
          case sub[1]?
          when nil, ""
            start_github_token_wizard
          when "clear", "remove", "off"
            clear_github_token
          else
            emit_to_log(Message.new("error", H2code.t("ui.usage_github")))
          end
        else
          emit_to_log(Message.new("error", H2code.t("ui.usage_github")))
        end
      end

      private def github_status_message : String
        token = @app_config.try(&.github_token) || ""
        body = token.empty? ? H2code.t("ui.github_token_not_set") : H2code.t("ui.github_token_set", masked: mask_secret(token))
        unless ENV["GITHUB_TOKEN"]?.nil? && ENV["GH_TOKEN"]?.nil?
          body += "\n#{H2code.t("ui.github_token_env_override")}"
        end
        body
      end

      # Short recognisable mask for status output: the token prefix (its
      # type, e.g. ghp_/github_pat_) plus fixed dots — never the secret.
      private def mask_secret(secret : String) : String
        "#{secret[0, {4, secret.size}.min]}#{"•" * 8}"
      end

      # Open the token wizard: the editor collects the pasted token (Enter
      # saves, Esc cancels). Mirrors the setup wizard's input-box flow.
      private def start_github_token_wizard : Nil
        unless @app_config
          emit_to_log(Message.new("error", H2code.t("ui.github_token_no_config")))
          return
        end
        @github_token_mode = true
        @status = H2code.t("ui.github_token_entering")
        @editor.clear
        @show_command_hints = false
        emit_to_log(Message.new("system", H2code.t("ui.github_wizard_intro")))
        @dirty = true
      end

      # Save the token collected by the wizard: config `github.token` plus
      # the live Ci service, so CI observers switch to direct api.github.com
      # polling without a restart. Echo is masked like the setup wizard.
      private def submit_github_token(text : String) : Nil
        token = text.strip
        emit_to_log(Message.new("user", "#{"•" * {token.size, 8}.min}"))
        if token.empty?
          exit_github_token_wizard
          emit_to_log(Message.new("error", H2code.t("ui.github_token_empty")))
          return
        end
        unless Config::Config.valid_github_token?(token)
          # Garbage instead of the expected format: keep the wizard open
          # so the correct token can be pasted right away (Esc cancels).
          emit_to_log(Message.new("error", H2code.t("ui.github_token_invalid")))
          return
        end
        exit_github_token_wizard
        if cfg = @app_config
          cfg.github_token = token
          cfg.save
        end
        if service = Tools::Ci.service.as?(Tools::Ci::LiveCiService)
          service.github_token = token
        end
        emit_to_log(Message.new("system", H2code.t("ui.github_token_saved")))
      end

      private def cancel_github_token_wizard : Nil
        exit_github_token_wizard
        emit_to_log(Message.new("system", H2code.t("ui.github_token_cancelled")))
      end

      private def exit_github_token_wizard : Nil
        @github_token_mode = false
        @status = ""
        @editor.clear
        @show_command_hints = false
        @dirty = true
      end

      # Remove the token from config and the live Ci service. Env vars
      # (GITHUB_TOKEN / GH_TOKEN) still apply on the next launch.
      private def clear_github_token : Nil
        cfg = @app_config
        unless cfg
          emit_to_log(Message.new("error", H2code.t("ui.github_token_no_config")))
          return
        end
        cfg.github_token = ""
        cfg.save
        if service = Tools::Ci.service.as?(Tools::Ci::LiveCiService)
          service.github_token = ""
        end
        emit_to_log(Message.new("system", H2code.t("ui.github_token_cleared")))
      end

      # `/gitlab [status|token [clear]]` — GitLab integration settings.
      # `status` (the default) reports whether a token is configured;
      # `token` starts the same wizard as /github token and saves to config
      # `gitlab.token`; `token clear` removes it.
      private def cmd_gitlab(args : String) : Nil
        sub = args.strip.split(/\s+/).reject(&.empty?)
        case sub[0]?
        when nil, "", "status"
          emit_to_log(Message.new("system", gitlab_status_message))
        when "token"
          case sub[1]?
          when nil, ""
            start_gitlab_token_wizard
          when "clear", "remove", "off"
            clear_gitlab_token
          else
            emit_to_log(Message.new("error", H2code.t("ui.usage_gitlab")))
          end
        else
          emit_to_log(Message.new("error", H2code.t("ui.usage_gitlab")))
        end
      end

      private def gitlab_status_message : String
        token = @app_config.try(&.gitlab_token) || ""
        body = token.empty? ? H2code.t("ui.gitlab_token_not_set") : H2code.t("ui.gitlab_token_set", masked: mask_secret(token))
        unless ENV["GITLAB_TOKEN"]?.nil? && ENV["GITLAB_PRIVATE_TOKEN"]?.nil?
          body += "\n#{H2code.t("ui.gitlab_token_env_override")}"
        end
        body
      end

      # Open the GitLab token wizard: same editor flow as /github token.
      private def start_gitlab_token_wizard : Nil
        unless @app_config
          emit_to_log(Message.new("error", H2code.t("ui.gitlab_token_no_config")))
          return
        end
        @gitlab_token_mode = true
        @status = H2code.t("ui.gitlab_token_entering")
        @editor.clear
        @show_command_hints = false
        emit_to_log(Message.new("system", H2code.t("ui.gitlab_wizard_intro")))
        @dirty = true
      end

      # Save the token collected by the wizard: config `gitlab.token` plus
      # the live Ci service, so GitLab observers switch to authenticated API
      # polling without a restart. Echo is masked like the GitHub wizard.
      private def submit_gitlab_token(text : String) : Nil
        token = text.strip
        emit_to_log(Message.new("user", "#{"•" * {token.size, 8}.min}"))
        if token.empty?
          exit_gitlab_token_wizard
          emit_to_log(Message.new("error", H2code.t("ui.gitlab_token_empty")))
          return
        end
        unless Config::Config.valid_gitlab_token?(token)
          # Garbage instead of the expected format: keep the wizard open
          # so the correct token can be pasted right away (Esc cancels).
          emit_to_log(Message.new("error", H2code.t("ui.gitlab_token_invalid")))
          return
        end
        exit_gitlab_token_wizard
        if cfg = @app_config
          cfg.gitlab_token = token
          cfg.save
        end
        if service = Tools::Ci.service.as?(Tools::Ci::LiveCiService)
          service.gitlab_token = token
        end
        emit_to_log(Message.new("system", H2code.t("ui.gitlab_token_saved")))
      end

      private def cancel_gitlab_token_wizard : Nil
        exit_gitlab_token_wizard
        emit_to_log(Message.new("system", H2code.t("ui.gitlab_token_cancelled")))
      end

      private def exit_gitlab_token_wizard : Nil
        @gitlab_token_mode = false
        @status = ""
        @editor.clear
        @show_command_hints = false
        @dirty = true
      end

      # Remove the token from config and the live Ci service. Env vars
      # (GITLAB_TOKEN / GITLAB_PRIVATE_TOKEN) still apply on the next launch.
      private def clear_gitlab_token : Nil
        cfg = @app_config
        unless cfg
          emit_to_log(Message.new("error", H2code.t("ui.gitlab_token_no_config")))
          return
        end
        cfg.gitlab_token = ""
        cfg.save
        if service = Tools::Ci.service.as?(Tools::Ci::LiveCiService)
          service.gitlab_token = ""
        end
        emit_to_log(Message.new("system", H2code.t("ui.gitlab_token_cleared")))
      end

      # `/ci [<commit>]` — manually start the CI observer; `/ci check
      # [<commit>]` is the same thing spelled out. `<commit>` is anything
      # `git rev-parse` resolves (full/short SHA, branch, tag); without it
      # the current HEAD is observed. From there the flow is the automatic
      # one: a wait line in the active zone while pending, a log line
      # (+ agent notification on failure) when CI finishes.
      private def cmd_ci(args : String) : Nil
        svc = Tools::Ci.service
        if svc.nil?
          emit_to_log(Message.new("error", H2code.t("ui.ci_unavailable")))
          return
        end
        tokens = args.strip.split(/\s+/)
        case tokens.first?
        when "type"
          cmd_ci_type(tokens.skip(1))
          return
        when "check"
          ref = tokens.skip(1).join(" ").strip
        else
          ref = args.strip
        end
        # Same eligibility gate as the automatic push detection, so a repo
        # without CI never gets a stuck wait line.
        if svc.is_a?(Tools::Ci::LiveCiService) && svc.repo_info(@work_dir).nil?
          emit_to_log(Message.new("error", H2code.t("ui.ci_not_eligible")))
          return
        end
        sha = if ref.empty?
                svc.head_sha(@work_dir)
              else
                resolve_commit_sha(ref)
              end
        if sha.nil?
          emit_to_log(Message.new("error",
            ref.empty? ? H2code.t("ui.ci_not_eligible") : H2code.t("ui.ci_bad_commit", ref: ref)))
          return
        end
        if svc.observe(sha, @work_dir)
          short = svc.observer_for(sha).try(&.short_sha) || sha[0, Math.min(7, sha.size)]
          emit_to_log(Message.new("system", H2code.t("ui.ci_started", sha: short)))
        else
          emit_to_log(Message.new("error", H2code.t("ui.ci_not_eligible")))
        end
      end

      # `/ci type <gitlab|github> [host]` — persist a CI provider binding
      # in ci.json: the urls section pins this repository, the hosts
      # section makes every repository from that host auto-detect as the
      # provider (so a self-hosted GitLab needs no gitlab.endpoint config).
      # The host is inferred from the repo's remotes — the one remote that
      # is not the other provider's builtin host — or given explicitly when
      # several candidates exist. `/ci type` alone lists the effective
      # binding per remote.
      private def cmd_ci_type(tokens : Array(String)) : Nil
        svc = Tools::Ci.service.as?(Tools::Ci::LiveCiService)
        if svc.nil?
          emit_to_log(Message.new("error", H2code.t("ui.ci_unavailable")))
          return
        end
        urls = svc.remote_urls(@work_dir)
        if tokens.empty?
          if urls.empty?
            emit_to_log(Message.new("error", H2code.t("ui.ci_type_no_remotes")))
          else
            lines = urls.map do |url|
              provider = svc.bindings.provider_for_url(url)
                .try(&.to_s.downcase) || H2code.t("ui.ci_type_auto")
              "#{url} → #{provider}"
            end
            emit_to_log(Message.new("system",
              "#{H2code.t("ui.ci_type_list")}\n#{lines.join('\n')}\n#{H2code.t("ui.ci_type_allowed")}"))
          end
          return
        end
        provider_name = tokens.first.downcase
        provider = case provider_name
                   when "gitlab" then Tools::Ci::Provider::Gitlab
                   when "github" then Tools::Ci::Provider::Github
                   else
                     emit_to_log(Message.new("error",
                       H2code.t("ui.ci_type_bad_provider", provider: tokens.first)))
                     return
                   end
        host = tokens[1]?
        if host.nil?
          other_builtin = provider.gitlab? ? "github.com" : "gitlab.com"
          other = provider.gitlab? ? Tools::Ci::Provider::Github : Tools::Ci::Provider::Gitlab
          candidates = urls.compact_map { |u| Tools::Ci.remote_host(u).try(&.downcase) }
          candidates.uniq!
          candidates.reject! { |h| h == other_builtin || svc.bindings.provider_for_host(h) == other }
          case candidates.size
          when 1
            host = candidates.first
          when 0
            emit_to_log(Message.new("error",
              H2code.t("ui.ci_type_no_candidate", provider: provider_name)))
            return
          else
            emit_to_log(Message.new("error", H2code.t("ui.ci_type_ambiguous",
              provider: provider_name, hosts: candidates.join(", "))))
            return
          end
        else
          host = host.downcase
        end
        bound_urls = urls.select { |u| Tools::Ci.remote_host(u).try(&.downcase) == host }
        svc.bind_provider(@work_dir, host, bound_urls, provider)
        emit_to_log(Message.new("system",
          H2code.t("ui.ci_type_bound", host: host, provider: provider_name)))
      end

      # Full 40-hex SHA of a user-supplied revision, or nil when it does not
      # resolve to a commit in the repository at the session cwd. The ref is
      # passed to git as a single argv entry — never through a shell.
      private def resolve_commit_sha(ref : String) : String?
        out_io = IO::Memory.new
        code = Process.run("git", ["-C", @work_dir, "rev-parse", "#{ref}^{commit}"],
          output: out_io, error: Process::Redirect::Close).exit_code
        sha = out_io.to_s.strip.lines.first?.try(&.strip) || ""
        return nil if code != 0 || sha.size != 40 || sha =~ /[^0-9a-f]/
        sha
      rescue ex : File::NotFoundError | IO::Error
        nil
      end
    end
  end
end
