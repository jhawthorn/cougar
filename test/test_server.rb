# frozen_string_literal: true

require "test_helper"
require "tmpdir"
require "fileutils"

class TestServer < Minitest::Test
  include CougarTest::ServerHelpers

  class TestApp
    def self.call(env)
      case env["PATH_INFO"]
      when "/wait"
        # Signals that it has the request, then holds on to it until the
        # test lets go. Coordinating through files lets tests that need a
        # request in flight avoid depending on timing.
        params = env["QUERY_STRING"].split("&").to_h { |pair| pair.split("=", 2) }
        File.write(params["started"], "")
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + CougarTest::TIMEOUT
        until File.exist?(params["release"]) || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
          sleep 0.01
        end
      when "/big"
        return [200, {}, ["x" * Integer(env["QUERY_STRING"])]]
      when "/raise"
        raise "boom"
      end

      [200, {}, ["OK"]]
    end
  end

  def setup
    @tmpdir = Dir.mktmpdir("cougar-test")
  end

  def teardown
    FileUtils.rm_rf(@tmpdir)
  end

  # Sends a request the app holds on to, and returns once the app has it,
  # with the socket and a proc that lets the request finish.
  def start_held_request(name = "request")
    started = File.join(@tmpdir, "#{name}-started")
    release = File.join(@tmpdir, "#{name}-release")
    socket = connect
    socket.write(raw_request("GET", "/wait?started=#{started}&release=#{release}"))
    wait_until("the app to receive the #{name}") { File.exist?(started) }
    [socket, -> { File.write(release, "") }]
  end
  
  def test_server_initialization
    server = Cougar::Server.new(TestApp)
    
    assert_equal TestApp, server.app
    assert_equal "localhost", server.host
    assert_equal 9292, server.port
    assert_equal 8, server.workers  # Default from ENV.fetch("RUBY_MAX_CPU", 8)
  end
  
  def test_server_initialization_with_custom_options
    server = Cougar::Server.new(TestApp, host: "0.0.0.0", port: 3000, workers: 4)
    
    assert_equal TestApp, server.app
    assert_equal "0.0.0.0", server.host
    assert_equal 3000, server.port
    assert_equal 4, server.workers
  end
  
  def test_server_respects_ruby_max_cpu_env
    original_env = ENV["RUBY_MAX_CPU"]
    ENV["RUBY_MAX_CPU"] = "12"
    
    server = Cougar::Server.new(TestApp)
    
    assert_equal 12, server.workers
  ensure
    if original_env
      ENV["RUBY_MAX_CPU"] = original_env
    else
      ENV.delete("RUBY_MAX_CPU")
    end
  end
  
  def test_server_defaults_to_8_workers_when_env_not_set
    original_env = ENV["RUBY_MAX_CPU"]
    ENV.delete("RUBY_MAX_CPU")
    
    server = Cougar::Server.new(TestApp)
    
    assert_equal 8, server.workers
  ensure
    ENV["RUBY_MAX_CPU"] = original_env if original_env
  end

  def test_start_listens_on_an_ephemeral_port
    @server = start_server(TestApp)

    refute_equal 0, @server.port
    assert_equal "OK", request(connect, "GET", "/").body
  end

  def test_status_reports_on_each_worker
    @server = start_server(TestApp, workers: 3)

    assert_equal 3, @server.status.size
  end

  def test_join_waits_until_stopped
    @server = start_server(TestApp)

    joiner = Thread.new { @server.join }
    refute joiner.join(0.2), "join returned before the server was stopped"

    @server.stop
    assert joiner.join(CougarTest::TIMEOUT), "join didn't return after stop"
  end

  def test_run_starts_and_waits_until_stopped
    server = Cougar::Server.new(TestApp, host: "127.0.0.1", port: 0, workers: 1)
    runner = nil
    capture_io do
      runner = Thread.new { server.run }
      wait_until("the server to listen") { server.port != 0 }

      # Once its only worker has answered, the server has finished starting.
      assert_equal "OK", request(connect(server), "GET", "/").body
    end
    refute runner.join(0.1), "run returned while the server was still up"

    server.stop
    assert runner.join(CougarTest::TIMEOUT), "run didn't return after stop"
  end

  def test_stop_closes_the_listener
    @server = start_server(TestApp)
    port = @server.port

    stop_server(@server)

    assert_raises(Errno::ECONNREFUSED) { TCPSocket.new("127.0.0.1", port) }
  end

  def test_stop_is_idempotent
    @server = start_server(TestApp)

    @server.stop
    @server.stop
    @server.join
  end

  def test_stop_lets_an_in_flight_request_finish
    @server = start_server(TestApp)
    socket, release = start_held_request

    @server.stop
    sleep 0.1
    release.call

    assert_equal "OK", read_response(socket).body
    assert closed_by_server?(socket)
    @server.join
  end

  def test_a_slow_request_does_not_hold_up_other_workers
    @server = start_server(TestApp, workers: 2)
    held, release = start_held_request

    assert_equal "OK", request(connect, "GET", "/").body

    release.call
    assert_equal "OK", read_response(held).body
  end

  def test_does_not_leak_connections
    @server = start_server(TestApp)
    # Warm up, so anything opened once and kept isn't counted as a leak.
    request(connect, "GET", "/", headers: {"Connection" => "close"})
    baseline = open_fds

    50.times do |i|
      socket = connect
      case i % 3
      when 0 then request(socket, "GET", "/", headers: {"Connection" => "close"})
      when 1 then request(socket, "GET", "/")
      when 2 then socket.write("GET / HTTP/1.1\r\n")
      end
      socket.close
    end

    wait_until("the server to close its side of every connection") { open_fds <= baseline }
  end

  def test_app_errors_are_logged_and_the_worker_carries_on
    @server = start_server(TestApp, workers: 1)

    _out, err = capture_subprocess_io do
      socket = connect
      socket.write(raw_request("GET", "/raise"))
      socket.read

      assert_equal "OK", request(connect, "GET", "/").body
    end

    assert_match(/RuntimeError: boom/, err)
  end

  def test_closes_idle_connections_after_the_keepalive_timeout
    with_short_timeouts(keepalive: 0.5) do
      @server = start_server(TestApp)
      connected = monotonic_now
      never_used = connect
      used = connect
      assert_equal "OK", request(used, "GET", "/").body

      assert closed_by_server?(never_used)
      assert closed_by_server?(used)
      assert_operator monotonic_now - connected, :>=, 0.5
    end
  end

  def test_closes_connections_stalled_mid_request_after_the_keepalive_timeout
    with_short_timeouts(keepalive: 0.5) do
      @server = start_server(TestApp)
      socket = connect
      socket.write("GET / HTTP/1.1\r\nHost: loc")

      assert closed_by_server?(socket)
    end
  end

  def test_busy_connections_outlive_the_keepalive_timeout
    with_short_timeouts(keepalive: 0.6) do
      @server = start_server(TestApp)
      socket = connect
      started = monotonic_now

      while monotonic_now - started < 1.5
        assert_equal "OK", request(socket, "GET", "/").body
        sleep 0.1
      end
    end
  end

  def test_gives_up_on_a_client_that_stops_reading
    size = 64 * 1024 * 1024
    with_short_timeouts(write: 0.2) do
      @server = start_server(TestApp, workers: 1)
      stalled = connect
      stalled.write(raw_request("GET", "/big?#{size}"))

      # The only worker has to drop the stalled client to serve this.
      assert_equal "OK", request(connect, "GET", "/").body

      assert_operator stalled.read.bytesize, :<, size
    end
  end
  def test_a_client_that_resets_before_being_accepted_does_not_take_down_a_worker
    @server = start_server(TestApp, workers: 1)
    held, release = start_held_request

    # Waits to be accepted while the only worker is busy, then resets.
    reset = connect
    reset.setsockopt(Socket::Option.linger(true, 0))
    reset.close

    release.call
    assert_equal "OK", read_response(held).body
    assert_equal "OK", request(connect, "GET", "/").body
  end
end
