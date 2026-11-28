require 'ipaddr'
require 'json'
require 'open3'
require 'securerandom'
require 'shellwords'
require_relative 'pull_status'
require_relative 'language'
require_relative '../syslog/receiver'

class RouteDemo
  class Error < StandardError; end

  NODE = 'vyos-lab'.freeze
  MARKER = '/run/oxidized-ui-route.owner'.freeze
  PREFIX = '198.18.78.2/32'.freeze
  FALLBACK = '198.18.78.0/30'.freeze
  BLACKHOLE_TYPES = %w[blackhole 6].freeze
  FALLBACK_PROTOCOL = '99'.freeze
  FALLBACK_METRIC = 40_193
  SOURCE = '198.18.77.2'.freeze
  DESTINATION = '198.18.78.2'.freeze
  ROUTE_COMMAND = 'set protocols static route 198.18.78.2/32 next-hop 198.18.77.6'.freeze
  ROUTE_PATTERN = /\Aset protocols static route (?:'198\.18\.78\.2\/32'|198\.18\.78\.2\/32) next-hop (?:'198\.18\.77\.6'|198\.18\.77\.6)\z/
  ROUTE_DESCRIPTION = "set protocols static route #{PREFIX} description 'OXIDIZED-COMMIT-CONFIRM'".freeze
  PROTECTED_DESCRIPTION = /\Aset protocols static route (?:'198\.18\.78\.2\/32'|198\.18\.78\.2\/32) description (?:'OXIDIZED-COMMIT-CONFIRM'|OXIDIZED-COMMIT-CONFIRM)\z/
  CONFIRM_SETTINGS = 'system config-management commit-confirm'.freeze
  RELOAD_SETTING = "#{CONFIRM_SETTINGS} action".freeze
  RELOAD_PATTERN = /\Aset system config-management commit-confirm action '?reload'?\z/
  COMMIT = /\A[0-9a-f]{40}\z/
  TOKEN = /\A[0-9a-f]{32}\z/
  STATES = %w[idle healthy faulted restored recovery_required].freeze
  ACTIONS = { 'lab_setup' => :setup, 'lab_ping' => :check_ping, 'lab_fault' => :fault,
              'lab_restore' => :restore, 'lab_cleanup' => :cleanup,
              'lab_guarded_confirm' => :guarded_confirm, 'lab_guarded_rollback' => :guarded_rollback }.freeze
  NETWORKS = [IPAddr.new('198.18.77.0/29'), IPAddr.new(FALLBACK)].freeze

  def initialize(router, backups, state_path:, node: NODE, repo: File.join(PullStatus::ROOT, 'configs.git'), signer: nil)
    @router = router
    @backups = backups
    @node = node
    @state_path = state_path
    @repo = repo
    @signer = signer
  end

  def status
    state = read_state
    saved = fault_backup_commit(state) if state[:state] == 'faulted'
    annotate_fault(state, saved)
    { state: state.fetch(:state), baseline: state[:baseline], restore_command: state[:restore_command],
      checks: state.fetch(:checks), can_cleanup: state[:state] != 'idle' && TOKEN.match?(state[:token]),
      restore_ready: !saved.nil?, fault_commit: latest_fault_check(state)&.dig(:commit),
      fault_backups: known_faults(state), runs: known_runs(state),
      guarded_runs: state.fetch(:guarded_runs, []),
      baseline_signed: !!(state[:baseline_signature] && @signer&.valid?(signature_record(state), @node, state[:baseline])) }
  end

  def record_fault_backup(commit)
    state = read_state
    return unless state[:state] == 'faulted' && commit

    persist(state) if annotate_fault(state, fault_backup_commit(state, commit))
  end

  def perform(action, log:)
    method = ACTIONS.fetch(action) { raise Error, 'Unknown demo action.' }
    send(method, read_state, log)
    status
  rescue Error
    raise
  rescue StandardError => error
    warn "Route demo #{action} failed (#{error.class})"
    raise Error, 'The demo step failed. Check the lab before continuing.'
  end

  private

  def setup(state, log)
    require_state!(state, 'idle')
    active = active_commands
    raise Error, 'The routing configuration is in use. The demo requires an unused branch.' unless protocols(active).empty?

    log.call('Waiting for the current router configuration to be saved in Git before setup.')
    original = wait_for_backup do |lines|
      protocols(lines).empty? && confirm_settings(lines) == confirm_settings(active)
    end
    raise Error, 'The demo addresses overlap an existing route.' if routes.any? { |route| test_network?(route['dst']) }

    state = { state: 'recovery_required', token: SecureRandom.hex(16), original: original,
              checks: [], fault_backups: known_faults(state), runs: known_runs(state),
              guarded_runs: state.fetch(:guarded_runs, []) }
    names = resource_names(state)
    require_empty_resources!(names)
    raise Error, 'Another demo session owns this router.' unless owner_status(state) == 'missing'

    persist(state)
    log.call('Preparing isolated endpoints and adding the static lab route.')
    reserve_and_setup(state, names)
    apply_configuration(ROUTE_COMMAND)
    deadline = monotonic + 16
    check = loop do
      probe = ping(state, 'Before outage')
      break probe if probe[:received] == 2

      require_replies!(probe, 2) if monotonic >= deadline
      sleep 0.5
    end

    log.call('Ping succeeded. Waiting for the healthy route to be saved in Git.')
    baseline = wait_for_backup(configuration(original) + [ROUTE_COMMAND])
    state[:baseline] = baseline
    state[:baseline_signature] = @signer.sign(@node, baseline) if @signer
    state[:restore_command] = restore_command(baseline)
    check[:commit] = baseline
    add_check(state, check)
    state[:state] = 'healthy'
    persist(state)
  end

  def check_ping(state, log)
    require_state!(state, 'healthy', 'faulted', 'restored')
    check = ping(state, 'Connectivity check')
    annotate_fault(state, fault_backup_commit(state)) if state[:state] == 'faulted'
    add_check(state, check)
    persist(state)
    log.call("The endpoint received #{check[:received]} of #{check[:sent]} packets.")
  end

  def fault(state, log)
    require_state!(state, 'healthy', 'restored')
    require_owner!(state)
    restore_command(state.fetch(:baseline))
    raise Error, 'The routing configuration differs from the demo route.' unless only_test_route?(protocols(active_commands))

    mark_pending(state)
    log.call('Removing the test route and checking connectivity between the endpoints.')
    apply_configuration('delete protocols')
    check = ping(state, 'During outage')
    require_replies!(check, 0)

    log.call('Ping stopped. Save the outage revision to record the removed route in Git.')
    add_check(state, check)
    state[:state] = 'faulted'
    annotate_fault(state, fault_backup_commit(state))
    persist(state)
  end

  def restore(state, log)
    require_state!(state, 'faulted')
    require_owner!(state)
    raise Error, 'The routing configuration changed during the outage. Check the router before restoring.' unless protocols(active_commands).empty?

    fault_commit = fault_backup_commit(state)
    unless fault_commit
      raise Error, 'Save the outage revision in Git before restoring.'
    end

    command = verified_restore_command(state)
    annotate_fault(state, fault_commit)
    mark_pending(state)
    log.call('Reading the route from the healthy Git revision and applying it to VyOS.')
    started = monotonic
    apply_configuration(command)
    deadline = monotonic + 15
    until ping(state, 'First reply after recovery', count: 1)[:received] == 1
      raise Error, 'Connectivity did not return after applying the command.' if monotonic >= deadline

      sleep 0.3
    end
    elapsed = (monotonic - started).round(3)
    check = ping(state, 'After recovery', count: 3)
    require_replies!(check, 3)
    check[:seconds] = elapsed
    log.call("The first reply returned after #{elapsed} s. Waiting to save the restored revision in Git.")

    check[:commit] = wait_for_backup(configuration(state.fetch(:baseline)))
    add_check(state, check)
    state[:state] = 'restored'
    persist(state)
  end

  def cleanup(state, log)
    require_state!(state, 'healthy', 'faulted', 'restored', 'recovery_required')
    annotate_fault(state, fault_backup_commit(state)) if state[:state] == 'faulted'
    names = resource_names(state)
    owner = owner_status(state)
    case owner
    when 'owned'
      mark_pending(state)
      log.call('Cleaning up the test route and isolated endpoints.')
      settle_guarded_configuration(state) if state[:guarded_temporary]
      cleanup_route
      remove_resources(state, names)
      require_empty_resources!(names)
      raise Error, 'The demo isolation route is still present.' if owned_fallback?

      run_root("#{assert_owner(state)}\nrm -- #{MARKER}", 'Removing lab ownership marker')
    when 'missing'
      require_empty_resources!(names)
      if owned_fallback? || protocols(active_commands).any? { |line| ROUTE_PATTERN.match?(line) }
        raise Error, 'Ownership of the remaining demo resources could not be verified.'
      end
    else
      raise Error, 'The router’s demo marker belongs to another session.'
    end

    commit = wait_for_backup { |lines| lines.none? { |line| ROUTE_PATTERN.match?(line) } }
    log.call("Demo cleanup was verified in Git revision #{commit[0, 7]}.")
    state[:state] = 'idle'
    state[:restore_command] = nil
    state.delete(:token)
    persist(state)
  end

  def guarded_confirm(state, log)
    guarded_change(state, log, keep: true)
  end

  def guarded_rollback(state, log)
    guarded_change(state, log, keep: false)
  end

  def guarded_change(state, log, keep:)
    require_state!(state, 'healthy', 'restored')
    require_owner!(state)
    verified_restore_command(state)
    commands = active_commands
    raise Error, 'The routing configuration differs from the demo route.' unless only_test_route?(protocols(commands))
    raise Error, 'Another change is pending confirmation on this router.' if confirmation_pending?

    settings = confirm_settings(commands)
    previous_empty_branch = settings == ["set #{CONFIRM_SETTINGS}"]
    unless settings.empty? || previous_empty_branch || (settings.one? && RELOAD_PATTERN.match?(settings.first))
      raise Error, 'The rollback test requires VyOS reload mode.'
    end

    original_state = state[:state]
    expected = configuration(state.fetch(:baseline))
    receiver = SyslogReceiver.new
    run = { scenario: keep ? 'confirm' : 'rollback', events: [], state: 'running' }
    state[:guarded_runs] = (state.fetch(:guarded_runs, []) + [run]).last(16)
    state[:guarded_temporary] = true
    state[:guarded_reload_added] = if settings.empty?
                                      'branch'
                                    elsif previous_empty_branch
                                      'action'
                                    end
    mark_pending(state)

    completed = false
    begin
      apply_configuration("set #{RELOAD_SETTING} reload") if state[:guarded_reload_added]
      receiver_event(state, run, 'guarded_started')
      @router.with_forward(receiver.port) do |remote_port|
        hook = "oxidized-phase4-#{receiver.token}"
        begin
          @router.install_hook(hook, receiver.sender('COMMIT', remote_port))
          change = keep ? ROUTE_DESCRIPTION : 'delete protocols'
          offset, = @router.clock_offset
          log.call('Applying a temporary change and checking the test client’s connectivity.')
          started = monotonic
          vyos("configure && #{change} && printf 'y\\n' | commit-confirm 1 && exit", 'Applying one-minute commit-confirm')
          stamp, _, received_ns = receiver.receive('COMMIT', timeout: 10)
          receiver_event(state, run, 'config_changed', time: Time.at(0, stamp - offset, :nanosecond).utc.iso8601(6))
          receiver_event(state, run, 'syslog_received', time: Time.at(0, received_ns, :nanosecond).utc.iso8601(6))
          probe = ping(state, 'Connectivity check')
          receiver_event(state, run, 'client_check', check: probe)
          @backups.queue

          if keep
            require_replies!(probe, 2)
            temporary = wait_for_backup { |lines| protocols(lines).any? { |line| PROTECTED_DESCRIPTION.match?(line) } }
            receiver_event(state, run, 'protected_git', commit: temporary)
            raise Error, 'The confirmation window expired before the healthy change could be confirmed.' unless confirmation_pending?

            vyos('configure && confirm && exit', 'Confirming the verified lab change')
            receiver_event(state, run, 'protected_confirmed')
            log.call('Ping succeeded and VyOS confirmed the temporary change.')
          else
            require_replies!(probe, 0)
            log.call('Ping failed. VyOS will roll back the change when the one-minute window ends.')
            temporary = wait_for_backup { |lines| protocols(lines).empty? }
            receiver_event(state, run, 'protected_git', commit: temporary)
            receiver_event(state, run, 'policy_failed', commit: temporary)
            deadline = started + 105
            loop do
              raise Error, 'Test connectivity did not return within the rollback window.' if monotonic >= deadline

              if !confirmation_pending? && only_test_route?(protocols(active_commands))
                returned = ping(state, 'First reply after recovery', count: 1)
                if returned[:received] == 1
                  run[:seconds] = (monotonic - started).round(3)
                  receiver_event(state, run, 'protected_recovered', check: returned)
                  break
                end
              end
              sleep 1
            end
          end
        ensure
          @router.remove_hook(hook)
        end
      end
      completed = true
    ensure
      receiver.close
      begin
        settle_guarded_configuration(state)
        check = ping(state, 'Connectivity check', count: 3)
        require_replies!(check, 3)
        restored = wait_for_backup(expected)
        receiver_event(state, run, 'protected_complete', check: check, commit: restored)
        state[:state] = original_state
        run[:state] = completed ? 'success' : 'failed'
      rescue StandardError
        run[:state] = 'failed'
        raise
      ensure
        persist(state)
      end
    end
  end

  def receiver_event(state, run, kind, time: Time.now.utc.iso8601(6), **details)
    run.fetch(:events) << { kind: kind, time: time }.merge(details)
    persist(state)
  end

  def confirmation_pending?
    @router.run('if systemctl is-active --quiet commit-confirm.timer || systemctl is-active --quiet commit-confirm.service; then echo pending; fi',
                'Checking the VyOS confirmation timer').strip == 'pending'
  end

  def confirm_settings(commands)
    commands.grep(/\Aset #{CONFIRM_SETTINGS}(?: |\z)/)
  end

  def settle_guarded_configuration(state)
    deadline = monotonic + 100
    while confirmation_pending?
      raise Error, 'The rollback timer is still active. Retry once it expires.' if monotonic >= deadline

      sleep 2
    end
    commands = active_commands
    route = protocols(commands)
    description = route.find { |line| PROTECTED_DESCRIPTION.match?(line) }
    if description
      raise Error, 'The test route changed while waiting for rollback.' unless only_test_route?(route - [description])

      apply_configuration("delete protocols static route #{PREFIX} description")
    end
    if (added = state[:guarded_reload_added])
      settings = confirm_settings(commands)
      if settings.any? { |line| line != "set #{CONFIRM_SETTINGS}" && !RELOAD_PATTERN.match?(line) }
        raise Error, 'The commit-confirm settings changed during the demo.'
      end
      if added == 'branch' && !settings.empty?
        apply_configuration("delete #{CONFIRM_SETTINGS}")
      elsif settings.any? { |line| RELOAD_PATTERN.match?(line) }
        apply_configuration("delete #{RELOAD_SETTING}")
      end
    end
    state.delete(:guarded_reload_added)
    state.delete(:guarded_temporary)
    persist(state)
  end

  def cleanup_route
    commands = protocols(active_commands)
    return if commands.empty?

    empty_branch = commands.one? && [%w[set protocols], %w[set protocols static]].include?(commands.first.split)
    unless only_test_route?(commands) || empty_branch
      raise Error, 'The routing branch contains settings outside the demo. Review it before retrying.'
    end

    apply_configuration('delete protocols')
  end

  def reserve_and_setup(state, names)
    run_root(<<~BASH, 'Creating the isolated lab topology')
      test "$(sysctl -n net.ipv4.ip_forward)" = 1
      ln -sT -- #{state.fetch(:token)} #{MARKER}
      ip netns add #{names[:a]}
      ip netns add #{names[:b]}
      ip link add #{names[:ra]} type veth peer name #{names[:ea]}
      ip link add #{names[:rb]} type veth peer name #{names[:eb]}
      ip link set #{names[:ea]} netns #{names[:a]}
      ip link set #{names[:eb]} netns #{names[:b]}
      ip addr add 198.18.77.1/30 dev #{names[:ra]}
      ip addr add 198.18.77.5/30 dev #{names[:rb]}
      ip link set #{names[:ra]} up
      ip link set #{names[:rb]} up
      ip -n #{names[:a]} link set lo up
      ip -n #{names[:b]} link set lo up
      ip -n #{names[:a]} addr add 198.18.77.2/30 dev #{names[:ea]}
      ip -n #{names[:b]} addr add 198.18.77.6/30 dev #{names[:eb]}
      ip -n #{names[:a]} link set #{names[:ea]} up
      ip -n #{names[:b]} link set #{names[:eb]} up
      ip -n #{names[:b]} addr add 198.18.78.2/32 dev lo
      ip -n #{names[:a]} route add default via 198.18.77.1
      ip -n #{names[:b]} route add default via 198.18.77.5
      ip -4 route add blackhole #{FALLBACK} proto #{FALLBACK_PROTOCOL} metric #{FALLBACK_METRIC}
    BASH
  end

  def remove_resources(state, names)
    remove_fallback = "ip -4 route del blackhole #{FALLBACK} proto #{FALLBACK_PROTOCOL} metric #{FALLBACK_METRIC}" if owned_fallback?
    run_root(<<~BASH, 'Removing isolated lab resources')
      #{assert_owner(state)}
      #{remove_fallback}
      for ns in #{names[:a]} #{names[:b]}; do
        if ip netns list | grep -Eq "^$ns( |$)"; then
          ip netns del "$ns"
        fi
      done
      for link in #{names.values_at(:ra, :rb, :ea, :eb).join(' ')}; do
        if ip link show dev "$link" >/dev/null 2>&1; then
          ip link del dev "$link"
        fi
      done
    BASH
  end

  def require_empty_resources!(names)
    output = run_root(<<~BASH, 'Checking available lab resource names')
      for ns in #{names[:a]} #{names[:b]}; do
        if ip netns list | grep -Eq "^$ns( |$)"; then
          printf 'busy'; exit 0
        fi
      done
      for link in #{names.values_at(:ra, :rb, :ea, :eb).join(' ')}; do
        if ip link show dev "$link" >/dev/null 2>&1; then
          printf 'busy'; exit 0
        fi
      done
      printf 'empty'
    BASH
    raise Error, 'The demo resource names are already in use on this router.' unless output.strip == 'empty'
  end

  def owner_status(state)
    run_root(<<~BASH, 'Reading lab ownership marker').strip
      if #{assert_owner(state)}; then
        printf 'owned'
      elif test -L #{MARKER} || test -e #{MARKER}; then
        printf 'other'
      else
        printf 'missing'
      fi
    BASH
  end

  def assert_owner(state)
    token = state[:token]
    raise Error, 'The demo session state requires review.' unless TOKEN.match?(token)

    "test -L #{MARKER} && test \"$(readlink -- #{MARKER})\" = #{token}"
  end

  def require_owner!(state)
    raise Error, 'Current session resources could not be verified. Use demo cleanup.' unless owner_status(state) == 'owned'
  end

  def resource_names(state)
    raise Error, 'Invalid demo session ID.' unless TOKEN.match?(state[:token])

    prefix = "oxui#{state.fetch(:token)[0, 8]}"
    %i[a b ra rb ea eb].to_h { |key| [key, "#{prefix}#{key}"] }
  end

  def ping(state, label, count: 2)
    name = resource_names(state).fetch(:a)
    output = run_root(<<~BASH, 'Testing end-to-end ICMP in the lab')
      #{assert_owner(state)}
      if ip netns exec #{name} ping -q -n -I #{SOURCE} -c #{count} -W 1 #{DESTINATION}; then
        exit 0
      else
        test "$?" -eq 1
      fi
    BASH
    match = output.match(/(\d+) packets transmitted,\s+(\d+) received/)
    raise Error, 'Could not read the test client’s ping result.' unless match

    { label: label, sent: Integer(match[1]), received: Integer(match[2]), observed_at: Time.now.utc.iso8601(6) }
  end

  def require_replies!(check, replies)
    raise Error, 'The observed ping result differs from the expected demo state.' unless check[:received] == replies
  end

  def routes
    JSON.parse(@router.run('ip -4 -j -N route show table all', 'Reading IPv4 routes'))
  end

  def owned_fallback?
    routes.any? do |route|
      route['dst'] == FALLBACK && BLACKHOLE_TYPES.include?(route['type'].to_s) && route['protocol'].to_s == FALLBACK_PROTOCOL &&
        route['metric'].to_s == FALLBACK_METRIC.to_s
    end
  end

  def test_network?(destination)
    return false if destination.nil? || destination == 'default' || destination == '0.0.0.0/0'

    route = IPAddr.new(destination)
    NETWORKS.any? { |network| network.include?(route) || route.include?(network) }
  end

  def only_test_route?(commands)
    commands.one? && ROUTE_PATTERN.match?(commands.first)
  end

  def restore_command(commit)
    lines = protocols(configuration(commit))
    raise Error, 'The selected Git revision does not contain the expected demo route.' unless only_test_route?(lines)

    lines.first
  end

  def verified_restore_command(state)
    commit = state.fetch(:baseline)
    if state[:baseline_signature] && !@signer&.valid?(signature_record(state), @node, commit)
      raise Error, 'The recovery revision signature could not be verified.'
    end

    restore_command(commit)
  end

  def signature_record(state)
    record = state.fetch(:baseline_signature)
    record.transform_keys(&:to_s) if record.is_a?(Hash)
  end

  def protocols(commands)
    commands.grep(/\Aset protocols(?:\s|\z)/)
  end

  def configuration(commit)
    raise Error, 'Invalid Git revision ID.' unless COMMIT.match?(commit)

    git('cat-file', 'blob', "#{commit}:#{@node}").lines(chomp: true).grep(/\Aset /)
  end

  def head
    git('log', '-1', '--format=%H', 'HEAD', '--', @node).strip
  end

  def git(*arguments)
    output, _, result = Open3.capture3('git', "--git-dir=#{@repo}", *arguments, binmode: true)
    raise Error, 'Could not read the revision from Git.' unless result.success?

    output
  end

  def wait_for_backup(expected = nil)
    previous = @backups.latest_pull
    @backups.queue
    deadline = monotonic + 70
    loop do
      pull = @backups.latest_pull
      if pull && pull != previous && pull['status'] == 'success'
        commit = head
        commands = configuration(commit)
        matching = expected ? equivalent_configuration?(commands, expected) : yield(commands)
        return commit if matching
      end
      raise Error, 'The expected Git revision was not saved within the fetch window.' if monotonic >= deadline

      sleep 0.4
    end
  end

  def equivalent_configuration?(actual, expected)
    normalize = ->(commands) { commands.map { |line| ROUTE_PATTERN.match?(line) ? ROUTE_COMMAND : line }.sort }
    normalize.call(actual) == normalize.call(expected)
  end

  def fault_backup_commit(state, commit = nil)
    commit ||= head
    commit if equivalent_configuration?(configuration(commit), configuration(state.fetch(:original)))
  rescue Error, KeyError
    nil
  end

  def latest_fault_check(state)
    state.fetch(:checks).reverse.find { |check| check[:label] == 'During outage' }
  end

  def annotate_fault(state, commit)
    check = latest_fault_check(state)
    return unless commit && check && !check[:commit]

    check[:commit] = commit
  end

  def known_faults(state)
    saved = state.fetch(:fault_backups, [])
    baseline = state[:baseline]
    return saved unless baseline

    recent = state.fetch(:checks).filter_map do |check|
      { baseline: baseline, commit: check[:commit] } if check[:label] == 'During outage' && check[:commit]
    end
    (saved + recent).uniq { |item| item[:commit] }.last(20)
  end

  def known_runs(state)
    saved = state.fetch(:runs, [])
    before = fault = nil
    recent = state.fetch(:checks).filter_map do |check|
      next unless COMMIT.match?(check[:commit])

      case check[:label]
      when 'Before outage'
        before = check
        nil
      when 'During outage'
        fault = check
        nil
      when 'After recovery'
        if before && fault
          run = { id: check[:commit], before: before, fault: fault, restored: check }
          before = check
          fault = nil
          run
        end
      end
    end
    (saved + recent).uniq { |run| run.fetch(:id) }.last(20)
  end

  def active_commands
    vyos('run show configuration commands', 'Reading active VyOS configuration').lines(chomp: true).grep(/\Aset /)
  end

  def apply_configuration(command)
    vyos("configure && #{command} && commit && exit", 'Applying the scoped VyOS route configuration')
  end

  def vyos(command, label)
    script = "source /opt/vyatta/etc/functions/script-template || exit 1\n#{command}"
    @router.run("vbash -c #{Shellwords.escape(script)}", label)
  end

  def run_root(script, label)
    @router.run("sudo -n /bin/bash -c #{Shellwords.escape("set -eu\n#{script}")}", label)
  end

  def require_state!(state, *allowed)
    raise Error, 'Complete the current demo step before running this action.' unless allowed.include?(state[:state])
  end

  def add_check(state, check)
    state[:checks] = (state.fetch(:checks) + [check]).last(20)
  end

  def mark_pending(state)
    state[:state] = 'recovery_required'
    persist(state)
  end

  def read_state
    data = JSON.parse(File.read(@state_path), symbolize_names: true)
    unless data.is_a?(Hash) && STATES.include?(data[:state]) && data[:checks].is_a?(Array)
      raise Error, 'The demo state file requires review.'
    end

    data[:checks].each { |check| check[:label] = DashboardLanguage.english_label(check[:label]) }

    data
  rescue Errno::ENOENT
    { state: 'idle', checks: [] }
  rescue JSON::ParserError
    raise Error, 'Could not read the demo state file.'
  end

  def persist(state)
    state[:fault_backups] = known_faults(state)
    state[:runs] = known_runs(state)
    PullStatus.write_atomically(@state_path, JSON.generate(state))
  end

  def monotonic
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
