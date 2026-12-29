require "json"
require "genagent/sync"

module H2code
  module Acp
    # JSON-RPC 2.0 error codes (ACP-specific negative range starts at -32000).
    module ErrorCodes
      PARSE_ERROR      = -32700
      INVALID_REQUEST  = -32600
      METHOD_NOT_FOUND = -32601
      INVALID_PARAMS   = -32602
      INTERNAL_ERROR   = -32603
      AUTH_REQUIRED    = -32000
      # Session directory is exclusively locked by another live process
      # (see Session::Lock / SessionBusyError).
      SESSION_BUSY = -32001
    end

    # A structured JSON-RPC error response payload.
    record RpcError,
      code : Int32,
      message : String,
      data : JSON::Any? = nil do
      def to_json_any : JSON::Any
        h = {} of String => JSON::Any
        h["code"] = JSON::Any.new(code.to_i64)
        h["message"] = JSON::Any.new(message)
        h["data"] = data if data
        JSON::Any.new(h)
      end
    end

    # Raised when a reverse-RPC (agent → client) fails or times out.
    class ReverseRpcError < Exception
      getter code : Int32

      def initialize(@code : Int32, message : String)
        super(message)
      end
    end

    # One mailbox item for the writer actor: an outbound JSON-RPC message.
    # `slot` receives an error envelope when the write fails (reverse-RPC
    # requests only); `ack` is delivered once the write completed, so the
    # send_* helpers stay synchronous without blocking the actor.
    private struct Outbound
      getter json : String
      getter id : Int32
      getter slot : Sync::Slot(JSON::Any)?
      getter ack : Sync::Slot(Nil)?

      def initialize(@json : String, @id : Int32, @slot : Sync::Slot(JSON::Any)? = nil,
                     @ack : Sync::Slot(Nil)? = nil)
      end
    end

    # Bidirectional JSON-RPC 2.0 frame over stdin/stdout, rebuilt on the Sync
    # actor discipline after the concurrency audit.
    #
    # The ACP server is both a JSON-RPC *server* (receives requests from the IDE,
    # sends responses) and a JSON-RPC *client* (sends reverse-RPC requests like
    # `session/request_permission` and waits for responses).
    #
    # - Inbound requests/notifications → dispatched to the `handler` block.
    # - Inbound responses → correlated by id and delivered into the waiting
    #   caller's buffered `Sync::Slot`: a response for an already-timed-out
    #   caller is dropped, never parked — the reader fiber cannot wedge (the
    #   audited HIGH: one late reply froze the whole ACP connection).
    # - Outbound messages → serialized through the writer actor, the only
    #   fiber that touches STDOUT. The old writer mutex held across the pipe
    #   write is gone, so `close()` can never hang behind an in-flight write.
    #   A failed write resolves its caller (and every other pending caller)
    #   with an error envelope instead of leaving orphans that would hang
    #   `fail_pending` forever.
    class JsonRpc < Sync::GenServer(Outbound, Nil, Nil)
      DEFAULT_REVERSE_RPC_TIMEOUT = 120.seconds
      WRITE_ACK_TIMEOUT           = 5.seconds

      @pending_calls : Hash(Int32, Sync::Slot(JSON::Any)) = {} of Int32 => Sync::Slot(JSON::Any)
      @pending_lock = Mutex.new
      @next_id = Atomic(Int32).new(1)
      @closed = false
      @closed_lock = Mutex.new

      def initialize(@input : IO = STDIN, @output : IO = STDOUT)
        super()
      end

      # Main read loop. Reads newline-delimited JSON from input, parses each
      # line as JSON-RPC 2.0, and dispatches:
      #   - Requests (has "id" + "method") → handler
      #   - Notifications (has "method", no "id") → handler
      #   - Responses (has "id", no "method") → deliver to pending slot
      #
      # The handler is called in the reader fiber; long-running handlers should
      # spawn their own fibers so the reader doesn't block.
      def run(&handler : JSON::Any -> Nil) : Nil
        loop do
          line = @input.gets
          break if line.nil? # EOF
          line = line.strip
          next if line.empty?

          msg = parse?(line)
          unless msg
            STDERR.puts "[acp] malformed JSON line, skipping"
            next
          end

          # Response to our reverse-RPC?
          if msg["id"]? && !msg["method"]?
            deliver_response(msg)
            next
          end

          # Request or notification → dispatch to handler
          handler.call(msg)
        end
      rescue ex : IO::Error
        # Input closed — normal shutdown path
      ensure
        close
      end

      # --- Outbound: responses to client requests ---

      def send_response(id : Int32, result : JSON::Any) : Nil
        env = {} of String => JSON::Any
        env["jsonrpc"] = JSON::Any.new("2.0")
        env["id"] = JSON::Any.new(id.to_i64)
        env["result"] = result
        enqueue(env)
      end

      def send_response(id : Int32, result : Hash) : Nil
        send_response(id, JSON.parse(result.to_json))
      end

      def send_error(id : Int32, code : Int32, message : String, data : JSON::Any? = nil) : Nil
        err = {} of String => JSON::Any
        err["code"] = JSON::Any.new(code.to_i64)
        err["message"] = JSON::Any.new(message)
        err["data"] = data if data
        env = {} of String => JSON::Any
        env["jsonrpc"] = JSON::Any.new("2.0")
        env["id"] = JSON::Any.new(id.to_i64)
        env["error"] = JSON::Any.new(err)
        enqueue(env)
      end

      # For notifications (no id) we can't send an error response, so we just
      # log to stderr.
      def log_notification_error(method : String, message : String) : Nil
        STDERR.puts "[acp] notification '#{method}' error: #{message}"
      end

      # --- Outbound: notifications (no response expected) ---

      def send_notification(method : String, params : JSON::Any? = nil) : Nil
        env = {} of String => JSON::Any
        env["jsonrpc"] = JSON::Any.new("2.0")
        env["method"] = JSON::Any.new(method)
        env["params"] = params if params
        enqueue(env)
      end

      # --- Outbound: reverse-RPC requests (block until response) ---

      def request(method : String, params : JSON::Any? = nil,
                  timeout : Time::Span = DEFAULT_REVERSE_RPC_TIMEOUT) : JSON::Any
        raise ReverseRpcError.new(-1, "ACP connection closed") if closed?

        slot = Sync::Slot(JSON::Any).new
        id = @pending_lock.synchronize do
          raise ReverseRpcError.new(-1, "ACP connection closed") if @closed
          i = @next_id.add(1)
          @pending_calls[i] = slot
          i
        end

        cast(Outbound.new(build_request_envelope(id, method, params).to_json, id, slot))

        result = slot.wait(timeout)
        if result.nil?
          @pending_lock.synchronize { @pending_calls.delete(id) }
          raise ReverseRpcError.new(-1, "Reverse-RPC '#{method}' timed out after #{timeout.total_seconds}s")
        end

        resolve_response(result, method)
      end

      # --- Lifecycle ---

      def closed? : Bool
        @closed_lock.synchronize { @closed }
      end

      def close : Nil
        @closed_lock.synchronize { @closed = true }
        fail_pending("ACP connection closed")
        stop(5.seconds)
      end

      # --- Internals ---

      private def build_request_envelope(id : Int32, method : String, params : JSON::Any?) : Hash(String, JSON::Any)
        env = {} of String => JSON::Any
        env["jsonrpc"] = JSON::Any.new("2.0")
        env["id"] = JSON::Any.new(id.to_i64)
        env["method"] = JSON::Any.new(method)
        env["params"] = params if params
        env
      end

      # Queue a message for the writer actor and wait for the write to land
      # (bounded). Best-effort, like the old write_json: a dead pipe drops
      # the message silently once `@closed` is set.
      private def enqueue(env : Hash(String, JSON::Any)) : Nil
        return if closed?
        ack = Sync::Slot(Nil).new
        cast(Outbound.new(env.to_json, 0, nil, ack))
        ack.wait(WRITE_ACK_TIMEOUT)
      end

      private def resolve_response(result : JSON::Any, method : String) : JSON::Any
        if err = result["error"]?
          code = err["code"]?.try(&.as_i?).try(&.to_i) || -1
          msg = err["message"]?.try(&.to_s) || "ACP error"
          raise ReverseRpcError.new(code, "#{method}: #{msg}")
        end

        result["result"]? || JSON.parse("null")
      end

      private def error_envelope(message : String) : JSON::Any
        inner = {
          "code"    => JSON::Any.new(-32000_i64),
          "message" => JSON::Any.new(message),
        } of String => JSON::Any
        JSON::Any.new({"error" => JSON::Any.new(inner)} of String => JSON::Any)
      end

      private def fail_pending(message : String) : Nil
        envelope = error_envelope(message)
        slots = @pending_lock.synchronize do
          vals = @pending_calls.values
          @pending_calls.clear
          vals
        end
        slots.each(&.deliver(envelope))
      end

      private def deliver_response(msg : JSON::Any) : Nil
        id = msg["id"]?
        return unless id && (id_int = id.as_i?)
        slot = @pending_lock.synchronize { @pending_calls.delete(id_int) }
        # Buffered(1) + idempotent deliver: a response for a caller that
        # already timed out is dropped — the reader cannot wedge here.
        slot.try(&.deliver(msg))
      end

      private def parse?(line : String) : JSON::Any?
        JSON.parse(line)
      rescue JSON::ParseException
        nil
      end

      # --- Actor side: the only fiber that writes to STDOUT ---

      def handle_cast(request : Outbound) : Nil
        begin
          @output.puts(request.json)
          @output.flush
        rescue ex : IO::Error
          # The pipe is dead: fail this caller (if any) and every other
          # pending reverse-RPC promptly, instead of 120s timeouts.
          @closed_lock.synchronize { @closed = true }
          fail_pending("ACP connection closed")
        end
        request.ack.try(&.deliver(nil))
      end

      # The protocol is cast-only: reverse-RPC replies arrive via the reader
      # fiber into the pending slots. Satisfies the abstract handler.
      def handle_call(request : Outbound) : Nil
        handle_cast(request)
      end
    end
  end
end
