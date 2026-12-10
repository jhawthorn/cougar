# frozen_string_literal: true

module Cougar
  class RactorWorker
    # Seconds to wait for a request to start, and for the rest of one.
    KEEPALIVE_TIMEOUT = 0.1
    READ_TIMEOUT = 10

    attr_reader :worker_id, :ractor

    def initialize(worker_id, listener, app)
      @worker_id = worker_id
      control_port_port = Ractor::Port.new

      # Ruby 4.1.0dev (97207692c2) can't copy an IO into a Ractor, so each
      # worker gets its own dup'd fd.
      listener = listener.dup
      listener.autoclose = false

      @ractor = Ractor.new(listener.fileno, app, worker_id, control_port_port) do |server_fd, app, worker_id, control_port_port|
        server = TCPServer.for_fd(server_fd)
        control_port = Ractor::Port.new
        worker_thread = Thread.current
        stopping = false

        control_thread = Thread.new do
          loop do
            case control_port.receive
            in :stop
              stopping = true
              server.close
              break
            in [:status, response_port]
              response_port.send({
                worker_id: worker_id,
                thread_status: worker_thread.status,
                alive: worker_thread.alive?
              })
            end
          end
        end
        control_port_port.send(control_port)

        until stopping
          begin
            client = server.accept
          rescue IOError, Errno::EBADF
            # Stopping
            break
          end

          begin
            client.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
            request = Cougar::Request.new(client)
          rescue SystemCallError
            # The client hung up before we got to it.
            client.close
            next
          end

          RactorWorker.serve(client, request, app, worker_id) { stopping }
          # A Streaming Body owns the connection, and closes it itself.
          client.close unless request.streaming?
        end

        server.close
        control_thread.join
      end

      @control_port = control_port_port.receive
      control_port_port.close
    end

    def stop
      @control_port.send(:stop)
    end

    def send_status_request(response_port)
      @control_port.send([:status, response_port])
    end

    def join
      @ractor.join
    end

    def self.serve(client, request, app, worker_id)
      loop do
        case request.parse
        when false
          # Client disconnected
          return
        when :wait_readable
          timeout = request.has_buffered_data? ? READ_TIMEOUT : KEEPALIVE_TIMEOUT
          return unless client.wait_readable(timeout)
          next
        end

        # Call the Rack app
        status, headers, body = app.call(request.env)

        # Send the response
        return unless request.respond(status, headers, body, keepalive: !yield)

        request.reset_for_next_request
      end
    rescue IOError, Errno::ECONNRESET, Errno::EPIPE, Cougar::Request::TimeoutError
      # The client went away or was too slow to take the response.
    rescue Cougar::Request::Rejected => e
      request.reject(e.status)
    rescue => e
      $stderr.puts "[Worker #{worker_id}] #{e.class}: #{e.message}"
      $stderr.puts e.backtrace
    end
  end
end
