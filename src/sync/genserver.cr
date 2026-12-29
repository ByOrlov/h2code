# Actor core for the Sync discipline: a mini-OTP GenServer on Crystal fibers.
#
# Why it exists: the concurrency audit that followed the 0f9bcd1 race fix
# found six recurring bug classes, all of them hand-rolled protocols on top
# of raw rendezvous channels: send to a receiver that left via timeout/abort
# (parked sender forever), close under a parked receiver (Channel::ClosedError),
# publish-before-finalize status windows, check-then-act on hashes shared
# across fibers, lost wakeups on busy flags, and mispaired request/response
# channels. An actor with an unbounded mailbox and timeout-aware call/cast
# makes those classes unexpressible: send never blocks, there is no close
# to race against, state belongs to one fiber, and a late reply is dropped,
# never parked.
#
# Deliberate divergences from Elixir/OTP, dictated by the runtime:
#   * no process isolation and no fibers#kill, so "let it crash" becomes
#     "contain it": a raising handler replies ServerError and the actor
#     keeps serving (a dead actor would only be discoverable by timeout);
#     a raising cast has no caller to reply to, so it is logged to stderr
#     and the actor keeps serving;
#   * no links/supervisors — callers observe a stopped actor via DownError;
#   * fibers cannot be killed, but they CAN be asked to stop: stop() closes
#     a cancel token that cooperative handlers poll via #cancelled? and
#     unwind at their next safe point;
#   * stop() fails every pending call with DownError, because a handler
#     that never polls #cancelled? (or sits in blocking IO, where a flag
#     check cannot run) would otherwise hold its callers forever.
#
# Requests still execute even when the caller times out (same as Elixir) —
# `call` timeout is a patience limit, not a cancellation.
#
# Start contract: `initialize` never spawns — the actor fiber only comes
# to life through `.start` (class method: new + spawn). Subclasses must
# still call `super()` in their own `initialize`, but setup can no longer
# race the fiber even under --preview_mt: the object is not an actor
# until `.start` runs. `call`/`cast` before `.start` raise
# `NotStartedError` instead of hanging on a fiber that does not exist.
# Heavy setup that cannot run in a constructor belongs in
# `handle_continue`, which the actor fiber runs before the first mailbox
# item.
#
# Extraction note: this file imports only ./slot — genserver.cr + slot.cr
# are the self-contained unit for a standalone sync shard.
require "./slot"

module H2code
  module Sync
    # `call` outlived its patience. The request may still execute later.
    class TimeoutError < ::Exception
    end

    # The actor is stopped (or died): nothing will answer, now or ever.
    class DownError < ::Exception
    end

    # `call`/`cast` reached an actor that was never `.start`ed — loud
    # instead of the old silent hang on a fiber that does not exist.
    class NotStartedError < ::Exception
    end

    # `.start` was given a name another live actor already holds.
    class NameTakenError < ::Exception
      getter name : String

      def initialize(@name : String)
        super("GenServer name '#{@name}' is already taken")
      end
    end

    # `handle_call` raised. `#error` is the original exception; the actor
    # itself keeps serving.
    class ServerError < ::Exception
      getter error : Exception

      def initialize(@server : String, @error : Exception)
        super("GenServer #{@server} failed: #{@error.message}")
      end
    end

    # Common anchor for every actor. Crystal's root Reference/Object
    # cannot be used as a type argument or instance variable (the
    # compiler rejects them as storage types), so the name registry
    # needs a concrete storable supertype to hold.
    abstract class Actor
    end

    # Shared name registry — a tiny stand-in for Elixir's local name
    # registration: an actor started with `name:` is findable via
    # `GenServer.whereis` until its fiber exits. No distribution, no
    # via-tuples, no global names.
    module Registry
      SERVERS = {} of String => Actor
      LOCK    = Mutex.new

      def self.register(name : String, server : Actor) : Nil
        LOCK.synchronize do
          if SERVERS.has_key?(name)
            raise NameTakenError.new(name)
          end
          SERVERS[name] = server
        end
      end

      def self.whereis(name : String) : Actor?
        LOCK.synchronize { SERVERS[name]? }
      end

      # Removes the name only if the current holder is *server* — a
      # late exit of a replaced actor must not unregister its successor.
      def self.unregister(name : String, server : Actor) : Nil
        LOCK.synchronize do
          SERVERS.delete(name) if SERVERS[name]? === server
        end
      end
    end

    # `Cont` types the token handed to `handle_continue`; actors that do
    # not use the deferred-init hook pass `Nil`.
    abstract class GenServer(Req, Rep, Cont) < Actor
      DEFAULT_TIMEOUT = 5.seconds
      STOP_TIMEOUT    = 5.seconds

      # A caller's waiter: either the reply value or an exception to raise
      # (ServerError from the handler, DownError from a stop/crash).

      # One mailbox item. `slot` is nil for casts, `quit` ends the actor.
      private class Envelope(ReqT, RepT)
        getter request : ReqT?
        getter slot : Slot(RepT | Exception)?
        getter quit : Bool

        def initialize(@request : ReqT?, @slot : Slot(RepT | Exception)?, @quit : Bool = false)
        end
      end

      @mailbox = Deque(Envelope(Req, Rep | Exception)).new
      @pending = {} of UInt64 => Slot(Rep | Exception)
      # Buffered(1) wakeup with non-blocking sends — the write_queue @signal
      # pattern: a producer never blocks on the signal, and a full buffer
      # means an unconsumed signal already guarantees a drain pass.
      @wake = ::Channel(Nil).new(1)
      @exit_slot = Slot(Nil).new
      # Cooperative cancel token: closed by stop(), polled by handlers via
      # #cancelled?. A closed Slot IS the flag — its closed? is race-free
      # by construction (the whole point of the Slot discipline).
      @cancel = Slot(Nil).new
      @lock = Mutex.new
      @seq : UInt64 = 0
      @stopped = false
      @actor_started = false
      @name : String? = nil
      @continue_token : Cont? = nil
      @title : String

      def initialize
        @title = self.class.name.split("::").last
        # No fiber here: the actor only comes to life through `.start`,
        # so subclass constructors finish state setup structurally —
        # no reliance on the cooperative scheduler to keep the fiber
        # from observing a half-built object (which --preview_mt would
        # break).
      end

      # Allocate, initialize, then spawn the actor fiber. The only
      # structural entry point. `name` registers the actor under a string
      # (find it later with `.whereis`); `continue_with` hands a token to
      # `handle_continue` before the first mailbox item.
      def self.start(*args, name : String? = nil, continue_with : Cont? = nil)
        instance = new(*args)
        instance.start_actor(name, continue_with)
        instance
      end

      # Find a started actor by name (Elixir: GenServer.whereis/1). The
      # name is released when the actor fiber exits. Asking through the
      # wrong instantiation raises a CastError.
      def self.whereis(name : String) : self?
        Registry.whereis(name).as(self?)
      end

      # Spawn the actor fiber. Idempotent per instance; `.start` is the
      # normal entry point, this exists so subclasses (or tests) can
      # start an already-configured instance.
      def start_actor(name : String? = nil, continue_with : Cont? = nil) : Nil
        @lock.synchronize do
          return if @actor_started
        end
        if n = name
          Registry.register(n, self) # raises NameTakenError if taken
        end
        @lock.synchronize do
          @actor_started = true
          @name = name
          @continue_token = continue_with
        end
        spawn(name: "genserver:#{@title.downcase}") { run }
      end

      # Handle one request and produce the reply delivered to the caller.
      # Runs only on the actor fiber: all state touched here is owned by it.
      abstract def handle_call(request : Req) : Rep

      # Handle a fire-and-forget request. Runs only on the actor fiber.
      def handle_cast(request : Req) : Nil
      end

      # Deferred initialization hook (Elixir: handle_continue/2). Runs once
      # on the actor fiber before the first mailbox item — and only when
      # `.start` was given a `continue_with` token, mirroring Elixir where
      # the continue message exists only if init returned one. The place
      # for setup that must not run in the subclass constructor (heavy IO,
      # spawning helpers, registering with other actors). Default: no-op.
      def handle_continue(token : Cont) : Nil
      end

      # True once stop() has been requested. Cooperative handlers poll
      # this at their safe points and unwind early; a handler parked in
      # blocking IO will not see it — the DownError backstop in stop()
      # covers those.
      def cancelled? : Bool
        @cancel.closed?
      end

      # Runs exactly once on the actor fiber when the mailbox loop exits —
      # the last chance to persist state or release resources. Default:
      # no-op. `reason` mirrors Elixir's terminate/2: currently every exit
      # path is a normal quit, so only `:normal` is ever passed; the
      # parameter exists so abnormal paths (or shard consumers) can
      # distinguish them later without an API break.
      def terminate(reason : Symbol) : Nil
      end

      # Send a request, wait for the reply. Raises `TimeoutError` when the
      # patience expires (the request itself is NOT cancelled), `DownError`
      # when the actor is stopped, `ServerError` when the handler raised.
      # Never blocks past `timeout` — a caller cannot be parked forever by
      # a slow or dead actor.
      def call(request : Req, timeout : Time::Span = DEFAULT_TIMEOUT) : Rep
        slot = Slot(Rep | Exception).new
        seq = @lock.synchronize do
          unless @actor_started
            raise NotStartedError.new("GenServer #{@title} was never started — call .start")
          end
          raise DownError.new("GenServer #{@title} is stopped") if @stopped
          s = (@seq += 1)
          @pending[s] = slot
          @mailbox.push(Envelope(Req, Rep | Exception).new(request, slot))
          wake!
          s
        end

        result = slot.wait(timeout)
        # Clean up on EVERY terminal path — value, ServerError, DownError,
        # timeout. Only the timeout branch used to delete, so every reply
        # leaked its slot into @pending for the actor's whole lifetime.
        @lock.synchronize { @pending.delete(seq) }
        if result.nil?
          raise TimeoutError.new("GenServer #{@title} call timed out after #{timeout.total_seconds}s")
        end
        if result.is_a?(Exception)
          raise result
        end
        result
      end

      # Fire-and-forget: returns immediately, messages are processed in
      # mailbox order. Silently dropped after stop (as in Elixir).
      def cast(request : Req) : Nil
        @lock.synchronize do
          unless @actor_started
            raise NotStartedError.new("GenServer #{@title} was never started — call .start")
          end
          return if @stopped
          @mailbox.push(Envelope(Req, Rep | Exception).new(request, nil))
          wake!
        end
      end

      def stopped? : Bool
        @stopped
      end

      # Ask the actor to exit after draining the mailbox ahead of the quit
      # envelope. Fails every pending `call` with `DownError` — even when a
      # handler is stuck in unkillable IO (Crystal cannot kill fibers), so a
      # stopped actor can never hold callers hostage past this timeout.
      def stop(timeout : Time::Span = STOP_TIMEOUT) : Nil
        @lock.synchronize do
          return unless @actor_started # never started: nothing to stop
          return if @stopped
          # Close the cancel token first: handlers already running that
          # poll #cancelled? unwind at their next safe point instead of
          # running to completion.
          @cancel.close
          @mailbox.push(Envelope(Req, Rep | Exception).new(nil, nil, quit: true))
          wake!
        end
        @exit_slot.wait(timeout)
        fail_pending("GenServer #{@title} stopped")
        nil
      end

      private def wake! : Nil
        select
        when @wake.send(nil)
          nil
        else
          nil # already signalled; the drain loop re-checks the queue
        end
      end

      private def pop_envelope : Envelope(Req, Rep | Exception)
        loop do
          if env = @lock.synchronize { @mailbox.shift? }
            return env
          end
          @wake.receive # buffered(1), never closed — cannot raise
        end
      end

      private def fail_pending(message : String) : Nil
        pending = @lock.synchronize do
          @stopped = true
          vals = @pending.values
          @pending.clear
          vals
        end
        pending.each do |slot|
          slot.deliver(DownError.new(message))
        end
      end

      private def run : Nil
        begin
          # Deferred initialization hook, contained like every other
          # handler: a raising continue is logged, the actor keeps serving.
          if token = @continue_token
            begin
              handle_continue(token)
            rescue ex : Exception
              STDERR.puts "[genserver:#{@title.downcase}] continue failed: #{ex.message}"
            end
          end
          loop do
            env = pop_envelope
            break if env.quit
            req = env.request
            next if req.nil?
            if slot = env.slot
              begin
                slot.deliver(handle_call(req))
              rescue ex : Exception
                # Contain, don't crash: reply with ServerError and keep serving.
                slot.deliver(ServerError.new(@title, ex))
              end
            else
              begin
                handle_cast(req)
              rescue ex : Exception
                # Contain, don't crash — same discipline as handle_call, but a
                # cast has no caller to reply to: log and keep serving.
                STDERR.puts "[genserver:#{@title.downcase}] cast failed: #{ex.message}"
              end
            end
          end
        ensure
          # terminate runs before fail_pending: the handler gets its last
          # chance to persist state; if it hangs, stop()'s caller-side
          # fail_pending (after the exit-slot timeout) still frees callers.
          begin
            terminate(:normal)
          rescue ex : Exception
            STDERR.puts "[genserver:#{@title.downcase}] terminate failed: #{ex.message}"
          end
          fail_pending("GenServer #{@title} stopped")
          if n = @name
            Registry.unregister(n, self)
          end
          @exit_slot.deliver(nil)
        end
      end
    end
  end
end
