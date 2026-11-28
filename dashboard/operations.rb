require 'json'
require 'open3'
require 'rbconfig'
require 'securerandom'
require 'time'
require_relative 'pull_status'

class DashboardOperationError < StandardError; end

class DashboardOperations
  class Busy < StandardError; end

  def initialize
    @lock = Mutex.new
    @jobs = []
  end

  def jobs
    @lock.synchronize { @jobs.map { |job| job.merge(logs: job[:logs].dup) } }
  end

  def when_idle
    @lock.synchronize do
      raise Busy if @jobs.first && %w[queued running].include?(@jobs.first[:state])

      yield
    end
  end

  def enqueue(action, node: nil, &operation)
    when_idle do
      job = { id: SecureRandom.hex(10), action: action, node: node, state: 'queued', queued_at: Time.now.utc.iso8601,
              started_at: nil, completed_at: nil, logs: [], result: nil }
      append(job, 'Request queued.')
      @jobs.unshift(job)
      @jobs.pop if @jobs.size > 8
      Thread.new { run(job, operation) }
      job[:id]
    end
  end

  private

  def run(job, operation)
    @lock.synchronize { job.merge!(state: 'running', started_at: Time.now.utc.iso8601) }
    result = operation.call(->(message) { @lock.synchronize { append(job, message) } })
    finish(job, 'success', 'Operation completed.', result)
  rescue DashboardOperationError => error
    finish(job, 'failed', error.message, nil)
  rescue StandardError => error
    warn "Dashboard action #{job[:action]} failed (#{error.class})"
    finish(job, 'failed', 'The operation failed. Check the router or container logs.', nil)
  end

  def finish(job, state, message, result)
    @lock.synchronize do
      append(job, message)
      job.merge!(state: state, completed_at: Time.now.utc.iso8601, result: result)
    end
  end

  def append(job, message)
    job[:logs] << { time: Time.now.utc.iso8601, message: message }
    job[:logs].shift if job[:logs].size > 60
  end
end

class DashboardBenchmark
  def initialize(result_path, evidence_path, script_path, node:)
    @result_path = result_path
    @evidence_path = evidence_path
    @script_path = script_path
    @node = node
    @lock = Mutex.new
  end

  def status
    current = @lock.synchronize { @live&.merge(rows: @live[:rows].dup) }
    current || read_result(@result_path) || reference
  end

  def reference
    read_result(@evidence_path) if @evidence_path
  end

  def run(rounds, log)
    @lock.synchronize { @live = { kind: 'running', window_seconds: 40, rounds: rounds, rows: [] } }
    log.call('Benchmark started. The original interface description is restored after the last round.')

    Open3.popen2e(RbConfig.ruby, @script_path, rounds.to_s, @node) do |input, output, child|
      input.close
      output.each_line { |line| record_line(line, log) }
      unless child.value.success?
        raise DashboardOperationError, 'Syslog benchmark did not finish. Check router connectivity before retrying.'
      end
    end

    result = @lock.synchronize do
      @live.merge(kind: 'live', node: @node, captured_at: Time.now.utc.iso8601, rows: @live[:rows].dup)
    end
    expected = %w[periodic syslog].product((1..rounds).to_a).sort
    received = result[:rows].map { |row| [row.fetch('mode'), row.fetch('round')] }.sort
    raise DashboardOperationError, 'The Syslog benchmark returned incomplete results.' unless received == expected

    PullStatus.write_atomically(@result_path, JSON.pretty_generate(result) + "\n")
    log.call('All benchmark results were saved.')
    { rounds: rounds, measurements: result[:rows].size }
  ensure
    @lock.synchronize { @live = nil }
  end

  private

  def read_result(path)
    JSON.parse(File.read(path, encoding: 'bom|utf-8'))
  rescue Errno::ENOENT, JSON::ParserError
    nil
  end

  def record_line(line, log)
    if (match = /\AStarting (periodic|syslog) round (\d+), window \d+ seconds\./.match(line))
      mode = match[1] == 'syslog' ? 'Syslog' : 'periodic'
      log.call("Started #{mode} fetch round #{match[2]}.")
      return
    end
    return unless line.start_with?('{"mode":')

    row = JSON.parse(line)
    @lock.synchronize { @live[:rows] << row }
    log.call("Round #{row.fetch('round')} · #{row.fetch('saved_seconds')} s · #{row.fetch('pull_count')} fetches")
  end
end
