# TLS to the database server, for the PostgreSQL and MySQL clients:
# `sslmode` in config/database.yml or DATABASE_URL (?sslmode=verify-full),
# as libpq reads it (MySQL's ssl_mode DISABLED, PREFERRED, REQUIRED,
# VERIFY_CA and VERIFY_IDENTITY mean the same; its CA file is `sslca`):
#
#   disable, allow (or unset)   plain TCP
#   prefer                      TLS if the server offers it, else plain TCP
#   require                     TLS, the certificate not checked (libpq's
#                               meaning; with sslrootcert, as verify-ca)
#   verify-ca                   TLS, the chain checked against the roots
#   verify-full                 TLS, the chain and the host name checked
#
# `sslrootcert` names a PEM file of roots (a cloud provider's CA bundle);
# without it the system's trust store is used (SSL_CERT_FILE). Unix
# sockets never use TLS. The handshake and records are Rusp's own TLS
# client (rusp/tls: TLS 1.3, or 1.2 with ECDHE and AES-GCM).
#
# A TLS connection runs every query directly: no pipelining of parked
# requests' reads (the event loop waits for the socket to be readable,
# and decrypted records already read past would never wake it).
require_relative "tls"

module Rusp
  class TLSDBSocket < DBSocket
    # @rbs @tls: Rusp::TLS::Connection
    # @rbs @tcp: Rusp::TCPClient

    #: (Integer, Integer, Rusp::TLS::Connection, Rusp::TCPClient) -> void
    def initialize(fd, timeout_ms, tls, tcp)
      super(fd, timeout_ms)
      @tls = tls
      @tcp = tcp
    end

    #: () -> bool
    def tls?
      true
    end

    #: (String) -> void
    def send_bytes(s)
      raise ConnectionNotEstablished, "the database connection is closed" if @fd < 0
      @tcp.deadline_in(@timeout / 1000.0)
      begin
        @tls.write(s)
      rescue Net::TimeoutError
        shut
        raise ConnectionNotEstablished, "timed out writing to the database"
      rescue TLS::Error, Net::Error => e
        shut
        raise ConnectionNotEstablished, "lost the connection to the database (#{e.message})"
      end
      nil
    end

    #: (Integer) -> void
    def fill_to(n)
      while available < n
        raise ConnectionNotEstablished, "the database connection is closed" if @fd < 0
        @tcp.deadline_in(@timeout / 1000.0)
        chunk = nil
        begin
          chunk = @tls.read_some
        rescue Net::TimeoutError
          shut
          raise ConnectionNotEstablished, "timed out waiting for the database"
        rescue TLS::Error, Net::Error => e
          shut
          raise ConnectionNotEstablished, "lost the connection to the database (#{e.message})"
        end
        if chunk.nil?
          shut
          raise ConnectionNotEstablished, "lost the connection to the database"
        end
        append(chunk)
      end
      nil
    end

    # (Not reached: a TLS connection is not pipelined. Reads a record.)
    #: () -> bool
    def fill_nb
      fill_to(available + 1)
      true
    end
  end

  # How much of the server's certificate to check for an sslmode
  # (PostgreSQL's names) or ssl_mode (MySQL's): 0 the chain and the host
  # name, 1 the chain, 2 nothing (encryption only).
  #: (String, String) -> Integer
  def self.db_tls_verify(mode, rootcert)
    case mode.downcase.tr("_", "-")
    when "verify-full", "verify-identity" then 0
    when "verify-ca" then 1
    when "require", "required" then rootcert.empty? ? 2 : 1
    when "prefer", "preferred" then 2
    else
      raise ConnectionNotEstablished, "sslmode=#{mode}: not one of disable, prefer, require, verify-ca, verify-full " \
                                      "(MySQL: DISABLED, PREFERRED, REQUIRED, VERIFY_CA, VERIFY_IDENTITY)"
    end
  end

  # The TLS handshake on a connected socket, as `verify` asks (see
  # db_tls_verify); answers the socket to use from now on.
  # alpn: the protocol name offered ("postgresql"; "" for MySQL).
  #: (Rusp::DBSocket, String, Integer, String, Integer, String) -> Rusp::DBSocket
  def self.db_tls_wrap(sock, host, verify, rootcert, timeout_ms, alpn)
    # Nothing may come before the handshake: bytes that did were sent by
    # someone in the middle, to be read as if they had come over TLS.
    if sock.available > 0
      sock.shut
      raise ConnectionNotEstablished, "the database server sent unencrypted data before the TLS handshake"
    end
    store = X509::TrustStore.new
    begin
      if verify < 2
        if rootcert.empty?
          store = TLS.trust_store
        else
          unless File.file?(rootcert)
            sock.shut
            raise ConnectionNotEstablished, "sslrootcert #{rootcert} does not exist"
          end
          store.add_pem(File.read(rootcert).force_encoding(Encoding::BINARY))
          if store.count == 0
            sock.shut
            raise ConnectionNotEstablished, "sslrootcert #{rootcert} holds no certificate Rusp can read"
          end
        end
      end
      tcp = TCPClient.new(sock.fd, timeout_ms)
      tls = TLS::Connection.handshake_verify(tcp, host, store, verify, alpn)
      TLSDBSocket.new(sock.fd, timeout_ms, tls, tcp)
    rescue TLS::Error, Net::Error => e
      sock.shut
      raise ConnectionNotEstablished, "TLS with the database at #{host} failed: #{e.message}"
    end
  end

  # Starts TLS on a fresh PostgreSQL connection (SSLRequest, then the
  # handshake) as `mode` asks; answers the socket to use from now on.
  #: (Rusp::DBSocket, String, String, String, Integer) -> Rusp::DBSocket
  def self.db_tls_start(sock, host, mode, rootcert, timeout_ms)
    verify = Rusp.db_tls_verify(mode, rootcert)
    sock.send_bytes(Wire.be32(8) + Wire.be32(80_877_103)) # SSLRequest
    sock.fill_to(1)
    answer = sock.read_u8
    if answer != 83 # 'S'
      return sock if answer == 78 && mode == "prefer" # 'N': no TLS here, plain TCP
      sock.shut
      raise ConnectionNotEstablished, "sslmode=#{mode}: the database server does not accept TLS connections"
    end
    Rusp.db_tls_wrap(sock, host, verify, rootcert, timeout_ms, "postgresql")
  end
end
