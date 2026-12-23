# Facet::Net -- outbound TCP for the HTTP client and the SMTP mailer, on
# the same socket layer as the PostgreSQL/MySQL clients (Facet::DBNet in
# lib/facet/net/socket.rb: getaddrinfo, a non-blocking connect, poll(2) waits,
# reads answered as :binstr so it also runs under the interpreter):
#
#   c = Facet::TCPClient.connect("example.com", 443, 10.0)
#   c.write(bytes)                                  # all of it, or raises
#   c.read_some(16_384)                             # bytes, or nil once the peer closed
#   c.close
#
# Every wait is bounded by the client's deadline (`timeout` seconds from
# connect, reset with #deadline_in); a wait that runs out raises
# Facet::Net::TimeoutError, a failed call Facet::Net::Error.
require_relative "socket"

module Facet
  module Net
    class Error < StandardError; end
    class TimeoutError < Error; end

    #: () -> Integer
    def self.now_ms
      Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond)
    end
  end

  # A blocking-style TCP client over a non-blocking socket.
  class TCPClient
    attr_reader :fd #: Integer

    # @rbs @deadline: Integer
    # @rbs @closed: bool

    #: (String, Integer, Float) -> Facet::TCPClient
    def self.connect(host, port, timeout)
      ms = (timeout * 1000).to_i
      ms = 1 if ms < 1
      fd = DBNet.facet_dbn_tcp(host, port, ms)
      if fd < 0
        raise Net::TimeoutError, "connecting to #{host}:#{port} timed out" if fd == -3
        raise Net::Error, "cannot connect to #{host}:#{port}: #{fd == -1 ? "unknown host" : "connection refused or unreachable"}"
      end
      TCPClient.new(fd, ms)
    end

    #: (Integer, Integer) -> void
    def initialize(fd, timeout_ms)
      @fd = fd
      @deadline = Net.now_ms + timeout_ms
      @closed = false
    end

    # Each wait from now on ends at most `seconds` from now.
    #: (Float) -> void
    def deadline_in(seconds)
      @deadline = Net.now_ms + (seconds * 1000).to_i
      nil
    end

    #: () -> Integer
    def left_ms
      left = @deadline - Net.now_ms
      raise Net::TimeoutError, "timed out waiting for the peer" if left <= 0
      left
    end

    # Writes all of `data`.
    #: (String) -> void
    def write(data)
      w = DBNet.facet_dbn_write(@fd, data, 0, data.bytesize, left_ms)
      raise Net::TimeoutError, "timed out writing to the peer" if w == -1
      raise Net::Error, "write failed (the peer closed the connection)" if w < 0
      nil
    end

    # Up to `max` bytes (binary), waiting for some; nil once the peer closed.
    #: (?Integer) -> String?
    def read_some(max = 16_384)
      data = DBNet.facet_dbn_read_bin(@fd, max, left_ms)
      r = DBNet.facet_dbn_read_res
      return data.b if r > 0
      return nil if r == 0
      raise Net::TimeoutError, "timed out waiting for the peer" if r == -1
      raise Net::Error, "read failed (connection reset)"
    end

    #: () -> bool
    def closed?
      @closed
    end

    #: () -> void
    def close
      return nil if @closed
      @closed = true
      DBNet.facet_dbn_close(@fd)
      nil
    end
  end
end
