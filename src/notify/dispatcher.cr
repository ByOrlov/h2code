require "genagent/notify/config"

module H2code
  module Notify
    # The Config struct lives in the genagent shard (it is part of the shared
    # config.json schema); the host runtime keeps the historical
    # `H2code::Notify::Config` spelling via this alias.
    alias Config = GenAgent::Notify::Config

    # Fan-out + per-channel gating. Holds the optional Terminal, Player, and
    # Webhook instances and is called once per transition. Respects per-channel
    # `enabled` flags and the global master switch (off = the whole subsystem
    # is inert). `StatusTracker#transition!` calls `on_transition` directly, so
    # the agent loop itself stays unaware of channels.
    class Dispatcher
      @config : Notify::Config
      @terminal : TerminalChannel?
      # Player is mutable at runtime: `/sounds on` sets it, `/sounds off` nils
      # it out. When nil, the whole sound channel is inert — no Player object
      # exists in memory.
      getter player : Player?

      # Replace the player at runtime. Pass nil to fully release the player
      # (used by `/sounds off`).
      def player=(p : Player?) : Player?
        @player = p
      end

      @webhook : Webhook?

      def initialize(@config : Notify::Config = Notify::Config.default,
                     @terminal : TerminalChannel? = nil,
                     @player : Player? = nil,
                     @webhook : Webhook? = nil)
      end

      # Build a dispatcher from a Notify::Config, constructing only the channels
      # that are enabled. Disabled channels stay nil → no allocation/fork.
      def self.from_config(config : Notify::Config, output : IO = STDOUT) : Dispatcher
        terminal = nil
        player = nil
        webhook = nil

        if config.enabled? && config.terminal_enabled?
          terminal = TerminalChannel.new(output, config.condition)
        end
        if config.enabled? && config.sound_enabled?
          player = Player.new(
            done_path: config.sound_done,
            alert_path: config.sound_input_required,
            working_path: config.sound_working,
            volume: config.sound_volume,
          )
        end
        if config.enabled? && config.webhook_enabled? && !config.webhook_url.empty?
          webhook = Webhook.new(
            url: config.webhook_url,
            method: config.webhook_method,
            headers: config.webhook_headers,
            secret: config.webhook_secret,
            timeout_ms: config.webhook_timeout_ms,
          )
        end

        new(config, terminal, player, webhook)
      end

      def on_transition(payload : Transition) : Nil
        return unless @config.enabled?

        # Terminal: only user-facing transitions (done, input_required).
        # `turn_started` is intentionally silent on the terminal channel.
        if t = @terminal
          case payload.event
          when "turn_done"
            t.notify(payload.event, payload.title, payload.body)
          when "input_required"
            t.notify(payload.event, payload.title, payload.body)
          end
        end

        # Sound: done + input_required + optional working.
        @player.try(&.play_for(payload.event))

        # Webhook: every transition the plan lists (started, done, input_required).
        case payload.event
        when "turn_started", "turn_done", "input_required"
          @webhook.try(&.fire(payload))
        end
      end
    end
  end
end
