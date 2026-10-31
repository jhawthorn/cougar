# frozen_string_literal: true

require "test_helper"
require "rackup"
require "rbconfig"
require "tmpdir"

class TestRackupHandler < Minitest::Test
  include CougarTest::ServerHelpers

  class TestApp
    def self.call(env)
      [200, {"content-type" => "text/plain"}, ["served by rackup handler"]]
    end
  end

  # Looked up by name, the way rackup finds it.
  def handler
    Rackup::Handler.get("cougar")
  end

  def test_rackup_finds_the_handler
    refute_nil handler
    assert_respond_to handler, :run
  end

  def test_valid_options
    assert_equal %w[Host Port], handler.valid_options.keys.map { |key| key.split("=").first }
  end

  def test_host_and_port_default_to_localhost_9292
    server = catch(:not_running) do
      handler.run(TestApp) { |server| throw :not_running, server }
    end

    assert_equal "localhost", server.host
    assert_equal 9292, server.port
  end

  def test_rackup_command_serves_with_cougar
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "config.ru"), <<~RUBY)
        run Ractor.shareable_lambda { |env| [200, {}, ["hello from rackup"]] }
      RUBY
      port = TCPServer.open("127.0.0.1", 0) { |listener| listener.addr[1] }
      output, writer = IO.pipe
      # No environment, so rackup doesn't wrap the app in its development
      # middleware.
      pid = Process.spawn(
        RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), Gem.bin_path("rackup", "rackup"),
        "-s", "cougar", "-E", "none", "-o", "127.0.0.1", "-p", port.to_s,
        chdir: dir, in: File::NULL, out: writer, err: writer
      )
      writer.close

      socket = wait_until("rackup to start cougar") do
        TCPSocket.new("127.0.0.1", port)
      rescue Errno::ECONNREFUSED
        flunk "rackup exited:\n#{output.read}" if Process.wait(pid, Process::WNOHANG)
        nil
      end
      socket.timeout = CougarTest::TIMEOUT

      assert_equal "hello from rackup", request(socket, "GET", "/").body
    ensure
      if pid
        Process.kill(:KILL, pid)
        Process.wait(pid)
      end
      output&.close
    end
  end
end
