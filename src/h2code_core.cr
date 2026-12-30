# Namespace bridge: the agent core now lives in the genagent shard. Host
# code (tui, tg_bot, acp, plugin, setup, remote, …) keeps referring to core
# modules through the historical `H2code::` names — these aliases map them
# to the shard without touching call sites.
#
# Require this file from every program entry point that uses core types
# (src/h2code.cr, src/tg_bot/main.cr, spec/spec_helper.cr, bin/mock*.cr).
require "genagent/config/config"
require "genagent/context/memory"
require "genagent/duration_format" # top-level `DurationFormat` module — no alias needed
require "genagent/exception_handler"
require "genagent/hooks/engine"
require "genagent/home_port"
require "genagent/llm/http_transport"
require "genagent/llm/provider"
require "genagent/loop/agent"
require "genagent/mcp/types"
require "genagent/permission/manager"
require "genagent/profiled_memory"
require "genagent/process_port"
require "genagent/prompt/system_prompt"
require "genagent/sandbox"
require "genagent/session/store"
require "genagent/shell_port"
require "genagent/sync"
require "genagent/tools/registry"
require "genagent/version_compare"
require "genagent/worktree"

module H2code
  # Host configuration of the shard seam: the agent name. Everything
  # brand-scoped in genagent derives from it — product name in prompts, env
  # namespace `H2CODE_*` (incl. `H2CODE_HOME`), data dir `~/.h2code`, fork
  # branch prefix `h2code-`, remote `h2code-main`, skill tag. Executed at
  # load time — every host program requires this file before resolving any
  # path or env var.
  GenAgent::Brand.configure("H2Code")

  alias Tools = GenAgent::Tools
  alias LLM = GenAgent::LLM
  alias Loop = GenAgent::Loop
  alias Session = GenAgent::Session
  alias Context = GenAgent::Context
  alias Permission = GenAgent::Permission
  alias Prompt = GenAgent::Prompt
  alias Config = GenAgent::Config
  alias Mcp = GenAgent::Mcp
  alias Hooks = GenAgent::Hooks
  alias HomePort = GenAgent::HomePort
  alias ProcessPort = GenAgent::ProcessPort
  alias ShellPort = GenAgent::ShellPort

  # Windows-only shell adapter: /bash uses it for the bash-detection seam
  # (`bash_reference`, `detect_bash`). The shard defines the class only in
  # win32 builds (shell_port/win32.cr is skip_file'd on other targets), so
  # the alias is platform-gated the same way.
  {% if flag?(:win32) %}
    alias Win32ShellPort = GenAgent::Win32ShellPort
  {% end %}
  alias Sandbox = GenAgent::Sandbox
  alias Worktree = GenAgent::Worktree
  alias Sync = GenAgent::Sync
  alias ExceptionHandler = GenAgent::ExceptionHandler
  alias HttpTransport = GenAgent::HttpTransport
  alias VersionCompare = GenAgent::VersionCompare
  alias ProfiledMemory = GenAgent::ProfiledMemory
  alias RamTracer = GenAgent::RamTracer
end