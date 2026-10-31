# frozen_string_literal: true

require "test_helper"
require "rbconfig"
require "tmpdir"
require "fileutils"

# Runs the cougar executable the way a user would.
class TestCLI < Minitest::Test
  include CougarTest::ServerHelpers

  EXE = File.expand_path("../exe/cougar", __dir__)
  LIB = File.expand_path("../lib", __dir__)

  CONFIG_RU = <<~RUBY
    class CliTestApp
      def self.call(env)
        if env["PATH_INFO"] == "/hang"
          # Lets the test know it has the request, then never finishes.
          File.write(env["QUERY_STRING"], "")
          sleep
        end
        [200, {"content-type" => "text/plain"}, ["RACK_ENV=\#{ENV["RACK_ENV"]}"]]
      end
    end

    run CliTestApp
  RUBY

  def setup
    @dir = Dir.mktmpdir("cougar-cli-test")
    @config = File.join(@dir, "config.ru")
    File.write(@config, CONFIG_RU)
  end

  def teardown
    if @pid && !exited?
      Process.kill(:KILL, @pid)
      Process.wait(@pid)
    end
    @output_reader&.close
    FileUtils.rm_rf(@dir)
  end

  # Unless a test sets it, RACK_ENV is unset for cougar whatever the
  # environment running the tests has.
  def spawn_cougar(*args, env: {})
    @output_reader, output_writer = IO.pipe
    @pid = Process.spawn(
      {"RACK_ENV" => nil}.merge(env),
      RbConfig.ruby, "-I", LIB, EXE, *args,
      chdir: @dir, in: File::NULL, out: output_writer, err: output_writer
    )
    output_writer.close
  end

  def exited?
    @status ||= Process.wait2(@pid, Process::WNOHANG)&.last
  end

  def wait_for_exit
    wait_until("cougar to exit") { exited? }
  end

  # Everything cougar printed. Only complete once it has exited.
  def output
    @output ||= @output_reader.read
  end

  # Starts cougar on a free port and waits until it's accepting connections.
  def boot(*args, env: {}, short_options: false)
    @port = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
    listen = short_options ? ["-b", "127.0.0.1", "-p", @port.to_s] : ["--bind", "127.0.0.1", "--port", @port.to_s]
    spawn_cougar(*listen, *args, env: env)

    wait_until("cougar to listen on port #{@port}") do
      flunk "cougar exited during startup:\n#{output}" if exited?
      TCPSocket.new("127.0.0.1", @port).close
      true
    rescue Errno::ECONNREFUSED
      false
    end
  end

  def cougar_socket
    socket = TCPSocket.new("127.0.0.1", @port)
    socket.timeout = CougarTest::TIMEOUT
    socket
  end

  def get(path)
    request(cougar_socket, "GET", path)
  end

  def test_version
    spawn_cougar("--version")

    assert wait_for_exit.success?
    assert_includes output, Cougar::VERSION
  end

  def test_help
    spawn_cougar("--help")

    assert wait_for_exit.success?
    %w[--port --bind --workers --environment --version --help].each do |option|
      assert_includes output, option
    end
  end

  def test_serves_the_given_rackup_file
    other = File.join(@dir, "other.ru")
    File.write(other, "run Ractor.shareable_lambda { |env| [200, {}, ['other app']] }")

    boot("--workers", "1", other)

    assert_equal "other app", get("/").body
  end

  def test_serves_config_ru_from_the_working_directory_by_default
    boot("--workers", "1")

    response = get("/")
    assert_equal 200, response.status
    assert_equal "RACK_ENV=development", response.body
  end

  def test_short_options
    boot("-w", "1", "-e", "staging", short_options: true)

    assert_equal "RACK_ENV=staging", get("/").body
  end

  def test_environment_option_sets_rack_env
    boot("--workers", "1", "--environment", "production")

    assert_equal "RACK_ENV=production", get("/").body
  end

  def test_rack_env_is_taken_from_the_environment
    boot("--workers", "1", env: {"RACK_ENV" => "test"})

    assert_equal "RACK_ENV=test", get("/").body
  end

  def assert_shuts_down_promptly_on(signal)
    boot("--workers", "2")
    idle = cougar_socket
    assert_equal 200, request(cougar_socket, "GET", "/").status

    Process.kill(signal, @pid)

    assert wait_for_exit.success?, "exit after SIG#{signal}: #{@status.inspect}\n#{output}"
    assert closed_by_server?(idle)
  end

  def test_shuts_down_promptly_on_term
    assert_shuts_down_promptly_on(:TERM)
  end

  def test_shuts_down_promptly_on_int
    assert_shuts_down_promptly_on(:INT)
  end

  def test_a_second_signal_forces_an_exit
    boot("--workers", "1")
    started = File.join(@dir, "hang-started")
    stuck = cougar_socket
    stuck.write(raw_request("GET", "/hang?#{started}"))
    wait_until("the app to receive the request") { File.exist?(started) }

    Process.kill(:INT, @pid)
    sleep 0.3
    refute exited?, "expected shutdown to wait for the request in progress"

    Process.kill(:INT, @pid)
    refute wait_for_exit.success?
  end
end
