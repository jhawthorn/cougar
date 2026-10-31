# frozen_string_literal: true

require "test_helper"

# HTTP/1.1 behaviour as a client sees it, over real sockets.
class TestHTTP < Minitest::Test
  include CougarTest::ServerHelpers

  module App
    def self.call(env)
      query = env["QUERY_STRING"]
      case env["PATH_INFO"]
      when "/echo", "/admin"
        headers = {
          "content-type" => "application/octet-stream",
          "x-method" => env["REQUEST_METHOD"],
          "x-path" => env["PATH_INFO"],
        }
        [200, headers, [env["rack.input"].read]]
      when "/big"
        [200, {}, ["0123456789abcdef" * (Integer(query) / 16)]]
      when "/status"
        status = Integer(query)
        [status, {}, [204, 304].include?(status) ? [] : ["status #{status}"]]
      when "/chunks"
        [200, {"content-type" => "text/plain; charset=utf-8"}, ["héllo", " ", "wörld ✓"]]
      when "/text-and-binary"
        [200, {"content-disposition" => %(attachment; filename="résumé.txt")}, ["héllo ", "\xFF\xFE".b]]
      when "/content-length"
        [200, {"content-length" => "5"}, ["Hel", "lo"]]
      when "/cookies"
        [200, {"set-cookie" => ["a=1", "b=2"]}, ["cookies"]]
      else
        [200, {"content-type" => "text/plain"}, ["Hello World"]]
      end
    end
  end

  def setup
    @server = start_server(App)
  end

  def test_keeps_the_connection_alive_between_requests
    socket = connect

    20.times do |i|
      response = request(socket, "POST", "/echo", body: "request #{i}")
      assert_equal 200, response.status
      assert_equal "request #{i}", response.body
    end
  end

  def test_closes_the_connection_when_the_client_asks
    ["close", "Close", "CLOSE"].each do |value|
      socket = connect

      response = request(socket, "GET", "/", headers: {"Connection" => value})

      assert_equal "Hello World", response.body
      assert closed_by_server?(socket), "expected Connection: #{value} to close the connection"
    end
  end

  def test_closes_http_1_0_connections_after_responding
    socket = connect

    response = request(socket, "POST", "/echo", body: "old school", version: "HTTP/1.0")

    assert_equal 200, response.status
    assert_equal "old school", response.body
    assert closed_by_server?(socket)
  end

  def test_pipelined_requests_are_answered_in_order
    socket = connect
    socket.write(
      raw_request("POST", "/echo", body: "first") +
      raw_request("GET", "/") +
      raw_request("PUT", "/echo", body: "third")
    )

    first, second, third = Array.new(3) { read_response(socket) }

    assert_equal ["POST", "first"], [first.headers["x-method"], first.body]
    assert_equal "Hello World", second.body
    assert_equal ["PUT", "third"], [third.headers["x-method"], third.body]
  end

  # Three requests back to back. The last body looks like the end of a
  # header block, to catch a server that searches the body for one.
  PIPELINED = [
    "POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\n\r\nhello",
    "GET /echo?x=1 HTTP/1.1\r\nHost: localhost\r\n\r\n",
    "PUT /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: 4\r\n\r\n\r\n\r\n",
  ].join

  def assert_pipelined_responses(socket, message = nil)
    responses = Array.new(3) { read_response(socket) }
    assert_equal [["POST", "hello"], ["GET", ""], ["PUT", "\r\n\r\n"]],
      responses.map { |response| [response.headers["x-method"], response.body] },
      message
  end

  def test_requests_split_across_packets_at_every_byte
    socket = connect

    (1...PIPELINED.bytesize).each do |split|
      socket.write(PIPELINED.byteslice(0, split))
      sleep 0.001
      socket.write(PIPELINED.byteslice(split..))

      assert_pipelined_responses(socket, "split at byte #{split}")
    end
  end

  def test_requests_sent_one_byte_at_a_time
    socket = connect

    PIPELINED.each_char do |byte|
      socket.write(byte)
      sleep 0.001
    end

    assert_pipelined_responses(socket)
  end

  def test_bare_lf_line_endings
    socket = connect
    socket.write(
      "POST /echo HTTP/1.1\nHost: localhost\nContent-Length: 5\n\nhello" \
      "PUT /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: 3\r\n\nabc" \
      "GET /echo HTTP/1.1\r\nHost: localhost\r\n\r\n"
    )

    responses = Array.new(3) { read_response(socket) }

    assert_equal [["POST", "hello"], ["PUT", "abc"], ["GET", ""]],
      responses.map { |response| [response.headers["x-method"], response.body] }
  end

  def test_a_body_that_looks_like_a_request_is_not_served_as_one
    socket = connect
    smuggled = raw_request("GET", "/admin")

    upload = request(socket, "POST", "/echo", body: smuggled)
    after = request(socket, "GET", "/echo")

    assert_equal smuggled, upload.body
    assert_equal "/echo", after.headers["x-path"]
  end

  def test_chunked_request_bodies_are_refused_rather_than_misread
    socket = connect
    smuggled = raw_request("GET", "/admin")
    socket.write(
      "POST /echo HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n" \
      "#{smuggled.bytesize.to_s(16)}\r\n#{smuggled}\r\n0\r\n\r\n"
    )

    assert_equal 501, read_response(socket).status
    assert closed_by_server?(socket)
  end

  def test_large_binary_request_body
    body = Random.new(1).bytes(2 * 1024 * 1024)

    response = request(connect, "POST", "/echo", body: body)

    assert_equal 200, response.status
    assert_equal body.bytesize, response.body.bytesize
    assert_equal body, response.body
  end

  def test_large_response_body
    size = 8 * 1024 * 1024

    response = request(connect, "GET", "/big?#{size}")

    assert_equal 200, response.status
    assert_equal "0123456789abcdef" * (size / 16), response.body
  end

  def test_response_body_from_several_multibyte_chunks
    socket = connect

    response = request(socket, "GET", "/chunks")
    assert_equal "héllo wörld ✓".b, response.body

    # A miscounted length would leave the next response misframed.
    assert_equal "Hello World", request(socket, "GET", "/").body
  end

  def test_response_mixing_text_and_binary
    response = request(connect, "GET", "/text-and-binary")

    assert_equal 200, response.status
    assert_equal %(attachment; filename="résumé.txt").b, response.headers["content-disposition"]
    assert_equal "héllo \xFF\xFE".b, response.body
  end

  def test_app_supplied_content_length
    socket = connect

    response = request(socket, "GET", "/content-length")
    assert_equal "Hello", response.body
    assert_equal "5", response.headers["content-length"]

    assert_equal "Hello World", request(socket, "GET", "/").body
  end

  def test_responses_without_a_body
    socket = connect

    [204, 304].each do |status|
      response = request(socket, "GET", "/status?#{status}")
      assert_equal status, response.status
      assert_equal "Hello World", request(socket, "GET", "/").body, "after a #{status}"
    end
  end

  def test_status_codes
    socket = connect

    [200, 201, 202, 301, 302, 303, 307, 400, 401, 403, 404, 409, 422, 429, 500, 502, 503].each do |status|
      response = request(socket, "GET", "/status?#{status}")
      assert_equal status, response.status
      assert_equal "status #{status}", response.body
    end
  end

  def test_less_common_status_codes
    socket = connect

    [299, 308, 418, 425, 451, 599].each do |status|
      response = request(socket, "GET", "/status?#{status}")
      assert_equal status, response.status
      assert_equal "status #{status}", response.body
    end
  end

  def test_each_value_of_a_multi_value_header_is_sent
    response = request(connect, "GET", "/cookies")

    assert_equal ["a=1", "b=2"], response.headers["set-cookie"]
  end

  def test_concurrent_clients_each_get_their_own_responses
    threads = Array.new(16) do |client|
      Thread.new do
        socket = connect
        Array.new(25) do |i|
          request(socket, "POST", "/echo", body: "client #{client} request #{i}").body
        end
      ensure
        socket&.close
      end
    end

    threads.each_with_index do |thread, client|
      assert_equal Array.new(25) { |i| "client #{client} request #{i}" }, thread.value
    end
  end

  def test_clients_that_leave_early_do_not_disturb_the_server
    _out, err = capture_subprocess_io do
      # Hangs up partway through sending a request.
      partial = connect
      partial.write("POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: 100\r\n\r\nnot all")
      partial.close

      # Hangs up without reading a large response.
      impatient = connect
      impatient.write(raw_request("GET", "/big?#{16 * 1024 * 1024}"))
      impatient.close

      # Resets the connection, perhaps before the server has accepted it.
      reset = connect
      reset.write(raw_request("GET", "/big?#{16 * 1024 * 1024}"))
      reset.setsockopt(Socket::Option.linger(true, 0))
      reset.close

      3.times do
        assert_equal "Hello World", request(connect, "GET", "/").body
      end
    end

    assert_empty err
  end

  def test_malformed_requests_get_a_400_and_are_closed
    [
      "THIS IS NOT HTTP\r\n\r\n",
      "GET / HTTP/1.1\r\n\r\n",
      "GET / HTTP/1.1\r\nHost: localhost\r\nNot a header\r\n\r\n",
      "POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: -5\r\n\r\nhello",
      "POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: five\r\n\r\nhello",
      "POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\nContent-Length: 6\r\n\r\nhello!",
    ].each do |data|
      _out, err = capture_subprocess_io do
        socket = connect
        socket.write(data)

        assert_equal 400, read_response(socket)&.status, data.inspect
        assert closed_by_server?(socket), data.inspect
      end
      assert_empty err, data.inspect
    end

    assert_equal "Hello World", request(connect, "GET", "/").body
  end
end
