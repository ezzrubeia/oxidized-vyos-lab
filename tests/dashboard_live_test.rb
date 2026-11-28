require 'minitest/autorun'
require 'rack/mock'
require 'tmpdir'
require_relative '../dashboard/server'

class DashboardLiveTest < Minitest::Test
  FakeLab = Struct.new(:state) do
    def status
      { state: state, baseline: nil, restore_command: nil, checks: [], can_cleanup: false }
    end

    def record_fault_backup(_commit); end
  end

  FakeBackups = Struct.new(:root) do
    def queue
      PullStatus.record(Dashboard::NODE, 'node_success', 'success', root: root)
    end
  end

  def setup
    @root = Dir.mktmpdir('dashboard-test')
    @repo = File.join(@root, 'configs.git')
    @work = File.join(@root, 'work')
    FileUtils.mkdir(@work)
    output, initialized = Open3.capture2e('git', 'init', '--bare', @repo)
    raise output unless initialized.success?
    git('config', 'user.name', 'Dashboard test')
    git('config', 'user.email', 'fixture@example.invalid')
    @original = save('LAB-BASELINE', 'first', 'old-secret', '2026-06-01T00:00:00Z')
    @edited = save('LAB-UPDATED', 'changed', 'new-secret', '2026-06-01T00:01:00Z')
    @metadata = save('LAB-UPDATED', 'new history comment', 'new-secret', '2026-06-01T00:02:00Z')
    app = Dashboard.new(@original, root: @root, approval_path: File.join(@root, 'approval'),
                        backups: FakeBackups.new(@root), route_demo: FakeLab.new('idle'),
                        evidence_path: File.join(@root, 'missing-evidence.json'))
    @request = Rack::MockRequest.new(app)
    @headers = { 'HTTP_HOST' => Dashboard::HOST, 'HTTP_ORIGIN' => Dashboard::ORIGIN }
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def test_git_diff_uses_real_commands_and_redacts_sensitive_fields
    state = status.fetch('git')
    assert_equal @metadata, state['latest']
    assert_equal 'drift', state['state']
    assert_equal Time.utc(2026, 6, 1, 0, 1), Time.iso8601(state.fetch('last_change_at'))

    response = @request.get("/api/diff?from=#{@original}&to=#{@metadata}", @headers)
    assert_equal 200, response.status
    lines = JSON.parse(response.body).fetch('lines')
    assert_includes lines, { 'kind' => 'remove', 'text' => "set interfaces ethernet eth0 description 'LAB-BASELINE'" }
    assert_includes lines, { 'kind' => 'add', 'text' => "set interfaces ethernet eth0 description 'LAB-UPDATED'" }
    refute_match(/old-secret|new-secret|Last commits/, response.body)
  end

  def test_an_earlier_git_commit_can_be_approved_and_metadata_does_not_cause_drift
    response = action('approve', commit: @edited)
    assert_equal 202, response.status
    assert_equal 'success', wait_for_job(response)['state']
    assert_equal @edited, status.fetch('git')['approved']
    assert_equal 'match', status.fetch('git')['state']
    assert_equal 'verified', status.dig('approval', 'state')
  end

  def test_signature_proof_cannot_be_reused_for_a_different_commit
    assert_equal 'unsigned', status.dig('approval', 'state')
    response = action('approve', commit: @edited)
    assert_equal 'success', wait_for_job(response)['state']
    proof_response = @request.get('/api/approval-proof', @headers)
    assert_equal 200, proof_response.status
    proof = JSON.parse(proof_response.body)
    assert_equal @edited, proof.fetch('commit')
    assert_includes proof.fetch('public_key'), 'BEGIN PUBLIC KEY'
    refute_includes proof_response.body, 'PRIVATE KEY'
    path = File.join(@root, 'approval.json')
    record = JSON.parse(File.read(path))
    File.write(path, JSON.generate(record.merge('commit' => @original)))
    assert_equal 'invalid', status.dig('approval', 'state')
    assert_nil status.dig('git', 'approved')
    assert_equal 404, @request.get('/api/approval-proof', @headers).status
  end

  def test_actions_require_a_local_origin_and_confirmation_for_router_changes
    blocked = @request.post('/api/actions', @headers.merge('HTTP_ORIGIN' => 'https://example.invalid',
                                                          'CONTENT_TYPE' => 'application/json',
                                                          input: JSON.generate(action: 'pull')))
    assert_equal 403, blocked.status
    assert_equal 422, action('lab_fault').status
    assert_equal 422, action('lab_guarded_rollback').status
    assert_equal 422, action('failover_vrrp', confirm: true).status
    assert_equal 422, action('benchmark', rounds: 8, confirm: true).status
    assert_equal 422, action('approve', commit: 'HEAD').status
  end

  def test_failover_requires_the_two_vyos_members_and_explicit_confirmation
    File.write(File.join(@root, 'router.db'), <<~INVENTORY)
      vyos-lab|192.0.2.1|vyos|vyos|fixture-password|22
      vyos-lab-2|192.0.2.2|vyos|vyos|fixture-password|22
    INVENTORY

    assert_equal true, status.dig('failover', 'available')
    assert_equal true, status.dig('failover', 'pair_idle')
    assert_equal 422, action('failover_git').status
    assert_equal 404, @request.get('/api/failover-report?mode=vrrp', @headers).status
  end

  def test_failover_restore_only_accepts_the_exact_service_configuration_from_git
    demo = FailoverDemo.new(root: @root, state_path: File.join(@root, 'pair.json'), signer: nil)
    service = demo.send(:service_commands)
    assert demo.send(:service_snapshot?, service)
    refute demo.send(:service_snapshot?, service + ['set nat destination rule 4981 description unexpected'])
    refute demo.send(:service_snapshot?, service.reject { |line| line.include?('translation address') })
  end

  def test_pull_completes_from_a_fresh_hook_event_without_inventing_a_git_commit
    response = action('pull')
    assert_equal 202, response.status
    job = wait_for_job(response)
    assert_equal 'success', job['state']
    assert_equal false, job.fetch('result')['changed']
    assert_equal @metadata, job.fetch('result')['commit']
    assert_equal 'success', status.fetch('pull')['state']
  end

  def test_second_router_keeps_its_own_status_git_history_and_approval
    File.write(File.join(@root, 'router.db'), <<~INVENTORY)
      vyos-lab|192.0.2.1|vyos|vyos|fixture-password|22
      vyos-second|192.0.2.2|vyos|vyos|fixture-password|22
      other-device|192.0.2.3|ios|fixture|fixture-password|22
      ..|192.0.2.4|vyos|fixture|fixture-password|22
    INVENTORY
    File.write(File.join(@work, 'vyos-second'), "set system host-name 'vyos-second'\n")
    git('add', 'vyos-second')
    git('commit', '-m', 'second device')
    second = git('rev-parse', 'HEAD').strip
    PullStatus.record('vyos-second', 'node_fail', 'unreachable', root: @root)
    snapshot = { captured_at: '2026-06-01T00:03:00Z', interfaces: [{ name: 'eth2', link: 'down' }],
                 incidents: [{ interface: 'eth2', detected_at: '2026-06-01T00:03:00Z' }] }
    PullStatus.write_atomically(File.join(@root, 'interface-state', 'vyos-second.json'), JSON.generate(snapshot))
    experiments = File.join(@root, 'node-experiments', 'vyos-second')
    PullStatus.write_atomically(File.join(experiments, 'route-demo.json'), JSON.generate(state: 'faulted',
                                  baseline: second, original: second, checks: [{ label: 'During outage', sent: 2, received: 0 }]))
    PullStatus.write_atomically(File.join(experiments, 'latest-syslog-run.json'), JSON.generate(kind: 'live', node: 'vyos-second'))

    main = status
    assert_equal %w[vyos-lab vyos-second other-device], main.fetch('nodes').map { |node| node['name'] }
    assert_equal @metadata, main.dig('git', 'latest')
    assert_equal 'pending', main.dig('pull', 'state')
    refute_match(/fixture-password|192\.0\.2\./, JSON.generate(main.fetch('nodes')))
    other = status('/api/status?node=vyos-second')
    assert_equal [second], other.dig('git', 'commits').map { |commit| commit['id'] }
    assert_equal 'failed', other.dig('pull', 'state')
    assert_equal 'eth2', other.dig('interfaces', 'incidents', 0, 'interface')
    assert_equal 'faulted', other.dig('lab', 'state')
    assert_equal second, other.dig('lab', 'fault_commit')
    assert_equal 'fail', other.fetch('audit').find { |entry| entry['rule'] == 'required_route' }.fetch('outcome')
    assert_equal 'vyos-second', other.dig('benchmark', 'node')
    assert_equal 'idle', main.dig('lab', 'state')
    assert_nil main['benchmark']
    assert_nil status('/api/status?node=other-device')['lab']
    assert_equal 422, action('lab_setup', node: 'other-device').status
    assert_equal 422, action('lab_restore', node: 'vyos-second').status
    assert_equal 422, action('pull', node: 'unlisted').status
    assert_equal 422, @request.get('/api/status?node=unlisted', @headers).status

    response = action('approve', node: 'vyos-second', commit: second)
    assert_equal 202, response.status
    assert_equal 'success', wait_for_job(response)['state']
    assert_equal second, status('/api/status?node=vyos-second').dig('git', 'approved')
    assert_equal @original, status.dig('git', 'approved')
  end

  def test_operations_do_not_overlap
    operations = DashboardOperations.new
    release = Queue.new
    started = Queue.new
    operations.enqueue('pull') do
      started << true
      release.pop
    end
    started.pop
    assert_raises(DashboardOperations::Busy) { operations.enqueue('approve') {} }
  ensure
    release << true
  end

  def test_cleanup_recognizes_the_demo_route_with_numeric_iproute_type
    routes = [{ 'dst' => '198.18.78.0/30', 'type' => '6', 'protocol' => '99', 'metric' => 40_193 }]
    router = Object.new
    router.define_singleton_method(:run) { |_, _| JSON.generate(routes) }
    demo = RouteDemo.new(router, nil, state_path: File.join(@root, 'route-state.json'))

    assert demo.send(:owned_fallback?)
    routes.first['metric'] = 800
    refute demo.send(:owned_fallback?)
  end

  def test_fault_backup_is_identified_before_restoration_and_kept_as_a_reference
    state_file = File.join(@root, 'route-state.json')
    legacy_label = DashboardLanguage::LEGACY_LABELS.key('During outage')
    File.write(state_file, JSON.generate(state: 'faulted', baseline: @edited, original: @original,
                                         checks: [{ label: legacy_label, sent: 2, received: 0 }]))
    demo = RouteDemo.new(nil, nil, state_path: state_file, repo: @repo)
    refute demo.status[:restore_ready]

    fault = save('LAB-BASELINE', 'fault capture', 'old-secret', '2026-06-01T00:03:00Z')
    assert demo.status[:restore_ready]
    assert_equal fault, demo.status[:fault_commit]

    demo.record_fault_backup(fault)
    save('LAB-UPDATED', 'later', 'new-secret', '2026-06-01T00:04:00Z')
    refute demo.status[:restore_ready]
    assert_equal [{ baseline: @edited, commit: fault }], demo.status[:fault_backups]
  end

  def test_export_uses_saved_results_and_git_times_after_demo_cleanup
    state_file = File.join(@root, 'route-state.json')
    File.write(state_file, JSON.generate(state: 'idle', baseline: @original, checks: [
      { label: 'Before outage', sent: 2, received: 2, commit: @original },
      { label: 'During outage', sent: 2, received: 0, commit: @edited, observed_at: '2026-06-01T00:00:58Z' },
      { label: 'After recovery', sent: 3, received: 3, commit: @metadata, seconds: 3.044,
        observed_at: '2026-06-01T00:01:57Z' }
    ]))
    demo = RouteDemo.new(nil, nil, state_path: state_file, repo: @repo)
    app = Dashboard.new(@original, root: @root, approval_path: File.join(@root, 'approval'), route_demo: demo)
    request = Rack::MockRequest.new(app)
    response = request.get("/api/demo-report?node=vyos-lab&run=#{@metadata}", @headers)
    assert_equal 200, response.status
    assert_match(/attachment; filename="oxidized-demo-/, response['content-disposition'])
    assert_includes response.body, "2 / 2 | — | 2026-06-01T00:00:00Z | `#{@original}`"
    assert_includes response.body, '0 / 2 | 2026-06-01T00:00:58Z | 2026-06-01T00:01:00Z'
    assert_includes response.body, '3 / 3 | 2026-06-01T00:01:57Z | 2026-06-01T00:02:00Z'
    assert_includes response.body, '**3.044 s**'
    refute_match(/old-secret|new-secret/, response.body)
    english = request.get("/api/demo-report?node=vyos-lab&run=#{@metadata}&lang=en", @headers)
    assert_includes english.body, '# VyOS Route Recovery Demo'
    assert_includes english.body, 'After recovery | 3 / 3'
    page = request.get('/?lang=en', @headers)
    assert_includes page.body, '<html lang="en" dir="ltr">'
    assert_includes request.get('/', @headers).body, '<html lang="en" dir="ltr">'
    assert_includes request.get('/?lang=ar', @headers).body, '<html lang="ar" dir="rtl">'
    assert_includes request.get("/api/demo-report?run=#{@metadata}&lang=ar", @headers).body,
                    DashboardLanguage::LABELS.fetch('After recovery') + ' | 3 / 3'
    assert_equal 404, request.get('/api/demo-report?run=missing', @headers).status
  end

  private

  def action(name, **params)
    data = JSON.generate(params.merge(action: name))
    @request.post('/api/actions', @headers.merge('CONTENT_TYPE' => 'application/json', input: data))
  end

  def status(path = '/api/status')
    response = @request.get(path, @headers)
    assert_equal 200, response.status
    JSON.parse(response.body)
  end

  def wait_for_job(response)
    id = JSON.parse(response.body).fetch('id')
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    loop do
      job = status['job']
      return job if job && job['id'] == id && %w[success failed].include?(job['state'])

      flunk('Dashboard action did not finish') if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
      sleep 0.05
    end
  end

  def save(description, comment, secret, date)
    File.write(File.join(@work, Dashboard::NODE), <<~CONFIG)
      # # Last commits:
      # #{comment}
      set interfaces ethernet eth0 description '#{description}'
      set system login user fixture authentication encrypted-password '#{secret}'
    CONFIG
    git('add', Dashboard::NODE)
    git('commit', '-m', 'fixture', env: { 'GIT_AUTHOR_DATE' => date, 'GIT_COMMITTER_DATE' => date })
    git('rev-parse', 'HEAD').strip
  end

  def git(*args, env: {})
    output, status = Open3.capture2e(env, 'git', "--git-dir=#{@repo}", "--work-tree=#{@work}", *args)
    raise output unless status.success?

    output
  end
end
