require "genagent/i18n"

module H2code
  # The i18n layer (module, embedded locale YAML, the `t` shortcut) lives in
  # the genagent shard. This shim keeps the historical `H2code::I18n` /
  # `H2code.t` entry points working for host code (tui, tg_bot) without
  # touching call sites.
  alias I18n = GenAgent::I18n

  def self.t(key : String, **kwargs) : String
    GenAgent.t(key, **kwargs)
  end

  def self.t(key : String, params : Hash | NamedTuple | Nil = nil) : String
    GenAgent.t(key, params)
  end
end