# Is a client on this machine? What development's open pages ask: the
# detailed exception pages, the /rusp/dashboard of development builds,
# /rusp/jobs, the mailer previews and the mail inbox answer only clients
# on a loopback address (127.0.0.0/8, ::1, an IPv4-mapped 127.x, a Unix
# socket), so `rusp s -b 0.0.0.0` does not show them to the network.
# A request that came through a proxy (it has X-Forwarded-For or
# Forwarded naming another address) is not local, whatever the socket.
#
#   RUSP_DEV_NETWORKS=192.168.1.,10.0.0.   also these clients (address prefixes)
#   RUSP_DEV_NETWORKS=*                    any client (a trusted network only)
#
# Other clients get what production shows: the plain error page, and the
# tools' own access rules. `rusp build` loads this file into development
# builds (and the files that use it require it), so a release build of an
# app without those pages has none of it.
module Rusp
  module Peer
    ffi_source <<~C
      #include <sys/socket.h>
      #include <netinet/in.h>
      #include <string.h>

      /* 1 when the socket's peer is a loopback address (or a Unix
         socket), 0 otherwise or when it cannot be read. */
      intptr_t rusp_peer_local(intptr_t fd) {
        struct sockaddr_storage a;
        socklen_t n = sizeof a;
        memset(&a, 0, sizeof a);
        if (getpeername((int)fd, (struct sockaddr *)&a, &n) < 0) return 0;
        if (a.ss_family == AF_UNIX) return 1;
        if (a.ss_family == AF_INET) {
          uintptr_t ip = ntohl(((struct sockaddr_in *)&a)->sin_addr.s_addr);
          return (ip >> 24) == 127 ? 1 : 0;
        }
        if (a.ss_family == AF_INET6) {
          const struct in6_addr *x = &((struct sockaddr_in6 *)&a)->sin6_addr;
          if (IN6_IS_ADDR_LOOPBACK(x)) return 1;
          if (IN6_IS_ADDR_V4MAPPED(x)) return x->s6_addr[12] == 127 ? 1 : 0;
        }
        return 0;
      }
    C
    ffi_func :rusp_peer_local, [:long], :long
  end

  # May development's open pages answer this request?
  #: (Rusp::Request) -> bool
  def self.dev_client?(request)
    return true if request.local_client?
    nets = ENV["RUSP_DEV_NETWORKS"].to_s
    return false if nets.empty?
    return true if nets.strip == "*"
    ip = request.remote_ip
    nets.split(",").any? { |p| !p.strip.empty? && ip.start_with?(p.strip) }
  end

  class App
    # The detailed 500 (development's show_exceptions) only for a client on
    # this machine; any other gets what production shows. (This file is
    # loaded by development builds and the pages above, not by every app.)
    alias_method :rusp_error_response_detailed, :error_response

    def error_response(code, message, request)
      return rusp_error_response_detailed(code, message, request) if code != 500 || !@show_exceptions || Rusp.dev_client?(request)
      @show_exceptions = false
      r = rusp_error_response_detailed(code, "Internal Server Error", request)
      @show_exceptions = true
      r
    end
  end

  class Request
    # A client on this machine (see Rusp::Peer). A request built in the
    # process (tests, the console) has no socket: local.
    #: () -> bool
    def local_client?
      return true if @fd < 0
      return false if Peer.rusp_peer_local(@fd) != 1
      fwd = header("x-forwarded-for").to_s + header("forwarded").to_s
      return true if fwd.empty?
      fwd.split(/[,;]/).all? do |part|
        a = part.strip.sub(/\Afor=/i, "").delete("\"[]")
        a.start_with?("127.") || a == "::1" || a.start_with?("::1]") || a.start_with?("proto=") || a.start_with?("host=") || a.start_with?("by=")
      end
    end
  end
end
