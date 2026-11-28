require 'ipaddr'
require 'net/http'
require 'shellwords'
require 'securerandom'
require_relative 'git_backups'
require_relative 'pull_status'

class FailoverDemo
  class Error < StandardError; end

  PRIMARY = 'vyos-lab'.freeze
  BACKUP = 'vyos-lab-2'.freeze
  NODES = [PRIMARY, BACKUP].freeze
  MODES = %w[git vrrp].freeze
  VIP = '192.168.153.20'.freeze
  PORT = 18_087
  BACKEND = '198.18.81.2'.freeze
  GATEWAY = '198.18.81.1'.freeze
  NETWORK = IPAddr.new('198.18.81.0/30').freeze
  DUMMY = 'interfaces dummy dum81'.freeze
  NAT = 'nat destination rule 4981'.freeze
  VRRP = 'high-availability vrrp group OXIDIZED-PAIR'.freeze
  MARKER = '/run/oxidized-failover.owner'.freeze
  PREFIXES = { 'nat' => ['nat', 'nat destination', NAT],
               'dummy' => ['interfaces dummy', DUMMY],
               'vrrp' => ['high-availability', 'high-availability vrrp', VRRP] }.freeze

  def initialize(root:, state_path:, signer:)
    @root = root
    @path = state_path
    @signer = signer
  end

  def status
    state = read_state
    state.reject { |key, _| key == 'resources' }.merge('primary' => PRIMARY, 'backup' => BACKUP,
                                                      'cleanup_available' => state.key?('resources'),
                                                      'endpoint' => "http://#{VIP}:#{PORT}/")
  end

  def run(mode, log:)
    raise Error, 'Unknown standby test.' unless MODES.include?(mode)

    state = read_state
    raise Error, 'Clean up the previous standby lab first.' if state['resources']

    state['mode'] = mode
    state['events'] = []
    state['state'] = 'checking'
    persist(state)
    log.call('Checking the service address and saving the starting state of both routers.')
    resources = preflight
    resources['token'] = SecureRandom.hex(8)
    state['resources'] = resources
    persist(state)
    run = { 'mode' => mode, 'started_at' => now, 'before' => resources.fetch('original') }
    begin
      NODES.each { |node| setup_backend(resources, node) }
      if mode == 'git'
        test_git(state, run, log)
      else
        test_vrrp(state, run, log)
      end
      run['outcome'] = 'success'
    rescue StandardError
      run['outcome'] = 'failed'
      raise
    ensure
      begin
        cleanup_resources(state, log)
      rescue StandardError
        run['outcome'] = 'failed'
        state['state'] = 'cleanup_required'
        raise
      ensure
        run['completed_at'] = now
        run['events'] = state.fetch('events').sort_by { |entry| entry.fetch('time') }
        state['results'][mode] = run if run['outcome'] == 'success'
        state['state'] = run['outcome'] unless state['resources']
        persist(state)
      end
    end
    run
  rescue Error
    raise
  rescue StandardError => error
    warn "Router failover lab failed (#{error.class}): #{error.message}"
    raise Error, 'The standby test failed. Check Activity.'
  ensure
    if state && state['state'] == 'checking'
      state['state'] = 'failed'
      persist(state)
    end
  end

  def cleanup(log:)
    state = read_state
    return status unless state['resources']

    cleanup_resources(state, log)
    state['state'] = 'idle'
    persist(state)
    status
  rescue Error
    raise
  rescue StandardError => error
    warn "Router failover cleanup failed (#{error.class}): #{error.message}"
    raise Error, 'Standby test resources remain. Retry cleanup.'
  end

  private

  def preflight
    peers = {}
    original = {}
    prefixes = {}
    NODES.each do |node|
      peer = JSON.parse(router(node).run('ip -4 -j address show dev eth0', 'Reading the management subnet'))
                 .fetch(0).fetch('addr_info').find { |entry| entry['scope'] == 'global' }
      unless peer && peer.fetch('local') != VIP && IPAddr.new("#{peer.fetch('local')}/#{peer.fetch('prefixlen')}").include?(VIP)
        raise Error, 'The service address must be on both routers’ management subnet.'
      end
      peers[node] = peer.fetch('local')
      commands = running_commands(node)
      if [NAT, DUMMY, VRRP].any? { |prefix| scoped(commands, prefix).any? } ||
         commands.any? { |line| /\Aset high-availability vrrp group \S+ vrid '?81'?\z/.match?(line) }
        raise Error, 'A required standby lab resource is already in use.'
      end
      root_run(node, "test \"$(cat /proc/sys/net/ipv4/ip_forward)\" = 1; test ! -e #{MARKER}; test ! -L #{MARKER}; ! ip link show dev dum81 >/dev/null 2>&1",
               'Checking available failover resources')
      routes = JSON.parse(router(node).run('ip -4 -j route show table all', 'Checking lab network isolation'))
      if routes.any? { |row| route_overlaps?(row['dst']) }
        raise Error, 'The test service subnet conflicts with an existing route.'
      end
      begin
        root_run(node, "arping -D -q -I eth0 -c 2 -w 2 #{VIP}", 'Checking the unused service IP')
      rescue RuntimeError
        raise Error, 'Could not reserve the service address. Check that it is unused.'
      end
      original[node] = wait_for_backup(node) { |lines| [NAT, DUMMY, VRRP].none? { |p| scoped(lines, p).any? } }
      prefixes[node] = PREFIXES.transform_values do |choices|
        choices.find { |choice| scoped(commands, choice).empty? } || choices.last
      end
    end
    raise Error, 'The two routers need different management addresses.' if peers.values.uniq.size != NODES.size

    { 'peers' => peers, 'original' => original, 'prefixes' => prefixes }
  end

  def test_git(state, run, log)
    resources = state.fetch('resources')
    change_stage(state, 'preparing')
    configure(PRIMARY, service_commands, 'Activating the primary test service')
    announce(PRIMARY)
    wait_owner(PRIMARY)
    run['baseline'] = wait_for_backup(PRIMARY) { |lines| service_snapshot?(lines) }
    proof = @signer.sign(PRIMARY, run.fetch('baseline'))
    run['source_signature'] = proof.fetch('fingerprint')
    event(state, 'primary_ready', 'node' => PRIMARY, 'commit' => run['baseline'])
    log.call('The service configuration was saved in Git. Stopping the primary test service.')
    measure(state, run) do |samples|
      remove_config(resources, PRIMARY, 'git')
      wait_sample(samples, nil)
      unless @signer.valid?(proof, PRIMARY, run['baseline'])
        raise Error, 'The saved service revision signature could not be verified.'
      end

      archived = read_commit(PRIMARY, run.fetch('baseline'))
      raise Error, 'The Git revision does not contain the expected test service configuration.' unless service_snapshot?(archived)

      event(state, 'applying_git', 'node' => BACKUP, 'commit' => run['baseline'])
      configure(BACKUP, scoped(archived, DUMMY) + scoped(archived, NAT), 'Restoring the validated Git configuration on standby')
      announce(BACKUP)
    end
    run['recovered_commit'] = wait_for_backup(BACKUP) { |lines| service_snapshot?(lines) }
  end

  def test_vrrp(state, run, log)
    resources = state.fetch('resources')
    change_stage(state, 'preparing')
    configure(PRIMARY, nat_commands + vrrp_commands(resources, PRIMARY), 'Configuring the primary VRRP member')
    wait_owner(PRIMARY)
    configure(BACKUP, nat_commands + vrrp_commands(resources, BACKUP), 'Configuring the standby VRRP member')
    wait_role(BACKUP, 'BACKUP')
    wait_role(PRIMARY, 'MASTER')
    wait_owner(PRIMARY)
    run['baseline'] = wait_for_backup(PRIMARY) { |lines| role_snapshot?(lines) }
    run['standby_commit'] = wait_for_backup(BACKUP) { |lines| role_snapshot?(lines) }
    event(state, 'primary_ready', 'node' => PRIMARY, 'commit' => run['baseline'])
    event(state, 'standby_ready', 'node' => BACKUP, 'commit' => run['standby_commit'])
    log.call('VRRP is ready. Disabling the primary test group and observing automatic takeover.')
    measure(state, run) do
      configure(PRIMARY, ["set #{VRRP} disable"], 'Disabling only the test VRRP group on the primary')
    end
    wait_role(BACKUP, 'MASTER')
    run['recovered_commit'] = run['standby_commit']
  end

  def measure(state, run)
    stop = false
    queue = Queue.new
    previous = PRIMARY
    probe = Thread.new do
      until stop
        owner = http_owner
        if owner != previous
          queue << { owner: owner, tick: monotonic, time: now }
          previous = owner
        end
        sleep 0.2
      end
    end
    samples = []
    drain = -> do
      loop { samples << queue.pop(true) }
    rescue ThreadError
      samples
    end
    change_stage(state, 'switching')
    started = monotonic
    event(state, 'fault_started', 'node' => PRIMARY)
    yield drain
    restored = wait_sample(drain, BACKUP)
    outage = samples.find { |row| row[:owner].nil? && row[:tick] >= started && row[:tick] < restored[:tick] }
    run['handover_seconds'] = (restored[:tick] - started).round(3)
    run['outage_seconds'] = (restored[:tick] - outage[:tick]).round(3) if outage
    run['observed_outage'] = !outage.nil?
    event(state, 'http_unavailable', 'time' => outage[:time]) if outage
    event(state, 'backup_serving', 'node' => BACKUP, 'time' => restored[:time])
    3.times do
      raise Error, 'HTTP stopped responding again after the service recovered.' unless http_owner == BACKUP

      sleep 0.2
    end
  ensure
    stop = true
    probe&.join
  end

  def setup_backend(resources, node)
    ns, edge, peer, unit, dir = names(resources)
    token = resources.fetch('token')
    root_run(node, <<~BASH, 'Starting the isolated HTTP endpoint')
      ln -sT -- #{token} #{MARKER}
      ip netns add #{ns}
      ip link add #{edge} type veth peer name #{peer}
      ip link set #{peer} netns #{ns}
      ip addr add #{GATEWAY}/30 dev #{edge}
      ip link set #{edge} up
      ip -n #{ns} link set lo up
      ip -n #{ns} addr add #{BACKEND}/30 dev #{peer}
      ip -n #{ns} link set #{peer} up
      ip -n #{ns} route add default via #{GATEWAY}
      mkdir -m 0755 -- #{dir}
      printf '%s\n' #{Shellwords.escape("oxidized-pair:#{node}")} > #{dir}/index.html
      systemd-run --quiet --unit=#{unit} --property=RuntimeMaxSec=900 \
        /usr/sbin/ip netns exec #{ns} /usr/bin/python3 -m http.server #{PORT} --bind #{BACKEND} --directory #{dir}
    BASH
  end

  def cleanup_resources(state, log)
    resources = state.fetch('resources')
    mode = state.fetch('mode')
    change_stage(state, 'cleaning')
    log.call('Cleaning up and checking each router against its starting Git revision.')
    failures = []
    NODES.reverse_each do |node|
      begin
        remove_backend(resources, node, mode)
        wait_for_backup(node) do |lines|
          read_commit(node, resources.fetch('original').fetch(node)).sort == lines.sort
        end
      rescue StandardError => error
        failures << error
      end
    end
    raise failures.first unless failures.empty?

    state.delete('resources')
    event(state, 'failover_cleaned')
  end

  def remove_backend(resources, node, mode)
    ns, edge, _, unit, dir = names(resources)
    token = resources.fetch('token')
    owner = root_run(node, "if test -L #{MARKER}; then readlink -- #{MARKER}; elif test -e #{MARKER}; then echo other; fi",
                     'Checking failover resource ownership').strip
    return if owner.empty?
    raise Error, 'Ownership of the standby lab resources could not be verified.' unless owner == token

    remove_config(resources, node, mode)
    root_run(node, <<~BASH, 'Cleaning isolated HTTP service and network')
      test "$(readlink -- #{MARKER})" = #{token}
      systemctl stop --quiet #{unit}.service >/dev/null 2>&1 || ! systemctl is-active --quiet #{unit}.service
      if ip link show dev #{edge} >/dev/null 2>&1; then ip link del dev #{edge}; fi
      if ip netns list | grep -Eq "^#{ns}( |$)"; then ip netns del #{ns}; fi
      if test -d #{dir}; then rm -f -- #{dir}/index.html; rmdir -- #{dir}; fi
      rm -- #{MARKER}
    BASH
  end

  def remove_config(resources, node, mode)
    commands = running_commands(node)
    branches = mode == 'vrrp' ? %w[vrrp nat] : %w[dummy nat]
    deletes = branches.filter_map do |kind|
      path = resources.fetch('prefixes').fetch(node).fetch(kind)
      allowed_paths = PREFIXES.fetch(kind)
      raise Error, 'Unexpected cleanup branch in the standby lab state.' unless allowed_paths.include?(path)

      current = scoped(commands, path)
      next if current.empty?

      expected = kind == 'vrrp' ? vrrp_commands(resources, node) + ["set #{VRRP} disable"] :
                                 (kind == 'nat' ? nat_commands : service_commands.first(1))
      valid = normalized(expected + allowed_paths.map { |suffix| "set #{suffix}" })
      raise Error, 'A lab branch contains settings outside the standby test.' unless (normalized(current) - valid).empty?

      "delete #{path}"
    end
    configure(node, deletes, 'Removing only owned failover configuration') unless deletes.empty?
  end

  def vrrp_commands(resources, node)
    peers = resources.fetch('peers')
    peer = (NODES - [node]).first
    { 'interface' => 'eth0', 'vrid' => '81', 'priority' => node == PRIMARY ? '120' : '100',
      'address' => "#{VIP}/32", 'hello-source-address' => IPAddr.new(peers.fetch(node)).to_s,
      'peer-address' => IPAddr.new(peers.fetch(peer)).to_s }.map { |key, value| "set #{VRRP} #{key} #{value}" }
  end

  def nat_commands
    { 'inbound-interface name' => 'eth0', 'destination address' => VIP, 'destination port' => PORT,
      'protocol' => 'tcp', 'translation address' => BACKEND, 'translation port' => PORT }
      .map { |setting, value| "set #{NAT} #{setting} #{value}" }
  end

  def service_commands
    ["set #{DUMMY} address #{VIP}/32"] + nat_commands
  end

  def service_snapshot?(lines)
    normalized(scoped(lines, DUMMY) + scoped(lines, NAT)) == normalized(service_commands)
  end

  def role_snapshot?(lines)
    scoped(lines, VRRP).any? && normalized(scoped(lines, NAT)) == normalized(nat_commands)
  end

  def wait_role(node, expected)
    deadline = monotonic + 25
    loop do
      lines = router(node).run(router(node).send(:vbash, 'run show vrrp'), 'Verifying VRRP role')
      return if lines.lines.any? { |line| line.split.first == 'OXIDIZED-PAIR' && line.split.include?(expected) }
      raise Error, 'VRRP did not reach the expected state.' if monotonic >= deadline

      sleep 1
    end
  end

  def wait_owner(expected)
    deadline = monotonic + 32
    loop do
      return if http_owner == expected
      raise Error, 'The test HTTP service did not respond from the expected router.' if monotonic >= deadline

      sleep 0.35
    end
  end

  def wait_sample(probe, expected)
    deadline = monotonic + 32
    loop do
      sample = probe.call.find { |row| row[:owner] == expected }
      return sample if sample
      raise Error, 'The test client did not observe an HTTP handover.' if monotonic >= deadline

      sleep 0.15
    end
  end

  def http_owner
    request = Net::HTTP.new(VIP, PORT, nil)
    request.open_timeout = 0.65
    request.read_timeout = 0.65
    request.max_retries = 0
    response = request.get('/')
    NODES.find { |node| response.is_a?(Net::HTTPOK) && response.body.strip == "oxidized-pair:#{node}" }
  rescue IOError, SystemCallError, Timeout::Error, Net::HTTPBadResponse
    nil
  end

  def announce(node)
    root_run(node, "arping -U -q -I eth0 -s #{VIP} -c 2 -w 2 #{VIP}", 'Announcing the owned service IP')
  end

  def wait_for_backup(node)
    source = LabBackups.new(node)
    previous = source.latest_pull
    source.queue
    deadline = monotonic + 70
    last_checked = nil
    loop do
      pull = source.latest_pull
      if pull && pull != previous && pull['status'] == 'success'
        commit = GitBackups.new(@root, node).latest
        if commit && commit != last_checked
          return commit if yield(read_commit(node, commit))

          last_checked = commit
        end
      end
      raise Error, 'The expected service configuration was not saved in Git in time.' if monotonic >= deadline

      sleep 0.5
    end
  end

  def read_commit(node, commit)
    config = GitBackups.new(@root, node).configuration_at(commit)
    raise Error, 'The test service Git revision is unavailable.' unless config

    config.lines(chomp: true).grep(/\Aset /)
  end

  def running_commands(node)
    router(node).run(router(node).send(:vbash, 'run show configuration commands'), 'Reading active VyOS configuration')
                .lines(chomp: true).grep(/\Aset /)
  end

  def configure(node, commands, label)
    safe = commands.map { |line| Shellwords.join(Shellwords.split(line)) }
    script = (['configure'] + safe + %w[commit exit]).join(' && ')
    router(node).run(router(node).send(:vbash, script), label)
  end

  def root_run(node, script, label)
    router(node).run("sudo -n /bin/bash -c #{Shellwords.escape("set -eu\n#{script}")}", label)
  end

  def router(node)
    @routers ||= {}
    @routers[node] ||= LabRouter.new(node, root: @root)
  end

  def names(resources)
    token = resources.fetch('token')
    raise Error, 'Invalid standby lab resource ID.' unless /\A[0-9a-f]{16}\z/.match?(token)

    short = "oxh#{token[0, 8]}"
    ["#{short}n", "#{short}r", "#{short}p", "oxidized-http-#{token}", "/run/oxidized-http-#{token}"]
  end

  def scoped(commands, path)
    commands.grep(/\Aset #{Regexp.escape(path)}(?: |\z)/)
  end

  def normalized(commands)
    commands.map { |line| Shellwords.split(line) }.sort
  end

  def route_overlaps?(destination)
    return false if [nil, 'default', '0.0.0.0/0'].include?(destination)

    route = IPAddr.new(destination)
    NETWORK.include?(route) || route.include?(NETWORK)
  end

  def read_state
    JSON.parse(File.read(@path))
  rescue Errno::ENOENT
    { 'state' => 'idle', 'events' => [], 'results' => {} }
  end

  def persist(state)
    PullStatus.write_atomically(@path, JSON.generate(state))
  end

  def change_stage(state, stage)
    state['state'] = stage
    persist(state)
  end

  def event(state, kind, details = {})
    state.fetch('events') << { 'kind' => kind, 'time' => now }.merge(details)
    persist(state)
  end

  def now
    Time.now.utc.iso8601(6)
  end

  def monotonic
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
