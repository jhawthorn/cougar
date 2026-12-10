# frozen_string_literal: true

require "test_helper"
require "rack"
require "rack/lint"
require "tmpdir"

# Cougar's side of the Rack contract: the env it builds, the streams it
# provides, and how it treats the app and its response.
class TestRack < Minitest::Test
  include CougarTest::ServerHelpers

  # Rack::Lint runs inside the server's workers, which may be Ractors. It
  # reads a couple of constants rack never changes but doesn't freeze, so
  # freeze them for it.
  Ractor.make_shareable(Rack::Utils::STATUS_WITH_NO_ENTITY_BODY)
  Ractor.make_shareable(Rack::Lint::Wrapper::BODY_METHODS)
  Ractor.make_shareable(Rack::Lint::Wrapper::StreamWrapper::REQUIRED_METHODS)

  # Uses rack.input and rack.errors the ways an app may, so that Lint checks
  # them too.
  module LintedApp
    LINT = Ractor.make_shareable(Rack::Lint.new(lambda do |env|
      input = env["rack.input"]
      input.gets
      input.read(1)
      input.read(1, +"")
      input.read
      input.each { }
      env["rack.errors"].write("")
      env["rack.errors"].flush
      body = env["REQUEST_METHOD"] == "HEAD" ? [] : ["Lint OK"]
      [200, {"content-type" => "text/plain"}, body]
    end))

    def self.call(env)
      LINT.call(env)
    rescue Rack::Lint::LintError => e
      [500, {"content-type" => "text/plain"}, ["Rack::Lint: #{e.message}"]]
    end
  end

  module EnvApp
    REPORTED = %w[
      REQUEST_METHOD SCRIPT_NAME PATH_INFO QUERY_STRING SERVER_NAME SERVER_PORT
      SERVER_PROTOCOL CONTENT_TYPE CONTENT_LENGTH REMOTE_ADDR HTTP_HOST HTTP_X_CUSTOM
      rack.url_scheme
    ].freeze

    def self.call(env)
      case env["PATH_INFO"]
      when "/input"
        # How rack.input answers a series of calls, to compare with an
        # IO holding the same body.
        input = env["rack.input"]
        results = [input.read(3), input.gets, input.read(2, +"buffer"), input.read, input.read(1), input.read, input.gets]
        [200, {}, [results.inspect]]
      when "/each"
        lines = []
        env["rack.input"].each { |line| lines << line }
        [200, {}, [lines.inspect]]
      when "/errors"
        env["rack.errors"].puts "puts to rack.errors"
        env["rack.errors"].write "write to rack.errors\n"
        env["rack.errors"].flush
        [200, {}, ["logged"]]
      when "/mutate"
        # Whatever an app does to its env shouldn't leak into the next one.
        leaked = env.key?("app.leak")
        env["app.leak"] = true
        env["HTTP_X_CUSTOM"] = "changed by the app"
        [200, {}, [leaked ? "leaked" : "fresh"]]
      else
        [200, {}, [REPORTED.map { |key| "#{key}=#{env[key].inspect}" }.join("\n")]]
      end
    end
  end

  # Reports each response body it's asked to close.
  module ClosingApp
    # Marked shareable here so workers needn't check: on Ruby 4.1.0dev,
    # checking a Port from another Ractor during GC marking crashes.
    CLOSED = Ractor.make_shareable(Ractor::Port.new)

    class Body
      def initialize(path, chunks)
        @path = path
        @chunks = chunks
      end

      def each(&block)
        @chunks.each(&block)
      end

      def close
        CLOSED.send(@path)
      end
    end

    def self.call(env)
      path = env["PATH_INFO"]
      case path
      when "/with-length" then [200, {"content-length" => "5"}, Body.new(path, ["Hello"])]
      when "/big" then [200, {}, Body.new(path, ["x" * (32 * 1024 * 1024)])]
      else [200, {}, Body.new(path, ["Hello"])]
      end
    end
  end

  # Answers with Streaming Bodies (a body with call, not each), which write
  # to the stream they're given, keep it for a thread, or move it to
  # whoever receives on TAKEN, in another Ractor.
  module StreamingApp
    TAKEN = Ractor.make_shareable(Ractor::Port.new)

    class Body
      def initialize(path, &block)
        @path = path
        @block = block
      end

      def call(stream) = @block.call(stream)

      def close
        ClosingApp::CLOSED.send(@path)
      end
    end

    def self.call(env)
      path = env["PATH_INFO"]
      body =
        case path
        when "/stream"
          Body.new(path) { |stream| stream.write("Hello"); stream << " World"; stream.close }
        when "/later"
          # Returns at once, and finishes from a thread of its own.
          Body.new(path) { |stream| Thread.new { sleep 0.3; stream.write("later"); stream.close } }
        when "/move"
          Body.new(path) { |stream| TAKEN.send(stream, move: true) }
        when "/raise"
          Body.new(path) { |stream| stream.write("partial"); raise "boom" }
        else
          return [200, {}, ["OK"]]
        end
      [200, {"content-type" => "text/plain"}, body]
    end
  end

  module LintedStreamingApp
    LINT = Ractor.make_shareable(Rack::Lint.new(StreamingApp))

    def self.call(env) = LINT.call(env)
  end

  # A response read until the server closes the connection, which is how a
  # streamed one ends: its head and its body.
  def read_to_close(socket)
    head, body = socket.read.split("\r\n\r\n", 2)
    [head, body]
  end

  def env_report(response)
    response.body.lines(chomp: true).to_h { |line| line.split("=", 2) }
  end

  def assert_lint_ok(request_data)
    @server ||= start_server(LintedApp)
    socket = connect
    socket.write(request_data)
    method = request_data[/\A\S+/]
    response = read_response(socket, method: method)

    refute_nil response, "server closed the connection on #{request_data.inspect}"
    assert_equal "Lint OK", response.body, request_data.inspect unless method == "HEAD"
    assert_equal 200, response.status
  end

  def test_rack_lint_accepts_a_simple_get
    assert_lint_ok raw_request("GET", "/")
  end

  def test_rack_lint_accepts_a_query_string_and_host_with_port
    assert_lint_ok "GET /search?q=cougar&page=2 HTTP/1.1\r\nHost: example.com:8080\r\nAccept: */*\r\n\r\n"
  end

  def test_rack_lint_accepts_a_form_post
    assert_lint_ok raw_request("POST", "/form", body: "a=1&b=2\nc=3",
      headers: {"Content-Type" => "application/x-www-form-urlencoded"})
  end

  def test_rack_lint_accepts_a_binary_body
    assert_lint_ok raw_request("PUT", "/upload", body: Random.new(2).bytes(64 * 1024),
      headers: {"Content-Type" => "application/octet-stream"})
  end

  def test_rack_lint_accepts_a_request_with_an_empty_body
    assert_lint_ok raw_request("POST", "/form", body: "")
  end

  def test_rack_lint_accepts_http_1_0_with_a_host
    assert_lint_ok raw_request("GET", "/", version: "HTTP/1.0")
  end

  def test_rack_lint_accepts_a_request_without_a_host
    assert_lint_ok "GET / HTTP/1.0\r\n\r\n"
    assert_lint_ok "GET / HTTP/1.1\r\nHost:\r\n\r\n"
  end

  def test_rack_lint_accepts_other_methods
    %w[HEAD DELETE OPTIONS PATCH].each do |method|
      assert_lint_ok raw_request(method, "/resource")
    end
  end

  def test_request_line_and_headers
    @server = start_server(EnvApp)
    response = request(connect, "POST", "/a/b%20c?x=1&y=%2F",
      body: "{}", headers: {"Content-Type" => "application/json", "X-Custom" => "custom value"})

    env = env_report(response)
    assert_equal '"POST"', env["REQUEST_METHOD"]
    assert_equal '""', env["SCRIPT_NAME"]
    assert_equal '"/a/b%20c"', env["PATH_INFO"]
    assert_equal '"x=1&y=%2F"', env["QUERY_STRING"]
    assert_equal '"application/json"', env["CONTENT_TYPE"]
    assert_equal '"2"', env["CONTENT_LENGTH"]
    assert_equal '"custom value"', env["HTTP_X_CUSTOM"]
    assert_equal '"HTTP/1.1"', env["SERVER_PROTOCOL"]
    assert_equal '"http"', env["rack.url_scheme"]
  end

  def test_server_name_and_port_come_from_the_host_header
    @server = start_server(EnvApp)
    socket = connect

    socket.write("GET / HTTP/1.1\r\nHost: example.com:8080\r\n\r\n")
    env = env_report(read_response(socket))
    assert_equal '"example.com"', env["SERVER_NAME"]
    assert_equal '"8080"', env["SERVER_PORT"]
    assert_equal '"example.com:8080"', env["HTTP_HOST"]
  end

  def test_without_a_host_server_name_is_localhost
    @server = start_server(EnvApp)

    ["GET / HTTP/1.0\r\n\r\n", "GET / HTTP/1.1\r\nHost:\r\n\r\n"].each do |data|
      socket = connect
      socket.write(data)
      env = env_report(read_response(socket))

      # Not the address the client connected to, which behind a load
      # balancer is the server's internal one.
      assert_equal '"localhost"', env["SERVER_NAME"], data.inspect
      assert_equal "nil", env["SERVER_PORT"], data.inspect
    end
  end

  def test_remote_addr_is_the_client_address
    @server = start_server(EnvApp)

    env = env_report(request(connect, "GET", "/"))

    assert_equal '"127.0.0.1"', env["REMOTE_ADDR"]
  end

  def test_rack_input_reads_like_an_io
    @server = start_server(EnvApp)

    ["line one\nline two\nend", ""].each do |body|
      io = StringIO.new(body.b)
      expected = [io.read(3), io.gets, io.read(2, +"buffer"), io.read, io.read(1), io.read, io.gets]

      response = request(connect, "POST", "/input", body: body)

      assert_equal expected.inspect, response.body, "for body #{body.inspect}"
    end
  end

  def test_rack_input_each_yields_lines
    @server = start_server(EnvApp)

    assert_equal ["one\n", "two\n", "three"].inspect, request(connect, "POST", "/each", body: "one\ntwo\nthree").body
    assert_equal [].inspect, request(connect, "GET", "/each").body
  end

  def test_rack_errors_goes_to_stderr
    @server = start_server(EnvApp)

    _out, err = capture_subprocess_io do
      assert_equal "logged", request(connect, "GET", "/errors").body
    end

    assert_includes err, "puts to rack.errors\n"
    assert_includes err, "write to rack.errors\n"
  end

  def test_each_request_gets_a_fresh_env
    @server = start_server(EnvApp, workers: 1)
    socket = connect

    responses = Array.new(3) do
      request(socket, "GET", "/mutate", headers: {"X-Custom" => "original"}).body
    end
    report = env_report(request(socket, "GET", "/", headers: {"X-Custom" => "original"}))

    assert_equal ["fresh"] * 3, responses
    assert_equal '"original"', report["HTTP_X_CUSTOM"]
  end

  # The app is called from the server's workers, which may be Ractors, so it
  # has to be something they can share or copy.

  class Greeter
    def initialize(greeting)
      @greeting = greeting
    end

    def call(env)
      [200, {}, ["#{@greeting}, #{env["PATH_INFO"].delete_prefix("/")}"]]
    end
  end

  def test_app_can_be_an_object_with_state
    @server = start_server(Greeter.new("Howdy"))

    assert_equal "Howdy, world", request(connect, "GET", "/world").body
  end

  def test_app_can_be_a_shareable_lambda
    @server = start_server(Ractor.shareable_lambda { |env| [200, {}, ["lambda #{env["PATH_INFO"]}"]] })

    assert_equal "lambda /x", request(connect, "GET", "/x").body
  end

  def test_app_can_come_from_a_rackup_file_with_middleware
    Dir.mktmpdir do |dir|
      config = File.join(dir, "config.ru")
      File.write(config, <<~RUBY)
        class Shout
          def initialize(app)
            @app = app
          end

          def call(env)
            status, headers, body = @app.call(env)
            [status, headers, body.map(&:upcase)]
          end
        end

        class Hello
          def self.call(env)
            [200, {"content-type" => "text/plain"}, ["hello from config.ru"]]
          end
        end

        use Shout
        run Hello
      RUBY
      app, = Rack::Builder.parse_file(config)

      @server = start_server(app)

      assert_equal "HELLO FROM CONFIG.RU", request(connect, "GET", "/").body
    end
  end

  def test_serves_the_example_app
    app, = Rack::Builder.parse_file(File.expand_path("../examples/config.ru", __dir__))
    @server = start_server(app)
    socket = connect

    assert_equal "Hello from Cougar!\n", request(socket, "GET", "/").body
    assert_equal '{"message":"Hello, World!"}', request(socket, "GET", "/json").body
    assert_equal 404, request(socket, "GET", "/missing").status
  end
  def test_the_response_body_is_closed
    @server = start_server(ClosingApp)
    socket = connect

    assert_equal "Hello", request(socket, "GET", "/without-length").body
    assert_equal "/without-length", receive_from(ClosingApp::CLOSED, "the body to be closed")

    assert_equal "Hello", request(socket, "GET", "/with-length").body
    assert_equal "/with-length", receive_from(ClosingApp::CLOSED, "the body to be closed")
  end

  def test_the_response_body_is_closed_when_the_client_goes_away
    @server = start_server(ClosingApp)
    socket = connect
    socket.write(raw_request("GET", "/big"))
    socket.close

    assert_equal "/big", receive_from(ClosingApp::CLOSED, "the body to be closed")
  end
  def test_a_streaming_body_writes_to_the_connection_until_it_closes_it
    @server = start_server(StreamingApp)
    socket = connect
    socket.write(raw_request("GET", "/stream"))

    head, body = read_to_close(socket)
    assert_match %r{\AHTTP/1.1 200 OK\r\n}, head
    assert_includes head, "connection: close"
    refute_match(/content-length|transfer-encoding/i, head)
    assert_equal "Hello World", body
    assert_equal "/stream", receive_from(ClosingApp::CLOSED, "the body to be closed")
  end

  def test_a_streaming_body_can_keep_the_stream_and_the_worker_serves_others
    @server = start_server(StreamingApp, workers: 1)
    streamed = connect
    streamed.write(raw_request("GET", "/later"))
    assert_equal "/later", receive_from(ClosingApp::CLOSED, "the body to be closed")

    assert_equal "OK", request(connect, "GET", "/").body
    _, body = read_to_close(streamed)
    assert_equal "later", body
  end

  def test_a_streaming_body_can_move_the_stream_to_another_ractor
    @server = start_server(StreamingApp, workers: 1)
    socket = connect
    socket.write(raw_request("GET", "/move"))
    stream = receive_from(StreamingApp::TAKEN, "the stream to be moved")
    receive_from(ClosingApp::CLOSED, "the body to be closed")

    assert_equal "OK", request(connect, "GET", "/").body
    stream.write("moved")
    stream.close
    head, body = read_to_close(socket)
    assert_match %r{\AHTTP/1.1 200 OK\r\n}, head
    assert_equal "moved", body
  end

  def test_a_streaming_body_that_raises_ends_the_response
    @server = start_server(StreamingApp, workers: 1)

    _, err = capture_subprocess_io do
      socket = connect
      socket.write(raw_request("GET", "/raise"))
      _, body = read_to_close(socket)
      assert_equal "partial", body
      assert_equal "/raise", receive_from(ClosingApp::CLOSED, "the body to be closed")
      assert_equal "OK", request(connect, "GET", "/").body
    end
    assert_includes err, "boom"
  end

  def test_a_streaming_body_is_not_called_for_a_head_request
    @server = start_server(StreamingApp)
    socket = connect
    socket.write(raw_request("HEAD", "/stream"))

    head, body = read_to_close(socket)
    assert_match %r{\AHTTP/1.1 200 OK\r\n}, head
    assert_empty body, "the body wasn't called"
    assert_equal "/stream", receive_from(ClosingApp::CLOSED, "the body to be closed")
  end

  def test_a_streaming_body_answers_http_1_0
    @server = start_server(StreamingApp)
    socket = connect
    socket.write(raw_request("GET", "/stream", version: "HTTP/1.0"))

    head, body = read_to_close(socket)
    assert_match %r{\AHTTP/1.0 200 OK\r\n}, head
    assert_equal "Hello World", body
    assert_equal "/stream", receive_from(ClosingApp::CLOSED, "the body to be closed")
  end

  def test_rack_lint_accepts_a_streaming_body
    @server = start_server(LintedStreamingApp)
    socket = connect
    socket.write(raw_request("GET", "/stream"))

    head, body = read_to_close(socket)
    assert_equal "Hello World", body, head
    assert_equal "/stream", receive_from(ClosingApp::CLOSED, "the body to be closed")
  end
end

