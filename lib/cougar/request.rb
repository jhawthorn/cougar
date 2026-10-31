# frozen_string_literal: true

require "stringio"
require "picohttp"
require_relative "http_statuses"
require_relative "rack/error_stream"
require_relative "rack/empty_input"

module Cougar
  SERVER_SOFTWARE = "Cougar/#{VERSION}".freeze


  class Request
    # Raised when the client stops accepting a response mid-way.
    class TimeoutError < StandardError; end

    # Raised for a request that can't be served as sent. Answer it with
    # #reject and close the connection.
    class Rejected < StandardError
      attr_reader :status

      def initialize(status, message)
        super(message)
        @status = status
      end
    end

    def initialize(client)
      @client = client
      @buffer = String.new
      @read_buf = String.new(capacity: 16384)
      @remote_addr = client.respond_to?(:remote_address) ? client.remote_address.ip_address : "127.0.0.1"
      reset_for_next_request
    end

    def reset_for_next_request
      if @body_offset
        content_length = @env&.fetch("CONTENT_LENGTH", "0").to_i
        consumed = @body_offset + content_length
        if consumed >= @buffer.bytesize
          @buffer.clear
        else
          @buffer = @buffer.byteslice(consumed, @buffer.bytesize - consumed)
        end
      end
      @env = nil
      @body_offset = nil
    end

    # The blank line ending the headers. picohttp, like RFC 9112 allows,
    # takes a bare LF as a line ending as well as CRLF.
    HEADER_END = /\n\r?\n/

    def has_buffered_data?
      !@buffer.empty?
    end

    # Parses a request from the buffered data, reading whatever more the
    # client has sent without blocking. Returns true once a complete request
    # (headers and any body) is available, false if the client disconnected,
    # and :wait_readable if more data has to arrive first. Call again once
    # the client is readable to continue where it left off.
    def parse
      loop do
        if @env.nil? && !@buffer.empty?
          begin
            @env = Picohttp.parse_request_env(@buffer)
          rescue Picohttp::ParseError => e
            raise Rejected.new(400, e.message)
          end

          if @env
            # Find where headers end and body begins
            header_end = @buffer.byteindex(HEADER_END)
            @body_offset = header_end + (@buffer.getbyte(header_end + 1) == 13 ? 3 : 2)

            length_header = @env["CONTENT_LENGTH"]
            if length_header && !length_header.match?(/\A\d+\z/)
              # Negative, not a number, or more than one.
              raise Rejected.new(400, "Invalid Content-Length: #{length_header}")
            end

            # Cougar doesn't decode chunked or any other transfer coding,
            # and reading the body by Content-Length instead could serve
            # part of it as another request. RFC 9112 asks for a 501.
            if @env.key?("HTTP_TRANSFER_ENCODING")
              raise Rejected.new(501, "Transfer-Encoding is not supported")
            end

            # RFC 9112 requires a Host header in HTTP/1.1, and a 400 for a
            # request without one. picohttp may check this itself in future.
            if @env["SERVER_PROTOCOL"] != "HTTP/1.0" && !@env.key?("HTTP_HOST")
              raise Rejected.new(400, "Missing Host header")
            end
          end
        end

        if @env
          content_length = @env["CONTENT_LENGTH"]&.to_i || 0
          if @buffer.bytesize - @body_offset >= content_length
            # Add additional Rack environment variables
            setup_rack_env

            setup_request_body(content_length)

            return true
          end
        end

        # Need more data
        case (ret = @client.read_nonblock(16384, @read_buf, exception: false))
        when nil
          return false
        when :wait_readable
          return :wait_readable
        else
          @buffer << ret
        end
      end
    rescue EOFError
      false
    end

    def env
      @env
    end

    WRITE_TIMEOUT = 10
    SOCKET_WRITE_ERR_MSG = "Socket timeout writing data"

    def fast_write(str)
      n = 0
      byte_size = str.bytesize
      while n < byte_size
        ret = @client.write_nonblock(n.zero? ? str : str.byteslice(n..-1), exception: false)
        if :wait_writable == ret
          unless @client.wait_writable(WRITE_TIMEOUT)
            raise TimeoutError, SOCKET_WRITE_ERR_MSG
          end
        else
          n += ret
        end
      end
    end

    def respond(status, headers, body, keepalive: true)
      if @env["SERVER_PROTOCOL"] == "HTTP/1.0"
        status_line = HttpStatuses.status_line_10(status)
        should_keepalive = false
      else
        status_line = HttpStatuses.status_line_11(status)
        should_keepalive = keepalive && !@env["HTTP_CONNECTION"]&.casecmp?("close")
      end

      headers["connection"] = should_keepalive ? "keep-alive" : "close"

      chunks = body
      if !headers["content-length"] && status >= 200 && status != 204 && status != 304
        chunks = []
        length = 0
        body.each do |chunk|
          chunks << chunk
          length += chunk.bytesize
        end
        headers["content-length"] = length.to_s
      end

      # The response is bytes. Text and binary chunks can't be mixed with <<
      # once either has non-ASCII characters.
      buf = String.new
      buf.append_as_bytes(status_line)
      headers.each do |name, value|
        case value
        when Array
          value.each do |v|
            buf.append_as_bytes(name, ": ", v, "\r\n")
          end
        else
          buf.append_as_bytes(name, ": ", value, "\r\n")
        end
      end
      buf.append_as_bytes("\r\n")

      chunks.each do |chunk|
        buf.append_as_bytes(chunk)
      end
      fast_write(buf)

      should_keepalive
    ensure
      # Rack requires this however the response went.
      body.close if body.respond_to?(:close)
    end

    # Answers a request that raised Rejected. Best effort, since the
    # connection is about to close anyway.
    def reject(status)
      @client.write_nonblock("#{HttpStatuses.status_line_11(status)}connection: close\r\ncontent-length: 0\r\n\r\n", exception: false)
    rescue IOError, SystemCallError
      # The client is already gone.
    end

    RACK_ENV_CONST = {
      "rack.version" => [1, 3].freeze,
      "rack.url_scheme" => "http",
      "rack.errors" => Cougar::Rack::ERROR_STREAM,
      "rack.multithread" => false,
      "rack.multiprocess" => true,
      "rack.run_once" => false,
      "SERVER_SOFTWARE" => SERVER_SOFTWARE,
    }.freeze

    private

    def setup_rack_env
      @env["REMOTE_ADDR"] = @remote_addr
      # Rack requires SERVER_NAME, which picohttp takes from the Host header.
      # An HTTP/1.0 request needn't have one, and it may be empty. Don't use
      # the address the client connected to instead: behind a load balancer
      # that's the server's internal address, and it would end up in
      # redirects. Leave SERVER_PORT unset, which Rack allows, for the same
      # reason.
      server_name = @env["SERVER_NAME"]
      @env["SERVER_NAME"] = "localhost" if server_name.nil? || server_name.empty?
      @env.update(RACK_ENV_CONST)
    end

    def setup_request_body(content_length)
      if content_length == 0
        @env["rack.input"] = Cougar::Rack::EMPTY_INPUT
        return
      end

      @env["rack.input"] = StringIO.new(@buffer.byteslice(@body_offset, content_length))
    end

    def status_text(code)
      HttpStatuses.text_for(code)
    end
  end
end
