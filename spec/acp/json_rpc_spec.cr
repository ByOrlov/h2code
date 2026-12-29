require "../spec_helper"
require "../../src/acp/json_rpc"

# Channel-backed input IO for driving the ACP JsonRpc frame from a spec:
# `push` feeds one line to the reader loop, `finish` produces EOF.
private class ChanInput < IO
  @ch = Channel(String).new(16)
  @pending : Bytes = Bytes.new(0)
  @pos = 0
  @eof = false

  def push(line : String) : Nil
    @ch.send(line)
  end

  def finish : Nil
    @ch.close
  end

  # IO#gets may read byte-by-byte, so every unconsumed byte must survive
  # across calls — buffer the line and hand out slices of it.
  def read(slice : Bytes) : Int32
    return 0 if @eof
    if @pos >= @pending.size
      line = @ch.receive?
      if line.nil?
        @eof = true
        return 0
      end
      @pending = (line + "\n").to_slice
      @pos = 0
    end
    count = Math.min(@pending.size - @pos, slice.size)
    slice.copy_from(@pending[@pos, count])
    @pos += count
    count
  end

  # Read-only IO — writes never happen on the input side.
  def write(slice : Bytes) : Nil
  end
end

module H2code
  module Acp
    describe JsonRpc do
      it "correlates reverse-RPC responses by id" do
        input = ChanInput.new
        output = IO::Memory.new
        rpc = JsonRpc.start(input, output)
        spawn(name: "spec-acp-reader") { rpc.run { |msg| nil } }

        answer = Channel(JSON::Any | Exception).new(1)
        spawn do
          begin
            answer.send(rpc.request("session/request_permission", JSON.parse("{}"), timeout: 2.seconds))
          rescue ex : Exception
            answer.send(ex)
          end
        end

        sleep 30.milliseconds # let the caller register and the writer actor flush
        id = JSON.parse(output.to_s.split("\n").first.not_nil!)["id"].as_i
        input.push(%({"jsonrpc":"2.0","id":#{id},"result":{"outcome":"chosen"}}))

        res = answer.receive
        case res
        when Exception then fail("reverse-RPC failed: #{res.message}")
        else                res["outcome"].as_s.should eq("chosen")
        end
        rpc.close
      end

      # Audit HIGH (0f9bcd1 follow-up): a reverse-RPC response landing after
      # the caller timed out used to park deliver_response forever on an
      # unbuffered send — the reader froze and the whole ACP connection went
      # silent. Sync::Slot drops the late reply and the reader keeps serving.
      it "drops a late response after the caller timed out and keeps serving" do
        input = ChanInput.new
        output = IO::Memory.new
        rpc = JsonRpc.start(input, output)
        spawn(name: "spec-acp-reader") { rpc.run { |msg| nil } }

        outcome = Channel(JSON::Any | Exception).new(1)
        spawn do
          begin
            outcome.send(rpc.request("slow", timeout: 100.milliseconds))
          rescue ex : Exception
            outcome.send(ex)
          end
        end
        sleep 30.milliseconds
        id = JSON.parse(output.to_s.split("\n").first.not_nil!)["id"].as_i

        res = outcome.receive
        if err = res.as?(ReverseRpcError)
          err.message.not_nil!.should contain("timed out")
        else
          fail("expected a timeout, got #{res}")
        end

        input.push(%({"jsonrpc":"2.0","id":#{id},"result":{"late":true}}))
        sleep 50.milliseconds # the reader dispatches (and drops) the late reply

        # The reader must still be alive: a fresh reverse-RPC works end to end.
        second = Channel(JSON::Any | Exception).new(1)
        spawn do
          begin
            second.send(rpc.request("fast", timeout: 2.seconds))
          rescue ex : Exception
            second.send(ex)
          end
        end
        sleep 30.milliseconds
        lines = output.to_s.split("\n")
        id2 = JSON.parse(lines[-2].not_nil!)["id"].as_i
        input.push(%({"jsonrpc":"2.0","id":#{id2},"result":{"pong":true}}))

        res2 = second.receive
        case res2
        when Exception then fail("second reverse-RPC failed: #{res2.message}")
        else                res2["pong"].as_bool.should be_true
        end
        rpc.close
      end

      # A close while a reverse-RPC is in flight must resolve the parked
      # caller with ReverseRpcError — never a hang, never Channel::ClosedError.
      it "fails in-flight reverse-RPC calls when closed" do
        input = ChanInput.new
        output = IO::Memory.new
        rpc = JsonRpc.start(input, output)
        spawn(name: "spec-acp-reader") { rpc.run { |msg| nil } }

        outcome = Channel(JSON::Any | Exception).new(1)
        spawn do
          begin
            outcome.send(rpc.request("long", timeout: 10.seconds))
          rescue ex : Exception
            outcome.send(ex)
          end
        end
        sleep 30.milliseconds # let the caller park in slot.wait
        rpc.close
        res = outcome.receive
        res.should be_a(ReverseRpcError)
        rpc.closed?.should be_true
      end
    end
  end
end
