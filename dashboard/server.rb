require 'erb'
require 'json'
require 'rack'
require 'time'
require_relative '../syslog/compare'
require_relative 'approval_signature'
require_relative 'git_backups'
require_relative 'language'
require_relative 'operations'
require_relative 'pull_status'
require_relative 'route_demo'
require_relative 'failover_demo'

class Dashboard
  NODE = 'vyos-lab'.freeze
  APPROVAL_PATH = '/home/oxidized/.config/approved-commit'.freeze
  HOST = '127.0.0.1:8187'.freeze
  ORIGIN = "http://#{HOST}".freeze
  TEMPLATE = ERB.new(File.read(File.join(__dir__, 'index.html.erb'), encoding: 'UTF-8'))
  ASSETS = { '/assets/app.css' => ['app.css', 'text/css'],
             '/assets/locale.js' => ['locale.js', 'text/javascript'],
             '/assets/app.js' => ['app.js', 'text/javascript'] }.freeze
  LAB_ACTIONS = RouteDemo::ACTIONS.keys.freeze
  FAILOVER_ACTIONS = %w[failover_git failover_vrrp failover_cleanup].freeze
  CONFIRMED_ACTIONS = (%w[lab_fault lab_restore lab_cleanup lab_guarded_confirm lab_guarded_rollback benchmark] +
                       FAILOVER_ACTIONS).freeze
  ACTIONS = (%w[pull approve benchmark] + LAB_ACTIONS + FAILOVER_ACTIONS).freeze
  LAB_ONLY = (LAB_ACTIONS + ['benchmark']).freeze

  def initialize(default_commit, root: PullStatus::ROOT, approval_path: APPROVAL_PATH,
                 backups: nil, route_demo: nil, evidence_path: File.expand_path('../evidence/syslog-five-rounds.json', __dir__))
    @default_commit = default_commit
    @approval_path = approval_path
    @root = root
    @gits = {}
    @backups = backups
    @labs = route_demo ? { NODE => route_demo } : {}
    @benchmarks = {}
    @evidence_path = evidence_path
    @operations = DashboardOperations.new
    @signer = ApprovalSignature.new(File.dirname(approval_path))
    @failover = FailoverDemo.new(root: root, state_path: File.join(File.dirname(approval_path), 'failover.json'),
                                 signer: @signer)
  end

  def call(env)
    request = Rack::Request.new(env)
    return error_response(403, 'Open the dashboard at its local address.') unless env['HTTP_HOST'] == HOST

    if request.get? || request.head?
      response = read(request)
      return response if request.get?

      status, headers, = response
      return [status, headers, []]
    end
    return error_response(404, 'Page not found.') unless request.post?
    return error_response(403, 'Run this action from the local dashboard.') unless env['HTTP_ORIGIN'] == ORIGIN

    case request.path_info
    when '/api/actions' then enqueue(request)
    when '/approve' then legacy_approve(request)
    else error_response(404, 'Page not found.')
    end
  rescue DashboardOperations::Busy
    error_response(409, 'Wait for the current operation to finish.')
  rescue Rack::QueryParser::ParameterTypeError, JSON::ParserError
    error_response(400, 'Invalid request format.')
  rescue SystemCallError => error
    warn "Could not access dashboard data (#{error.class})"
    error_response(503, 'Dashboard data is unavailable.')
  end

  private

  def read(request)
    path = request.path_info
    if path == '/assets/locale-data.js'
      return response(200, "window.oxidizedLocaleCatalog = #{JSON.generate(DashboardLanguage::CATALOG)};", 'text/javascript')
    end

    if ASSETS.key?(path)
      filename, type = ASSETS.fetch(path)
      return response(200, File.read(File.join(__dir__, filename), encoding: 'UTF-8'), type)
    end

    if path == '/'
      language = request.GET['lang'] == 'ar' ? 'ar' : 'en'
      return response(200, TEMPLATE.result(binding), 'text/html')
    end
    unless %w[/api/status /api/diff /api/demo-report /api/approval-proof /api/failover-report].include?(path)
      return error_response(404, 'Page not found.')
    end

    nodes = inventory
    node = select_node(request.GET['node'], nodes)
    return error_response(422, 'Choose a router from the device list.') unless node

    case path
    when '/api/status'
      json(200, status(node, nodes))
    when '/api/diff'
      diff = git_for(node).diff(request.GET['from'], request.GET['to'])
      diff ? json(200, diff) : error_response(422, 'Choose two available Git revisions.')
    when '/api/demo-report'
      return error_response(404, 'The requested recovery result is unavailable.') unless vyos?(node, nodes)

      demo_report(node, request.GET['run'], english: request.GET['lang'] != 'ar')
    when '/api/approval-proof'
      record = signed_approval(node)
      unless record && @signer.valid?(record, node, record['commit'])
        return error_response(404, 'This router has no valid signed approval.')
      end

      result = json(200, @signer.proof(record))
      result[1]['content-disposition'] = "attachment; filename=\"oxidized-approval-#{node}.json\""
      result
    when '/api/failover-report'
      mode = request.GET['mode']
      record = @failover.status.fetch('results')[mode] if FailoverDemo::MODES.include?(mode)
      return error_response(404, 'The requested standby result is unavailable.') unless record

      result = json(200, record.merge('events' => record.fetch('events').sort_by { |entry| entry.fetch('time') }))
      result[1]['content-disposition'] = "attachment; filename=\"oxidized-failover-#{mode}.json\""
      result
    end
  end

  def inventory
    File.foreach(File.join(@root, 'router.db')).filter_map do |line|
      match = /\A([A-Za-z0-9_.@-]+)\|[^|]+\|([A-Za-z0-9_.-]+)\|/.match(line)
      { name: match[1], model: match[2] } if match && !%w[. ..].include?(match[1])
    end.uniq { |device| device[:name] }
  rescue Errno::ENOENT
    [{ name: NODE, model: 'vyos' }]
  end

  def select_node(selected, nodes = inventory)
    return selected if nodes.any? { |device| device[:name] == selected }
    return if selected

    nodes.find { |device| device[:name] == NODE }&.fetch(:name) || nodes.first&.fetch(:name)
  end

  def git_for(node)
    @gits[node] ||= GitBackups.new(@root, node)
  end

  def vyos?(node, nodes)
    nodes.any? { |device| device[:name] == node && device[:model] == 'vyos' }
  end

  def experiment_path(node, filename)
    directory = File.dirname(@approval_path)
    directory = File.join(directory, 'node-experiments', node) unless node == NODE
    File.join(directory, filename)
  end

  def lab_for(node)
    @labs[node] ||= RouteDemo.new(LabRouter.new(node, root: @root), @backups || LabBackups.new(node),
                                  state_path: experiment_path(node, 'route-demo.json'), node: node,
                                  repo: File.join(@root, 'configs.git'), signer: @signer)
  end

  def benchmark_for(node)
    @benchmarks[node] ||= DashboardBenchmark.new(
      experiment_path(node, 'latest-syslog-run.json'), node == NODE ? @evidence_path : nil,
      File.expand_path('../syslog/compare.rb', __dir__), node: node
    )
  end

  def status(node, nodes)
    jobs = @operations.jobs
    lab_status = lab_for(node).status if vyos?(node, nodes)
    benchmark = benchmark_for(node) if lab_status
    references = []
    if lab_status
      references << lab_status[:baseline]
      references.concat(lab_status.fetch(:fault_backups, []).flat_map { |fault| fault.values_at(:baseline, :commit) })
      references.concat(lab_status.fetch(:runs, []).flat_map do |run|
        run.values_at(:before, :fault, :restored).map { |check| check[:commit] }
      end)
    end
    approval = approval_status(node)
    git = git_for(node).summary(approval[:state] == 'invalid' ? nil : approval[:commit], references: references)
    pair_available = FailoverDemo::NODES.all? { |member| vyos?(member, nodes) }
    pair_idle = pair_available && (FailoverDemo::NODES - [node]).all? { |member| lab_for(member).status[:state] == 'idle' } &&
                (!FailoverDemo::NODES.include?(node) || lab_status[:state] == 'idle')
    { node: node, nodes: nodes, lab_node: NODE, pull: pull_status(node, jobs.first), git: git,
      failover: @failover.status.merge('available' => pair_available, 'pair_idle' => pair_idle),
      approval: approval, audit: lab_status ? audit_configuration(node, git[:latest], lab_status) : [],
      interfaces: read_snapshot(node), job: jobs.first, jobs: jobs, lab: lab_status,
      benchmark: benchmark&.status, benchmark_reference: benchmark&.reference }
  end

  def pull_status(node, job)
    recorded = PullStatus.read(node, root: @root)
    state = if job && job[:node] == node && job[:action] == 'pull' && %w[queued running].include?(job[:state])
              'running'
            elsif recorded['failed']
              'failed'
            elsif recorded['last_success']
              'success'
            else
              'pending'
            end
    { state: state, last_success: recorded['last_success'], last_attempt: recorded['last_attempt'],
      status: recorded['status'], attempts: recorded.fetch('attempts', []) }
  end

  def audit_configuration(node, commit, lab_status)
    configuration = git_for(node).configuration_at(commit)
    return [] unless configuration

    lines = configuration.lines(chomp: true)
    expect_route = lab_status[:baseline] && lab_status[:state] != 'idle'
    required_route = lines.find { |line| RouteDemo::ROUTE_PATTERN.match?(line) }
    ssh = lines.grep(/\Aset service ssh(?: |\z)/)
    [{ rule: 'ssh_enabled', outcome: ssh.empty? ? 'fail' : 'pass', evidence: ssh.empty? ? nil : 'set service ssh' },
     { rule: 'required_route', outcome: expect_route ? (required_route ? 'pass' : 'fail') : 'inactive',
       evidence: RouteDemo::ROUTE_COMMAND, commit: commit }]
  end

  def read_snapshot(node)
    JSON.parse(File.read(File.join(@root, 'interface-state', "#{node}.json"), encoding: 'UTF-8'))
  rescue Errno::ENOENT
    nil
  end

  def demo_report(node, id, english:)
    run = lab_for(node).status.fetch(:runs, []).find { |entry| entry[:id] == id }
    return error_response(404, 'The requested recovery result is unavailable.') unless run

    git = git_for(node)
    lines = [DashboardLanguage.text('# VyOS Route Recovery Demo', english: english), '',
             DashboardLanguage.text('Router `%{router}`', english: english, router: node), '',
             DashboardLanguage.text('| Stage | Ping replies (received / sent) | Ping check time (UTC) | Git backup time (UTC) | Git revision |',
                                    english: english), '| --- | --- | --- | --- | --- |']
    { before: 'Before outage', fault: 'During outage', restored: 'After recovery' }.each do |stage, label|
      check = run.fetch(stage)
      commit = check.fetch(:commit)
      git_time = git.commit_details(commit)&.fetch(:time)
      title = DashboardLanguage.text(label, english: english)
      lines << "| #{title} | #{check[:received]} / #{check[:sent]} | #{utc_time(check[:observed_at])} | #{utc_time(git_time)} | `#{commit}` |"
    end
    seconds = run.fetch(:restored)[:seconds]
    if seconds
      lines.concat(['', DashboardLanguage.text('Time from starting restoration to the first ping reply was **%{seconds} s**.',
                                               english: english, seconds: seconds)])
    end
    note = DashboardLanguage.text('Ping timestamps are recorded at check completion. A dash marks an unavailable timestamp.',
                                  english: english)
    lines.concat(['', note, ''])
    result = response(200, lines.join("\n"), 'text/markdown')
    result[1]['content-disposition'] = "attachment; filename=\"oxidized-demo-#{run.fetch(:id)[0, 12]}.md\""
    result
  end

  def utc_time(value)
    value ? Time.iso8601(value).utc.iso8601 : '—'
  end

  def enqueue(request)
    return error_response(415, 'Send the request as JSON.') unless request.media_type == 'application/json'

    body = request.body.read(4097).to_s
    return error_response(413, 'The request exceeds the size limit.') if body.bytesize > 4096

    data = JSON.parse(body)
    action = data['action'] if data.is_a?(Hash)
    return error_response(422, 'Unknown operation.') unless ACTIONS.include?(action)
    nodes = inventory
    node = select_node(data['node'], nodes)
    return error_response(422, 'Choose a router from the device list.') unless node
    is_vyos = vyos?(node, nodes)
    if !is_vyos && LAB_ONLY.include?(action)
      return error_response(422, 'This action is available for VyOS devices.')
    end
    if FAILOVER_ACTIONS.include?(action) && !FailoverDemo::NODES.all? { |member| vyos?(member, nodes) }
      return error_response(422, 'The standby test requires both VyOS routers in the lab inventory.')
    end
    if LAB_ONLY.include?(action) && FailoverDemo::NODES.include?(node) && @failover.status['cleanup_available']
      return error_response(409, 'Clean up the previous standby lab first.')
    end

    if CONFIRMED_ACTIONS.include?(action) && data['confirm'] != true
      return error_response(422, 'Confirm to run the action on the lab.')
    end
    if action == 'approve' && !git_for(node).configuration_at(data['commit'])
      return error_response(422, 'Choose a valid Git revision.')
    end
    if action == 'benchmark' && ![2, 5].include?(data['rounds'])
      return error_response(422, 'Choose two or five rounds per method.')
    end

    id = @operations.enqueue(action, node: node) { |log| perform(action, node, is_vyos, data, log) }
    json(202, { id: id })
  end

  def perform(action, node, is_vyos, data, log)
    case action
    when 'pull'
      pull_now(node, is_vyos, log)
    when 'approve'
      approve(node, data.fetch('commit'), log)
    when 'failover_cleanup'
      @failover.cleanup(log: log)
    when 'failover_git', 'failover_vrrp'
      unless FailoverDemo::NODES.all? { |member| lab_for(member).status[:state] == 'idle' }
        raise DashboardOperationError, 'Clean up recovery demos on both routers before starting the standby test.'
      end

      @failover.run(action.delete_prefix('failover_'), log: log)
    when 'benchmark'
      unless lab_for(node).status.fetch(:state) == 'idle'
        raise DashboardOperationError, 'Clean up the recovery demo before running the benchmark.'
      end
      benchmark_for(node).run(data.fetch('rounds'), log)
    else
      lab_for(node).perform(action, log: log)
    end
  rescue RouteDemo::Error, FailoverDemo::Error => error
    raise DashboardOperationError, error.message
  end

  def pull_now(node, is_vyos, log)
    git = git_for(node)
    before = PullStatus.read(node, root: @root)['last_attempt']
    previous = git.latest
    (@backups || LabBackups.new(node)).queue
    log.call("Oxidized queued a fetch for #{node}.")
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 150
    loop do
      pull = PullStatus.read(node, root: @root)
      attempt = pull['last_attempt']
      if attempt && attempt != before
        raise DashboardOperationError, 'Router fetch failed after retries were exhausted.' if pull['failed']

        # The success hook runs just before Git storage. The status endpoint also reads the live HEAD.
        sleep 0.6
        current = git.latest
        lab_for(node).record_fault_backup(current) if is_vyos
        changed = current && current != previous
        log.call(changed ? "Git revision #{current[0, 12]} was saved." : 'Fetch succeeded. The Git revision is unchanged.')
        return { commit: current, previous_commit: previous, changed: !!changed, completed_at: attempt }
      end
      if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
        raise DashboardOperationError, 'Timed out waiting for the fetch. Check lab connectivity.'
      end

      sleep 0.35
    end
  end

  def approve(node, commit, log)
    raise DashboardOperationError, 'The requested revision is unavailable in Git.' unless git_for(node).configuration_at(commit)

    save_approval(node, commit)
    log.call("Git revision #{commit[0, 12]} is now the approved baseline.")
    { approved: commit }
  end

  def legacy_approve(request)
    node = select_node(request.POST['node'])
    return error_response(422, 'Choose a router from the device list.') unless node

    @operations.when_idle do
      selected = request.POST['commit']
      unless selected && selected == git_for(node).latest
        return error_response(409, 'Refresh the dashboard and review the latest revision before approving.')
      end

      save_approval(node, selected)
    end
    [303, { 'location' => '/', 'cache-control' => 'no-store' }, []]
  end

  def approval_path(node)
    node == NODE ? @approval_path : File.join(File.dirname(@approval_path), 'node-approvals', "#{node}.txt")
  end

  def save_approval(node, commit)
    PullStatus.write_atomically("#{approval_path(node)}.json", JSON.generate(@signer.sign(node, commit)))
  end

  def signed_approval(node)
    record = JSON.parse(File.read("#{approval_path(node)}.json"))
    record.is_a?(Hash) ? record : {}
  rescue Errno::ENOENT
    nil
  rescue JSON::ParserError
    {}
  end

  def approval_status(node)
    record = signed_approval(node)
    if record
      commit = record['commit']
      valid = @signer.valid?(record, node, commit)
      return { state: valid ? 'verified' : 'invalid', commit: commit,
               fingerprint: valid ? record['fingerprint'] : nil, issued_at: valid ? record['issued_at'] : nil }
    end
    commit = read_legacy_approval(node)
    { state: commit ? 'unsigned' : 'missing', commit: commit }
  end

  def read_legacy_approval(node)
    File.read(approval_path(node)).strip
  rescue Errno::ENOENT
    @default_commit if node == NODE
  end

  def error_response(status, message)
    json(status, { error: message })
  end

  def json(status, data)
    response(status, JSON.generate(data), 'application/json')
  end

  def response(status, body, type)
    [status, { 'content-type' => "#{type}; charset=utf-8", 'cache-control' => 'no-store',
               'x-content-type-options' => 'nosniff', 'referrer-policy' => 'no-referrer',
               'x-frame-options' => 'DENY' }, [body]]
  end
end
