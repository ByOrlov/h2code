require "json"
require "../sync"
require "./transport"

module H2code
  module Mcp
    # Raised when the server returns a JSON-RPC `error` object or the request
    # times out / the transport dies mid-call.
    class RpcError < Exception
      getter code : Int32
      getter method_name : String

      def initialize(@code : Int32, @method_name : String, message : String)
        @method_name = method_name
        super(message)
      end
    end

    # One mailbox item for the writer actor: an outbound JSON-RPC message.
    # `slot` receives an error envelope when the write itself fails (nil for
    # notifications); `ack` is delivered once the write completed, so
    # `notify` stays synchronous without blocking the actor.
    private struct Outbound
      getter json : String
      getter id : Int32
      getter slot : Sync::Slot(JSON::Any)?
      getter ack : Sync::Slot(Nil)?

      def initialize(@json : String, @id : Int32, @slot : Sync::Slot(JSON::Any)? = nil,
                     @ack : Sync::Slot(Nil)? = nil)
      end
    end

    # Minimal JSON-RPC 2.0 client over a line-delimited `Transport`, rebuilt
    # on the Sync actor discipline after the concurrency audit (0f9bcd1
    # follow-up). Each request gets a monotonic id and a buffered `Sync::Slot`;
    # a dedicated reader fiber correlates responses by id and delivers them
    # into the slot.
    #
    # Why this shape (and not one GenServer.call per request): MCP tool calls
    # to the same server must stay concurrent (ToolBatch fires parallel
    # calls), so callers wait on their own slots instead of serializing
    # behind a handler. The actor is the *writer*: exactly one fiber touches
    # the transport's write side, so `close()` can never hang behind an
    # in-flight write and the old write mutex held across the round trip is
    # gone. The slot discipline kills the audited race classes:
    #   * a response for an already-timed-out caller is dropped by
    #     `Sync::Slot#deliver` — the reader fiber can no longer wedge on an
    #     unbuffered send (the old HIGH: every later call on the server
    #     timed out, stdio stdout pipe eventually stalled the child);
    #   * `fail_pending` on close/EOF delivers into slots — it can no longer
    #     block forever on an orphaned entry, so `close()` always returns;
    #   * a failed write resolves its caller with an error envelope instead
    #     of orphaning the pending entry.
    # Notifications (messages without an id) are accepted and ignored.
    class JsonRpcClient < Sync::GenServer(Outbound, Nil, Nil)
      DEFAULT_TIMEOUT    = 30.seconds
      NOTIFY_ACK_TIMEOUT = 5.seconds

      @id : Int32 = 0
      @pending_calls : Hash(Int32, Sync::Slot(JSON::Any)) = {} of Int32 => Sync::Slot(JSON::Any)
      @mutex = Mutex.new
      @closed = false

      def initialize(@transport : Transport)
        super()
        spawn(name: "mcp-jsonrpc-reader") { read_loop }
      end

      # Send a request and block (a fiber) for the result. Raises `RpcError`
      # on an error envelope, timeout, or closed transport.
      def call(method : String, params : JSON::Any? = nil, timeout : Time::Span = DEFAULT_TIMEOUT) : JSON::Any
        raise RpcError.new(-1, method, "MCP transport closed") if closed?

        slot = Sync::Slot(JSON::Any).new
        id = @mutex.synchronize do
          raise RpcError.new(-1, method, "MCP transport closed") if @closed
          i = (@id += 1)
          @pending_calls[i] = slot
          i
        end

        cast(Outbound.new(build_request(id, method, params), id, slot))

        result = slot.wait(timeout)
        if result.nil?
          @mutex.synchronize { @pending_calls.delete(id) }
          raise RpcError.new(-1, method, "MCP request '#{method}' timed out after #{timeout.total_seconds}s")
        end

        resolve_envelope(result, method)
      end

      # Send a notification (no id, no response expected). Synchronous: the
      # write has completed (or failed, silently) before this returns.
      def notify(method : String, params : JSON::Any? = nil) : Nil
        return if closed?
        ack = Sync::Slot(Nil).new
        cast(Outbound.new(build_notification(method, params), 0, nil, ack))
        ack.wait(NOTIFY_ACK_TIMEOUT)
      end

      def close : Nil
        @mutex.synchronize { @closed = true }
        @transport.close rescue nil
        fail_pending("MCP client closed")
        stop(5.seconds)
      end

      # True when the reader fiber has hit EOF or `close` was called.
      def closed? : Bool
        @closed
      end

      # --- Actor side: the only fiber that writes to the transport ---

      def handle_cast(request : Outbound) : Nil
        begin
          @transport.write_line(request.json)
        rescue ex
          # The write failed — resolve the caller now instead of leaving an
          # orphaned pending entry that `fail_pending` would later hang on.
          if request.slot
            @mutex.synchronize { @pending_calls.delete(request.id) }
            request.slot.not_nil!.deliver(error_envelope("MCP transport failed: #{ex.message}"))
          end
        end
        request.ack.try(&.deliver(nil))
      end

      # The protocol is cast-only: replies arrive via the reader fiber into
      # the pending slots, so GenServer's call API is never used. Both
      # handlers write; the shared body keeps the abstract contract honest.
      def handle_call(request : Outbound) : Nil
        handle_cast(request)
      end

      # --- Reader fiber ---

      private def read_loop : Nil
        loop do
          line = @transport.read_line?
          break if line.nil?
          line = line.strip
          next if line.empty?
          msg = parse?(line)
          next unless msg
          dispatch(msg)
        end
      rescue ex : IO::Error
        # Transport died — fail any in-flight callers below.
      rescue ex
        # A malformed line should not kill the reader; ignore and continue.
      ensure
        @closed = true
        fail_pending("MCP connection closed")
      end

      private def dispatch(msg : JSON::Any) : Nil
        id = msg["id"]?
        return unless id && (id_int = id.as_i?)
        slot = @mutex.synchronize { @pending_calls.delete(id_int) }
        # Buffered(1) + idempotent deliver: a response for a caller that
        # already timed out is dropped — the reader cannot wedge here.
        slot.try(&.deliver(msg))
      end

      private def fail_pending(message : String) : Nil
        envelope = error_envelope(message)
        slots = @mutex.synchronize do
          vals = @pending_calls.values
          @pending_calls.clear
          vals
        end
        slots.each(&.deliver(envelope))
      end

      # --- Shared helpers ---

      private def resolve_envelope(result : JSON::Any, method : String) : JSON::Any
        if err = result["error"]?
          code = err["code"]?.try(&.as_i?).try(&.to_i) || -1
          msg = err["message"]?.try(&.to_s) || "MCP error"
          raise RpcError.new(code, method, "#{method}: #{msg}")
        end

        result["result"]? || JSON.parse("null")
      end

      private def error_envelope(message : String) : JSON::Any
        envelope = {
          "error" => JSON::Any.new({
            "code"    => JSON::Any.new(-32000_i64),
            "message" => JSON::Any.new(message),
          } of String => JSON::Any),
        } of String => JSON::Any
        JSON::Any.new(envelope)
      end

      private def build_request(id : Int32, method : String, params : JSON::Any?) : String
        env = {} of String => JSON::Any
        env["jsonrpc"] = JSON::Any.new("2.0")
        env["id"] = JSON::Any.new(id.to_i64)
        env["method"] = JSON::Any.new(method)
        env["params"] = params if params
        env.to_json
      end

      private def build_notification(method : String, params : JSON::Any?) : String
        env = {} of String => JSON::Any
        env["jsonrpc"] = JSON::Any.new("2.0")
        env["method"] = JSON::Any.new(method)
        env["params"] = params if params
        env.to_json
      end

      private def parse?(line : String) : JSON::Any?
        JSON.parse(line)
      rescue JSON::ParseException
        nil
      end
    end
  end
end
