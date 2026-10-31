# frozen_string_literal: true

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "cougar"

require "minitest/autorun"
require "socket"

# Ruby 4.0's TCPSocket.new can write a stray byte to whatever file descriptor
# reuses its resolver's notification pipe, when connecting to a name with both
# IPv4 and IPv6 addresses such as localhost (fixed on master by ruby/ruby
# b42fdd9ef). The servers under test share this process, so the byte can land
# at the start of a response. Connect the old way, which has no such pipe.
Socket.tcp_fast_fallback = false

module CougarTest
  # How long a test waits on a socket or a condition before giving up, so a
  # broken server fails the test instead of hanging the suite.
  TIMEOUT = 5

  # Fails a test that hangs instead of letting it hang the whole suite. A
  # broken server usually shows up as a read or a join that never returns.
  module Watchdog
    TEST_TIMEOUT = 60

    class Hung < StandardError; end

    def before_setup
      test_thread = Thread.current
      @watchdog = Thread.new do
        sleep TEST_TIMEOUT
        test_thread.raise(Hung, "#{name} was still running after #{TEST_TIMEOUT}s")
      end
      super
    end

    def after_teardown
      super
    ensure
      @watchdog&.kill
    end
  end
  Minitest::Test.include(Watchdog)

  # Helpers for testing Cougar from the outside: start a real server and talk
  # HTTP to it over sockets. Tests built on these should keep passing however
  # the server is implemented, so assert on what a client can observe and not
  # on how the server gets there.
  module ServerHelpers
    Response = Struct.new(:status, :headers, :body)

    # Servers started here are stopped after each test.
    def start_server(app, workers: 2)
      server = Cougar::Server.new(app, host: "127.0.0.1", port: 0, workers: workers)
      (@started_servers ||= []) << server
      # Keep the startup banner out of the test output.
      capture_io { server.start }
      server
    end

    def stop_server(server)
      server.stop
      stopper = Thread.new { server.join }
      stopper.join(TIMEOUT) or flunk "the server was still running #{TIMEOUT}s after being stopped"
    end

    def after_teardown
      @client_sockets&.each(&:close)
      @started_servers&.each { |server| stop_server(server) }
      super
    end

    def connect(server = @server)
      socket = TCPSocket.new(server.host, server.port)
      socket.timeout = TIMEOUT
      socket.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
      (@client_sockets ||= []) << socket
      socket
    end

    def raw_request(method, path, body: nil, headers: {}, version: "HTTP/1.1")
      request = +"#{method} #{path} #{version}\r\nHost: localhost\r\n"
      headers.each { |name, value| request << "#{name}: #{value}\r\n" }
      request << "Content-Length: #{body.bytesize}\r\n" if body
      request << "\r\n"
      request = request.b
      request << body.b if body
      request
    end

    def request(socket, method, path, **options)
      socket.write(raw_request(method, path, **options))
      read_response(socket)
    end

    # Reads one response. Header names are downcased, and a header sent more
    # than once maps to an Array of its values. Returns nil if the server
    # closed the connection instead of responding.
    def read_response(socket, method: "GET")
      status_line = socket.gets("\r\n") or return nil
      assert_match %r{\AHTTP/1\.[01] \d{3}( [^\r\n]*)?\r\n\z}, status_line
      status = Integer(status_line[9, 3])

      headers = {}
      while (line = socket.gets("\r\n")) != "\r\n"
        flunk "connection closed in the middle of the headers" unless line
        name, value = line.chomp("\r\n").split(/:[ \t]*/, 2)
        name = name.downcase
        headers[name] = headers.key?(name) ? [*headers[name], value] : value
      end

      body =
        if method == "HEAD" || status < 200 || status == 204 || status == 304
          +""
        elsif headers["transfer-encoding"]&.include?("chunked")
          read_chunked_body(socket)
        elsif (length = headers["content-length"])
          socket.read(Integer(length))
        else
          socket.read
        end

      Response.new(status, headers, body)
    end

    def read_chunked_body(socket)
      body = +"".b
      loop do
        size = Integer(socket.gets("\r\n")[/\A\h+/], 16)
        body << socket.read(size) if size > 0
        socket.gets("\r\n")
        return body if size == 0
      end
    end

    # True once the server has closed the connection without sending
    # anything more.
    def closed_by_server?(socket)
      socket.wait_readable(TIMEOUT) && socket.read_nonblock(1, exception: false).nil?
    rescue Errno::ECONNRESET
      true
    end

    # True if a request on the connection is refused. For a connection the
    # server never accepted, it can't be closed_by_server?.
    def dead?(socket)
      socket.write(raw_request("GET", "/"))
      closed_by_server?(socket)
    rescue Errno::EPIPE, Errno::ECONNRESET
      true
    end

    def monotonic_now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def wait_until(description, timeout: TIMEOUT)
      deadline = monotonic_now + timeout
      until (result = yield)
        flunk "timed out waiting for #{description}" if monotonic_now > deadline
        sleep 0.01
      end
      result
    end

    # Takes a message from a Ractor::Port, failing rather than hanging if
    # none arrives.
    def receive_from(port, description)
      receiver = Thread.new { port.receive }
      unless receiver.join(TIMEOUT)
        # Don't leave it to take a later test's message.
        receiver.kill
        flunk "timed out waiting for #{description}"
      end
      receiver.value
    end

    # This process's open file descriptors, to check the server isn't leaking
    # sockets.
    def open_fds
      Dir.children("/dev/fd").size
    end

    # Shrinks the server's timeouts for the length of the block so tests can
    # watch them fire. This is the one place the suite reaches into Cougar's
    # internals; if the timeouts become server options, only this needs to
    # change. Start the server inside the block.
    def with_short_timeouts(keepalive: nil, read: nil, write: nil)
      swaps = []
      swaps << [Cougar::RactorWorker, :KEEPALIVE_TIMEOUT, keepalive] if keepalive
      swaps << [Cougar::RactorWorker, :READ_TIMEOUT, read] if read
      swaps << [Cougar::Request, :WRITE_TIMEOUT, write] if write

      originals = swaps.map do |mod, name, value|
        original = mod.const_get(name)
        mod.send(:remove_const, name)
        mod.const_set(name, value)
        [mod, name, original]
      end
      yield
    ensure
      originals&.each do |mod, name, original|
        mod.send(:remove_const, name)
        mod.const_set(name, original)
      end
    end
  end
end
