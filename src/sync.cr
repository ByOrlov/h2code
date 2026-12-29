# Fiber-discipline helpers: the channel contract fixed in 0f9bcd1 (the
# TaskStop/Channel::ClosedError race), made the only easy path.
#
# The audit that followed the fix found one systemic root across src/: an
# unbuffered completion channel whose only receiver can legally leave
# (timeout, abort, fiber death) parks the sender forever, and monitor fibers
# that publish (send/close) before finalizing status leave observers a window
# where a closed channel still reads as non-terminal.
#
# Crystal macros cannot forbid cross-fiber object use the way Rust's Send/Sync
# do — the type system has no fiber-affinity. What CAN be enforced:
#   * Sync.channel requires an explicit buffer size — unbuffered channels
#     cannot be created through it, and `rake sync:check` flags every raw
#     `Channel(X).new` without a size or an inline `# sync:` marker;
#   * Sync::Slot bakes the one-shot completion discipline in — publish never
#     blocks, a closed slot is a legal "already finished" and never raises
#     Channel::ClosedError, no matter when the waiter arrives or leaves;
#   * Sync.spawn_monitor refuses to spawn a monitor fiber without an error
#     finalizer, so a raise can never leave a task stuck without publish.
#   * Sync::GenServer (src/sync/genserver.cr) is the actor core for stateful
#     servers: unbounded mailbox, one owner fiber, call/cast with timeouts —
#     the six hand-rolled sync-protocol bug classes from the audit collapse
#     into it.
# New channel-shaped code should go through this module; the raw Channel
# sites remaining in src/ are the known inventory of the race audit.
#
# File layout: slot.cr (Sync::Slot) and genserver.cr (Sync::GenServer) are
# dependency-free apart from each other — slot.cr imports nothing,
# genserver.cr imports only slot.cr — which is the extraction unit for a
# standalone sync shard.
require "./sync/slot"
require "./sync/genserver"

module H2code
  module Sync
    # Buffered channel with a mandatory size. The size has no default, so
    # every call site states its contract: how many values may be in flight
    # before a receive happens.
    macro channel(type, size)
      ::Channel({{type}}).new({{size}})
    end

    # Sync::Slot (the one-shot completion slot) lives in src/sync/slot.cr.

    # Spawn a monitor fiber that cannot die silently: any exception escaping
    # the body calls `on_error` before the fiber exits. This carries the
    # finalize-before-publish invariant from 0f9bcd1 onto the error path —
    # the finalizer must do the same publish the happy path would have done
    # (terminal status, close the slot), or observers hang on a slot nobody
    # closes while the status still reads non-terminal.
    #
    # `on_error` must be a `Proc(Exception, Nil)` (typically a `->` literal).
    macro spawn_monitor(name, on_error, &body)
      spawn(name: {{name}}) do
        begin
          {{body.body}}
        rescue ex
          {{on_error}}.call(ex)
        end
      end
    end
  end
end
