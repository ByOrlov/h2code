# Cross-platform "network changed" system-event subscription.
#
# When a turn dies with NetworkFailureError (hostname lookup failed,
# connection reset, timeout), the process parks a fiber until the OS
# reports a network configuration change — NOT on a timer — then nudges
# the agent to continue ("Continue please", same message the nonstop
# mode sends). One backend per platform:
#
#   macOS     Darwin notify(3): configd posts
#             `com.apple.system.config.network_change` on any link /
#             DNS / route change; we receive it as a file descriptor
#             write (notify_register_file_descriptor), which integrates
#             natively with Crystal's event loop.
#   Linux     RTNETLINK: a NETLINK_ROUTE socket bound to the link /
#             address / route multicast groups; the kernel writes to it
#             on every interface state change.
#   Windows   NotifyIpInterfaceChange (iphlpapi): the callback fires on
#             an OS thread, so it may not touch the Crystal runtime —
#             it only performs an InterlockedExchange on a static flag
#             that the parked fiber samples inside its abort-poll tick.
#
# No polling of the network, no extra request retries: the probe below
# is a single one-shot check performed when the wait is armed.
require "uri"
require "socket"

{% if flag?(:darwin) %}
  # libSystem is always linked on darwin; the explicit link keeps the
  # dependency visible.
  @[Link("System")]
  private lib LibDarwinNotify
    fun notify_register_file_descriptor(name : UInt8*, notify_fd : Int32*,
                                         flags : Int32, out_token : Int32*) : UInt32
    fun notify_cancel(token : Int32) : UInt32
  end
{% end %}

{% if flag?(:linux) %}
  # RTNETLINK constants and the sockaddr_nl layout. The libc calls go
  # through LibC: redeclaring socket/bind here with another signature is
  # a compile error (Crystal checks C fun consistency across libs), and
  # the lib constants are Int32 while LibC funs take Int/SocklenT — the
  # struct fields are UInt16/UInt32 — so the call sites cast explicitly.
  private lib LibNetlink
    AF_NETLINK    = 16
    SOCK_RAW      = 3
    NETLINK_ROUTE = 0

    RTMGRP_LINK         = 0x1
    RTMGRP_IPV4_IFADDR  = 0x10
    RTMGRP_IPV4_ROUTE   = 0x40
    RTMGRP_IPV6_IFADDR  = 0x100

    struct SockAddrNL
      nl_family : UInt16
      nl_pad    : UInt16
      nl_pid    : UInt32
      nl_groups : UInt32
    end
  end
{% end %}

{% if flag?(:windows) %}
  # (The callback flag is declared as a class variable of NetworkMonitor —
  # Crystal has no `$`-global variables.)
  @[Link("iphlpapi")]
  private lib LibIpHelperApi
    # DWORD NotifyIpInterfaceChange(ADDRESS_FAMILY, PIPINTERFACE_CHANGE_CALLBACK,
    #                                PVOID, BOOLEAN, HANDLE *)
    fun NotifyIpInterfaceChange(family : UInt16,
                                callback : (UInt32, Void*, Void* ->),
                                notification_context : Void*,
                                initial_notification : Bool,
                                notification_handle : Void**) : UInt32
  end

  @[Link("kernel32")]
  private lib LibKernelApi
    fun InterlockedExchange(target : Int32*, value : Int32) : Int32
  end
{% end %}

module H2code
  module Loop
    enum NetworkState
      On
      Off
    end

    class NetworkMonitor
      {% if flag?(:windows) %}
        # Static flag written by the NotifyIpInterfaceChange callback (foreign
        # thread — only an InterlockedExchange, no Crystal runtime access) and
        # test-and-cleared by the parked fiber. A class variable because
        # Crystal has no `$`-global variables; the callback only touches its
        # storage through the pointer.
        @@h2code_net_event : Int32 = 0
      {% end %}

      # 2.5s poll tick while parked: bounds the latency of Esc / editor
      # cancel and of the Windows event flag. The wakeup itself is still
      # event-driven on unix.
      ABORT_POLL_INTERVAL = 250.milliseconds

      # Consecutive auto-resumes before the monitor gives up (behaves as
      # before the feature: error surfaces, control returns to the user).
      # Guards the case where the link is up but the API keeps failing:
      # without it each failed nudge would add another "Continue please"
      # to the context and loop forever.
      MAX_CONSECUTIVE_RESUMES = 3

      # The consecutive-failure budget heals after this much quiet time,
      # so long-running sessions (TUI, resident/Telegram) keep auto-resume
      # across genuinely separate outages while a fast fail/resume/fail
      # cycle stays capped.
      RESUME_BUDGET_RESET_AFTER = 5.minutes

      getter changed : Channel(Nil)
      getter state : NetworkState = NetworkState::On
      @resume_count = 0
      @last_resume_at : Time::Span? = nil

      def initialize(@changed : Channel(Nil) = Channel(Nil).new, *,
                     backend : Bool = true)
        # True when a platform event source is live. When it is not (the
        # registration failed), wait calls fall back to the one-shot probe
        # and never park — a process must never hang on an event that
        # cannot arrive.
        @available = backend ? start_platform_backend : false
      end

      def self.instance : NetworkMonitor
        @@instance ||= new
      end

      # Debounce between the OS event and the retry: a freshly-upped link
      # needs a moment for DHCP/DNS to settle. Randomized so several
      # parked processes (main loop + subagents) don't stampede the API
      # at the same instant.
      def self.resume_delay : Time::Span
        rand(1.0..2.0).seconds
      end

      # One-shot reachability check of the provider endpoint (DNS resolve
      # + TCP connect). NOT a poll — run once when the wait is armed, to
      # catch the case where the network came back while the retry budget
      # was burning and no further change event will arrive.
      def self.online?(url : String?) : Bool
        return false if url.nil?
        begin
          uri = URI.parse(url)
          host = uri.host
          return false if host.nil? || host.empty?
          port = uri.port || (uri.scheme == "http" ? 80 : 443)
          # Explicit Time::Span values: numeric seconds break the Windows
          # build (the IOCP overlapped-wait infers `Int32` and the stdlib
          # expects Time::Span — "expected argument #1 to 'timeout'").
          sock = TCPSocket.new(host, port, dns_timeout: 2.seconds, connect_timeout: 3.seconds)
          sock.close
          true
        rescue
          false
        end
      end

      # Arm the state machine (default `:on`, flipped to `:off` here) and
      # park the calling fiber until a system network-change event (or an
      # already-restored link, per the one-shot probe). `on_wait` fires
      # right before the fiber parks, so the surface can tell the user a
      # resume is pending. Returns true when the turn should continue;
      # false when aborted, budget-exhausted or no event source is live.
      def auto_resume?(abort : AbortController? = nil, probe_url : String? = nil,
                       &on_wait : ->) : Bool
        @state = NetworkState::Off
        return false unless can_auto_resume?

        if wait_event(abort, probe_url) { on_wait.call }
          @state = NetworkState::On
          @resume_count += 1
          @last_resume_at = Time.monotonic
          true
        else
          false
        end
      end

      # Wait for a single network-change event. Returns true when the
      # link is (probably) back, false when aborted or no event source
      # is available.
      def wait_event(abort : AbortController? = nil, probe_url : String? = nil,
                     &on_wait : ->) : Bool
        return false if abort.try(&.aborted?)

        # The link may have come back before the wait was armed — the
        # change event predates us and no new one will arrive while the
        # link stays stable. Resume immediately instead of parking.
        return true if probe_url && self.class.online?(probe_url)
        return false unless @available

        on_wait.call
        loop do
          select
          when @changed.receive
            return true
          when timeout(ABORT_POLL_INTERVAL)
            return true if consume_flag_event?
            return false if abort.try(&.aborted?)
          end
        end
      end

      private def can_auto_resume? : Bool
        if (t = @last_resume_at) && (Time.monotonic - t) > RESUME_BUDGET_RESET_AFTER
          @resume_count = 0
        end
        @resume_count < MAX_CONSECUTIVE_RESUMES
      end

      private def start_platform_backend : Bool
        {% if flag?(:darwin) %}
          start_darwin
        {% elsif flag?(:linux) %}
          start_linux
        {% else %}
          start_windows
        {% end %}
      end

      {% if flag?(:darwin) %}
        private def start_darwin : Bool
          fd = uninitialized Int32
          token = uninitialized Int32
          status = LibDarwinNotify.notify_register_file_descriptor(
            "com.apple.system.config.network_change",
            pointerof(fd), 0, pointerof(token))
          return false unless status == 0 # NOTIFY_STATUS_OK

          spawn(name: "netmon:darwin") do
            io = IO::FileDescriptor.new(fd, blocking: false)
            # Each notification writes an int32 (the token) to the fd;
            # any readable data counts as one event.
            buf = Bytes.new(4)
            loop do
              begin
                bytes = io.read(buf)
                break if bytes == 0
                begin
                  @changed.send nil
                rescue Channel::ClosedError
                  break
                end
              rescue IO::Error
                break
              end
            end
          end
          true
        end
      {% end %}

      {% if flag?(:linux) %}
        private def start_linux : Bool
          fd = LibC.socket(LibNetlink::AF_NETLINK.to_i64!, LibNetlink::SOCK_RAW.to_i64!,
                           LibNetlink::NETLINK_ROUTE.to_i64!)
          return false if fd < 0

          addr = LibNetlink::SockAddrNL.new
          addr.nl_family = LibNetlink::AF_NETLINK.to_u16!
          addr.nl_groups = (LibNetlink::RTMGRP_LINK | LibNetlink::RTMGRP_IPV4_IFADDR |
                            LibNetlink::RTMGRP_IPV4_ROUTE | LibNetlink::RTMGRP_IPV6_IFADDR).to_u32!
          if LibC.bind(fd, pointerof(addr).as(LibC::Sockaddr*),
                       sizeof(LibNetlink::SockAddrNL).to_u64!) < 0
            LibC.close(fd)
            return false
          end

          spawn(name: "netmon:linux") do
            io = IO::FileDescriptor.new(fd.to_i32!, blocking: false)
            buf = Bytes.new(4096)
            loop do
              begin
                bytes = io.read(buf)
                break if bytes == 0
                begin
                  @changed.send nil
                rescue Channel::ClosedError
                  break
                end
              rescue IO::Error
                break
              end
            end
          end
          true
        end
      {% end %}

      {% if flag?(:windows) %}
        private def start_windows : Bool
          callback = ->(_interface_index : UInt32, _row : Void*, _context : Void*) do
            # Foreign thread: InterlockedExchange only, no Crystal runtime.
            LibKernelApi.InterlockedExchange(pointerof(@@h2code_net_event), 1)
            nil
          end
          # 0 = AF_UNSPEC (all address families); NO_ERROR == 0.
          LibIpHelperApi.NotifyIpInterfaceChange(0u16, callback, nil, false, nil) == 0
        end

        private def consume_flag_event? : Bool
          LibKernelApi.InterlockedExchange(pointerof(@@h2code_net_event), 0) != 0
        end
      {% else %}
        private def consume_flag_event? : Bool
          false
        end
      {% end %}
    end
  end
end
