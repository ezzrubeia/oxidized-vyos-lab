require 'securerandom'
require 'socket'

class SyslogReceiver
  attr_reader :token, :port

  def initialize
    @token = SecureRandom.hex(16)
    @socket = TCPServer.new('127.0.0.1', 0)
    @port = @socket.local_address.ip_port
  end

  def sender(event, remote_port)
    raise ArgumentError, 'Unknown lab event' unless %w[PROBE COMMIT].include?(event)
    raise ArgumentError, 'Invalid forwarded port' unless (1024..65535).cover?(remote_port)

    "exec /usr/bin/logger --tcp --server 127.0.0.1 --port #{remote_port} --rfc5424 --tag oxidized-phase4 -- " \
      "\"OXPHASE4 #{token} #{event} $(/usr/bin/date +%s%N)\""
  end

  def drain
    loop do
      client = @socket.accept_nonblock(exception: false)
      break if client == :wait_readable

      client.close
    end
  end

  def receive(event, timeout: 20)
    pattern = /\bOXPHASE4 #{token} #{Regexp.escape(event)} (\d{19})\s*\z/n
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    loop do
      remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      raise "No #{event} Syslog message received" if remaining <= 0 || !IO.select([@socket], nil, nil, remaining)

      message = read_message(@socket.accept)
      received = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      received_ns = Process.clock_gettime(Process::CLOCK_REALTIME, :nanosecond)
      match = pattern.match(message) if message
      return [match[1].to_i, received, received_ns] if match
    end
  end

  def close
    @socket.close
  end

  private

  def read_message(client)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
    message = +''.b
    until message.end_with?("\n") || message.bytesize >= 2048
      remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      return if remaining <= 0 || !IO.select([client], nil, nil, remaining)

      chunk = client.read_nonblock(2048 - message.bytesize, exception: false)
      break if chunk.nil?
      message << chunk unless chunk == :wait_readable
    end
    message
  ensure
    client.close
  end
end
