require 'json'
require 'net/http'
require 'open3'
require 'time'
require_relative 'lab_router'
require_relative 'receiver'

class LabBackups
  REPO = File.join(LabRouter::CONFIG_ROOT, 'configs.git')

  def initialize(node = LabRouter::NODE)
    @node = node
  end

  def snapshot
    commit = git('log', '-1', '--format=%H', 'HEAD', '--', @node).strip
    [commit, LabRouter.read_description(git('show', "#{commit}:#{@node}"))]
  end

  def latest_pull
    request(Net::HTTP::Get.new("/node/show/#{@node}.json")).fetch('last')
  end

  def queue
    request = Net::HTTP::Put.new("/node/next/#{@node}.json", 'Content-Type' => 'application/json')
    request.body = '{}'
    raise 'Oxidized did not accept the queue request' unless self.request(request) == ['ok']
  end

  private

  def request(request)
    http = Net::HTTP.new('127.0.0.1', 8888, nil)
    http.open_timeout = 2
    http.read_timeout = 2
    response = http.request(request)
    raise "Oxidized API returned HTTP #{response.code}" unless response.is_a?(Net::HTTPSuccess)

    JSON.parse(response.body)
  end

  def git(*arguments)
    output, _, status = Open3.capture3('git', "--git-dir=#{REPO}", *arguments, binmode: true)
    raise "Git #{arguments.first} failed" unless status.success?

    output
  end
end

class SyslogComparison
  WINDOW_SECONDS = 40
  SAMPLE_SECONDS = 0.3
  TEST_DESCRIPTION = 'LAB-SYSLOG-TEST'.freeze
  MODES = %i[periodic syslog].freeze
  DEFAULT_ROUNDS = 2
  ROUND_COUNTS = [DEFAULT_ROUNDS, 5].freeze

  def initialize(router, receiver, backups)
    @router = router
    @receiver = receiver
    @backups = backups
  end

  def run(rounds: DEFAULT_ROUNDS)
    raise ArgumentError, 'The comparison supports 2 or 5 rounds per mode' unless ROUND_COUNTS.include?(rounds)

    original = @router.description
    commit, backed_up = @backups.snapshot
    raise 'Wait for the current lab description to be backed up before starting' unless original == backed_up
    raise 'Choose the normal lab description before starting' if original == TEST_DESCRIPTION

    puts "Initial Git commit #{commit}."
    @router.with_forward(@receiver.port) do |remote_port|
      @router.run(@receiver.sender('PROBE', remote_port), 'Sending a loopback Syslog probe')
      @receiver.receive('PROBE')
      puts 'The VyOS Syslog probe reached the local receiver.'

      hook = "oxidized-phase4-#{@receiver.token}"
      begin
        @router.install_hook(hook, @receiver.sender('COMMIT', remote_port))
        1.upto(rounds) do |round|
          MODES.each do |mode|
            offset, uncertainty = @router.clock_offset
            previous, baseline = sync_baseline(original)
            trial(mode, round, previous, baseline, offset, uncertainty)
          end
        end
      ensure
        begin
          @router.remove_hook(hook)
        ensure
          _, restored = sync_baseline(original)
          raise 'The original description did not return' unless @router.description == original

          puts "Temporary hook removed. Original description is back in Git commit #{restored}."
        end
      end
    end
  end

  private

  def sync_baseline(description)
    @router.set_description(description) unless @router.description == description
    previous = @backups.latest_pull
    @backups.queue
    deadline = monotonic + 85
    loop do
      pull = @backups.latest_pull
      commit, saved = @backups.snapshot
      if pull && pull != previous && pull['status'] == 'success' && saved == description
        @receiver.drain
        return [pull, commit]
      end
      raise 'Oxidized did not synchronize the baseline' if monotonic >= deadline

      sleep SAMPLE_SECONDS
    end
  end

  def trial(mode, round, previous, baseline, offset, uncertainty)
    puts "Starting #{mode} round #{round}, window #{WINDOW_SECONDS} seconds."
    writer = Thread.new { @router.set_description(TEST_DESCRIPTION) }
    writer.report_on_exception = false
    stamp, received, received_ns = @receiver.receive('COMMIT', timeout: 30)
    transit = (received_ns - stamp + offset) / 1_000_000_000.0
    raise 'The router and container clocks disagree during the measurement' unless transit.abs < 2

    @backups.queue if mode == :syslog
    started = received - transit
    saved, pulls = observe_window(started, previous, baseline)
    raise 'The changed configuration was not saved in the measurement window' unless saved

    elapsed, commit = saved
    puts JSON.generate(mode: mode, round: round, window_seconds: WINDOW_SECONDS,
                       saved_seconds: elapsed.round(3), pull_count: pulls.size, pull_statuses: pulls.values,
                       git_commit: commit, syslog_transit_seconds: transit.round(3),
                       changed_at: Time.at(0, stamp - offset, :nanosecond).utc.iso8601(6),
                       syslog_received_at: Time.at(0, received_ns, :nanosecond).utc.iso8601(6),
                       clock_uncertainty_seconds: (uncertainty / 1_000_000_000.0).round(3))
  ensure
    writer&.value
  end

  def observe_window(started, previous, baseline)
    saved = nil
    pulls = {}
    deadline = started + WINDOW_SECONDS
    while monotonic < deadline
      job = @backups.latest_pull
      if job && job != previous && monotonic < deadline
        pulls[[job['start'], job['end']]] = job['status']
      end

      unless saved
        commit, description = @backups.snapshot
        observed = monotonic
        saved = [observed - started, commit] if observed < deadline && commit != baseline && description == TEST_DESCRIPTION
      end

      remaining = deadline - monotonic
      sleep [SAMPLE_SECONDS, remaining].min if remaining.positive?
    end
    [saved, pulls]
  end

  def monotonic
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end

if $PROGRAM_NAME == __FILE__
  choices = SyslogComparison::ROUND_COUNTS.map(&:to_s)
  rounds, node = ARGV
  unless ARGV.size <= 2 && (rounds.nil? || choices.include?(rounds)) &&
         (node.nil? || /\A[A-Za-z0-9_.@-]+\z/.match?(node))
    abort 'Usage: ruby compare.rb [2|5] [VyOS node name]'
  end

  STDOUT.sync = true
  rounds = rounds ? Integer(rounds, 10) : SyslogComparison::DEFAULT_ROUNDS
  node ||= LabRouter::NODE
  begin
    receiver = SyslogReceiver.new
    SyslogComparison.new(LabRouter.new(node), receiver, LabBackups.new(node)).run(rounds: rounds)
  rescue StandardError => error
    abort "Comparison failed (#{error.class}): #{error.message}"
  ensure
    receiver&.close
  end
end
