# One-shot completion slot — the `exit_ch` pattern from background tasks
# (src/tools/bash.cr, src/tools/task.cr), made safe by construction.
#
# Exactly one terminal value is published; any number of observers may
# wait, before or after the publish, with or without a timeout — none of
# them can crash the publisher or get a Channel::ClosedError.
#
# This file is deliberately dependency-free (nothing outside the Crystal
# stdlib): together with genserver.cr it forms the extraction unit for a
# standalone sync shard.
module H2code
  module Sync
    class Slot(T)
      def initialize
        @ch = ::Channel(T).new(1)
      end

      # Publish the terminal value and close. Idempotent (a second delivery
      # is dropped), non-blocking (buffered(1)), and safe even when every
      # waiter has already left via timeout.
      def deliver(value : T) : Nil
        select
        when @ch.send(value)
          nil
        else
          nil # already delivered — terminal either way
        end
        @ch.close
      rescue Channel::ClosedError
        # already delivered and closed by a racing finalizer — fine
      end

      # Block until the value is delivered. Returns `nil` once the slot is
      # closed (with or without a value — a closed slot IS the terminal
      # signal, never an error) or after `timeout` expires.
      def wait(timeout : Time::Span? = nil) : T?
        if t = timeout
          begin
            select
            when v = @ch.receive
              v
            when timeout(t)
              nil
            end
          rescue Channel::ClosedError
            nil # closed while this receiver was parked — a legal exit
          end
        else
          @ch.receive?
        end
      end

      def closed? : Bool
        @ch.closed?
      end

      # Close without a value — the "no result is the result" exit (a
      # shutdown path aborting all waiters). Waiters wake to `nil`.
      def close : Nil
        @ch.close
      end
    end
  end
end
