'use strict';

const find = (id) => document.getElementById(id);
const actionButtons = [...document.querySelectorAll('[data-action]')];
const views = [...document.querySelectorAll('[data-view]')];
const viewLinks = [...document.querySelectorAll('#view-nav a')];
const deviceSelector = find('device-select');
const translate = window.oxidizedLocale;
const english = document.documentElement.lang === 'en';
const comparison = [find('from-commit'), find('to-commit')];
const manualSelection = [false, false];
const fullCommit = /^[0-9a-f]{40}$/i;
const history = new Map();
const rendered = new Map();
const dash = '—';
const jobLabels = {
  pull: 'Configuration fetch',
  approve: 'Sign Git approval',
  lab_setup: 'Prepare test route',
  lab_ping: 'Ping check',
  lab_fault: 'Simulate outage',
  lab_restore: 'Restore route',
  lab_cleanup: 'Clean up demo',
  lab_guarded_confirm: 'Healthy change test',
  lab_guarded_rollback: 'Automatic rollback test',
  failover_git: 'Restore the service on standby',
  failover_vrrp: 'Automatic VRRP failover',
  failover_cleanup: 'Clean up the standby lab',
  benchmark: 'Run Syslog benchmark',
};
const jobStates = {
  queued: ['Queued', 'info'],
  running: ['Running', 'info'],
  success: ['Succeeded', 'success'],
  failed: ['Failed', 'danger'],
};
const pullStates = {
  pending: ['Waiting for a fetch', 'neutral'],
  running: ['Fetching', 'info'],
  success: ['Fetch succeeded', 'success'],
  failed: ['Fetch failed', 'danger'],
};
const gitStates = {
  match: ['Matches approved revision', 'success'],
  drift: ['Configuration drift', 'warning'],
  no_backup: ['Waiting for a Git backup', 'neutral'],
  no_baseline: ['No approved revision', 'neutral'],
};
const labStates = {
  idle: ['Not prepared', 'neutral'],
  healthy: ['Route ready', 'success'],
  faulted: ['Route down', 'danger'],
  restored: ['Restored', 'success'],
  recovery_required: ['Cleanup required', 'warning'],
};
const portStates = {
  up: ['Up', 'success'],
  down: ['Down', 'danger'],
  'admin-down': ['Administratively down', 'warning'],
  admin_down: ['Administratively down', 'warning'],
  unknown: ['Unknown', 'neutral'],
};
const modes = { periodic: 'Periodic', syslog: 'Syslog' };
const benchmarkKinds = {
  documented: ['Documented results', 'neutral'],
  running: ['Benchmark in progress', 'info'],
  live: ['Latest dashboard run', 'success'],
};
const checkLabels = {
  before: 'Before outage',
  fault: 'During outage',
  faulted: 'During outage',
  after: 'After recovery',
  restored: 'After recovery',
  ping: 'Ping check',
};
const dateOptions = {
  timeZone: 'Asia/Hebron',
  year: 'numeric',
  month: '2-digit',
  day: '2-digit',
  hour: '2-digit',
  minute: '2-digit',
  second: '2-digit',
  hourCycle: 'h23',
};
const dateFormat = new Intl.DateTimeFormat('en-GB', dateOptions);
const timelineDateFormat = new Intl.DateTimeFormat('en-GB', { ...dateOptions, fractionalSecondDigits: 3 });

let status = null;
let online = false;
let submitting = false;
let pending = null;
let pendingDialog = null;
let diffSequence = 0;
let requestedDiff = '';
let benchmarkWasRunning = false;
let selectedNode = new URLSearchParams(window.location.search).get('node') || '';

function element(tag, className, value) {
  const item = document.createElement(tag);
  if (className) item.className = className;
  if (value !== undefined && value !== null) item.textContent = translate(String(value));
  return item;
}

function changed(key, value) {
  const fingerprint = JSON.stringify(value);
  if (rendered.has(key) && rendered.get(key) === fingerprint) return false;
  rendered.set(key, fingerprint);
  return true;
}

function text(id, value) {
  find(id).textContent = translate(String(value ?? dash));
}

function short(commit) {
  return typeof commit === 'string' && fullCommit.test(commit) ? commit.slice(0, 9) : dash;
}

function commitText(id, commit) {
  text(id, short(commit));
  find(id).title = typeof commit === 'string' ? commit : '';
}

function displayTime(value, formatter = dateFormat) {
  const time = value && new Date(value);
  return time && Number.isFinite(time.getTime()) ? formatter.format(time) : dash;
}

function updateTime(item, value, formatter) {
  const formatted = displayTime(value, formatter);
  item.textContent = formatted;
  if (formatted !== dash) item.dateTime = value;
  else item.removeAttribute('datetime');
}

function badge(item, label, tone) {
  item.textContent = translate(label);
  item.dataset.tone = tone;
}

function showNotice(message) {
  text('notice', message);
  find('notice').hidden = !message;
}

function formatSeconds(value, precision = 2) {
  return Number.isFinite(value) ? `${value.toFixed(precision)} ${translate('s')}` : dash;
}

async function request(url, options = {}) {
  const signal = new AbortController();
  const timer = window.setTimeout(() => signal.abort(), 8000);
  try {
    const response = await fetch(url, { cache: 'no-store', ...options, signal: signal.signal });
    const data = await response.json().catch(() => null);
    if (!response.ok) {
      const error = new Error(data?.error || 'The request failed. Try again.');
      error.status = response.status;
      throw error;
    }
    if (!data || typeof data !== 'object') throw new Error('The dashboard response could not be read.');
    return data;
  } catch (error) {
    if (error.name === 'AbortError') throw new Error('The dashboard request timed out.');
    if (error instanceof TypeError) throw new Error('Could not reach the dashboard.');
    throw error;
  } finally {
    window.clearTimeout(timer);
  }
}

function activeJob() {
  return ['queued', 'running'].includes(status?.job?.state);
}

function showView() {
  const available = (view) => !status || status.lab || !['recovery', 'benchmark'].includes(view.id);
  const selected = views.find((view) => available(view) && `#${view.id}` === window.location.hash) ?? views[0];
  if (!selected) return;

  views.forEach((view) => { view.hidden = view !== selected; });
  viewLinks.forEach((link) => {
    if (link.hash === `#${selected.id}`) link.setAttribute('aria-current', 'page');
    else link.removeAttribute('aria-current');
  });
  return selected;
}

function renderRecoveryGuide(lab, restoreReady, busy) {
  if (!find('lab-next')) return;

  let step = 'setup';
  let hint = 'Prepare the test route to enable ping between the endpoints.';
  if (lab?.state === 'healthy') {
    step = 'fault';
    hint = lab.baseline && lab.baseline !== status?.git?.approved
      ? 'Ping is available. Approve the healthy revision in Git backups to show drift during the demo.'
      : 'The route is ready. Run ping, then simulate the outage.';
  } else if (lab?.state === 'faulted') {
    step = restoreReady ? 'restore' : 'pull';
    hint = restoreReady
      ? 'The outage is saved in Git. Review the diff, then restore the route.'
      : 'Save the outage revision to enable restoration.';
  } else if (lab?.state === 'restored') {
    step = 'restore';
    hint = 'The route is restored. Review the ping results or clean up the demo resources.';
  } else if (lab?.state === 'recovery_required') {
    step = null;
    hint = 'Clean up the demo before starting another run.';
  }
  if (!online) hint = 'Waiting for the dashboard to connect.';
  else if (busy) hint = 'An operation is running. Follow it in Activity.';
  if (!changed('recovery-guide', { step, hint })) return;

  ['lab-next', 'overview-lab-next'].forEach((id) => text(id, hint));
  ['setup', 'fault', 'pull', 'restore'].forEach((id) => {
    const item = find(`lab-step-${id}`);
    if (id === step) item.setAttribute('aria-current', 'step');
    else item.removeAttribute('aria-current');
  });
}

function controls() {
  const lab = status?.lab;
  const commit = comparison[1].value;
  const busy = Boolean(submitting || pending || activeJob());
  const common = online && status && !busy;
  const restoreReady = lab?.state === 'faulted' && Boolean(lab.restore_command) && lab.restore_ready !== false;
  const failover = status?.failover;
  const pairReady = failover?.available && failover.pair_idle && !failover.cleanup_available;
  const pairReserved = failover?.cleanup_available && [failover.primary, failover.backup].includes(status?.node);
  const permit = {
    pull: true,
    approve: fullCommit.test(commit) && (commit !== status?.git?.approved || status?.approval?.state !== 'verified'),
    lab_setup: lab?.state === 'idle',
    lab_ping: ['healthy', 'faulted', 'restored'].includes(lab?.state),
    lab_fault: ['healthy', 'restored'].includes(lab?.state),
    lab_restore: restoreReady,
    lab_cleanup: Boolean(lab?.can_cleanup),
    lab_guarded_confirm: ['healthy', 'restored'].includes(lab?.state),
    lab_guarded_rollback: ['healthy', 'restored'].includes(lab?.state),
    failover_git: pairReady,
    failover_vrrp: pairReady,
    failover_cleanup: Boolean(failover?.available && failover.cleanup_available),
    benchmark: lab?.state === 'idle',
  };
  actionButtons.forEach((button) => {
    const available = button.id === 'lab-pull-action'
      ? lab?.state === 'faulted' && !restoreReady
      : permit[button.dataset.action];
    const action = button.dataset.action;
    const conflictsWithPair = pairReserved && (action.startsWith('lab_') || action === 'benchmark');
    button.disabled = !common || !available || conflictsWithPair;
  });
  find('compare').disabled = !online || comparison.some((select) => !fullCommit.test(select.value));
  find('bench-rounds').disabled = busy;
  find('failover-cleanup').hidden = !failover?.cleanup_available || busy;
  deviceSelector.disabled = !online || !status || submitting || Boolean(pendingDialog);
  renderRecoveryGuide(lab, restoreReady, busy);
}

function renderDevices() {
  if (changed('devices', [status.nodes, status.node])) {
    const options = status.nodes.map((device) => {
      const option = element('option', '', device.name);
      option.value = device.name;
      return option;
    });
    deviceSelector.replaceChildren(...options);
    deviceSelector.value = status.node;
  }
  if (changed('lab-availability', Boolean(status.lab))) {
    document.querySelectorAll('[data-lab-only]').forEach((item) => { item.hidden = !status.lab; });
    if (!status.lab && ['#recovery', '#benchmark'].includes(window.location.hash)) {
      window.history.replaceState(null, '', '#overview');
    }
    showView();
  }
}

function renderPull(pull) {
  if (!pull || !changed('pull', pull)) return;
  const [label, tone] = pullStates[pull.state] ?? pullStates.pending;
  badge(find('pull-state'), label, tone);
  updateTime(find('last-success'), pull.last_success);

  const attempt = find('last-attempt');
  const time = document.createElement('time');
  time.dir = 'ltr';
  updateTime(time, pull.last_attempt);
  attempt.replaceChildren(translate('Last attempt '), time);
  if (pull.state === 'failed' && pull.status) {
    const technicalStatus = element('bdi', '', pull.status);
    attempt.append(' · ', technicalStatus);
  }
}

function commitLabels(lab) {
  const labels = new Map();
  for (const fault of lab?.fault_backups ?? []) {
    labels.set(fault.baseline, 'Healthy revision');
    labels.set(fault.commit, 'Outage revision');
  }
  if (lab?.baseline) labels.set(lab.baseline, 'Healthy revision');
  for (const run of lab?.runs ?? []) {
    labels.set(run.restored.commit, 'After recovery');
  }
  return labels;
}

function commitOptions(git, labels) {
  const options = new Map();
  for (const commit of git.commits ?? []) {
    if (typeof commit?.id !== 'string' || !fullCommit.test(commit.id)) continue;
    const storedAt = displayTime(commit.time);
    const label = labels.get(commit.id);
    options.set(commit.id, [short(commit.id), storedAt === dash ? null : storedAt, label && translate(label)].filter(Boolean).join(' · '));
  }
  for (const commit of [git.approved, git.latest]) {
    if (typeof commit === 'string' && fullCommit.test(commit) && !options.has(commit)) {
      options.set(commit, short(commit));
    }
  }
  return options;
}

function renderGit(git, lab) {
  const labels = commitLabels(lab);
  if (!git || !changed('git', [git, [...labels]])) return;
  badge(find('git-state'), ...(gitStates[git.state] ?? gitStates.no_backup));
  commitText('approved-commit', git.approved);
  commitText('latest-commit', git.latest);
  updateTime(find('last-config-change'), git.last_change_at);

  const options = commitOptions(git, labels);
  comparison.forEach((select, index) => {
    if (manualSelection[index] && fullCommit.test(select.value) && !options.has(select.value)) {
      options.set(select.value, short(select.value));
    }
  });
  const defaults = [git.approved ?? git.latest, git.latest];
  comparison.forEach((select, index) => {
    const prior = select.value;
    const selected = manualSelection[index] && options.has(prior) ? prior : defaults[index];
    const items = [...options].map(([commit, label]) => {
      const option = element('option', '', label);
      option.value = commit;
      return option;
    });
    select.replaceChildren(...(items.length ? items : [element('option', '', 'Waiting for backups')]));
    if (options.has(selected)) select.value = selected;
    select.disabled = !options.size;
  });
  if (comparison.every((select) => fullCommit.test(select.value))) loadDiff();
}

function diffMessage(value) {
  find('diff-output').replaceChildren(element('p', 'empty-on-dark', value));
}

async function loadDiff(force = false) {
  const [from, to] = comparison.map((select) => select.value);
  if (!online || !fullCommit.test(from) || !fullCommit.test(to)) return;
  const node = status.node;
  const key = `${node}/${from}/${to}`;
  if (!force && requestedDiff === key) return;

  requestedDiff = key;
  const sequence = ++diffSequence;
  text('diff-revisions', `${short(from)} → ${short(to)}`);
  text('diff-summary', 'Loading diff');
  diffMessage('Reading both revisions from Git.');
  try {
    const data = await request(`/api/diff?${new URLSearchParams({ node, from, to })}`);
    if (sequence !== diffSequence) return;
    const lines = Array.isArray(data.lines) ? data.lines : [];
    if (!lines.length) {
      text('diff-summary', 'No differences');
      diffMessage('The compared settings are identical.');
      return;
    }

    const code = document.createElement('code');
    const signs = { add: '+ ', remove: '− ', context: '  ' };
    const counts = { add: 0, remove: 0 };
    for (const row of lines) {
      const kind = Object.hasOwn(signs, row.kind) ? row.kind : 'context';
      if (kind !== 'context') counts[kind] += 1;
      const line = element('span', 'diff-line', `${signs[kind]}${row.text ?? ''}`);
      line.dataset.kind = kind;
      code.append(line);
    }
    const container = element('pre', 'diff-lines');
    container.append(code);
    find('diff-output').replaceChildren(container);
    text('diff-summary', `${counts.add} added · ${counts.remove} removed`);
  } catch (error) {
    if (sequence !== diffSequence) return;
    text('diff-summary', 'Unable to load diff');
    diffMessage(error.message);
  }
}

function makeCell(row, value, { code = false, direction, heading = false } = {}) {
  const cell = element(heading ? 'th' : 'td');
  if (heading) cell.scope = 'row';
  if (code) {
    const content = element('bdi');
    content.append(element('code', '', value ?? dash));
    cell.append(content);
  } else {
    cell.textContent = value ?? dash;
  }
  if (direction) cell.dir = direction;
  row.append(cell);
  return cell;
}

function reportUrl(run) {
  return `/api/demo-report?${new URLSearchParams({ node: status.node, run, lang: english ? 'en' : 'ar' })}`;
}

function selectComparison(from, to) {
  const pair = [from, to];
  if (!comparison.every((select, index) => [...select.options].some((option) => option.value === pair[index]))) return;

  comparison.forEach((select, index) => {
    select.value = pair[index];
    manualSelection[index] = true;
  });
  controls();
  loadDiff(true);
}

function renderDemoHistory(lab, commits) {
  if (!changed('demo-history', [status.node, lab?.fault_backups, lab?.runs, commits])) return;
  const times = new Map(commits.map(({ id, time }) => [id, time]));
  const versions = new Map((lab?.fault_backups ?? []).map((fault) => [fault.commit, {
    before: fault.baseline, fault: fault.commit,
  }]));
  for (const run of lab?.runs ?? []) {
    versions.set(run.fault.commit, {
      before: run.before.commit, fault: run.fault.commit, restored: run.restored.commit, report: run.id,
    });
  }
  const rows = [...versions.values()].sort((a, b) => (Date.parse(times.get(b.fault)) || 0) - (Date.parse(times.get(a.fault)) || 0))
    .map((version) => {
      const row = document.createElement('tr');
      for (const id of [version.before, version.fault, version.restored]) {
        const cell = makeCell(row, short(id), { code: true });
        if (!id) continue;
        cell.className = 'version-cell';
        cell.title = id;
        const time = document.createElement('time');
        time.dir = 'ltr';
        updateTime(time, times.get(id));
        cell.append(time);
      }
      const cell = makeCell(row, '');
      const actions = element('div', 'version-actions');
      const pairs = [['Compare with outage', version.before, version.fault],
        ['Compare with recovery', version.fault, version.restored]];
      for (const [label, from, to] of pairs) {
        if (!times.has(from) || !times.has(to)) continue;
        const button = element('button', 'text-link', label);
        button.type = 'button';
        button.addEventListener('click', () => {
          selectComparison(from, to);
          find('diff-summary').scrollIntoView({ block: 'nearest' });
        });
        actions.append(button);
      }
      if (version.report) {
        const download = element('a', 'text-link', 'Download result');
        download.href = reportUrl(version.report);
        actions.append(download);
      }
      cell.append(actions);
      return row;
    });
  find('demo-history-rows').replaceChildren(...rows);
  find('demo-history-empty').hidden = Boolean(rows.length);
  find('demo-history-wrap').hidden = !rows.length;
}

function renderLab(lab) {
  if (!lab || !changed('lab', [status.node, lab])) return;
  text('topology-node', status.node);
  find('lab-signature').hidden = !lab.baseline_signed;
  badge(find('lab-state'), ...(labStates[lab.state] ?? labStates.idle));
  commitText('lab-baseline', lab.baseline);
  find('lab-baseline-row').hidden = !lab.baseline;
  if (find('lab-fault-row')) {
    const timeFor = (id) => status.git.commits.find((commit) => commit.id === id)?.time;
    updateTime(find('lab-baseline-time'), timeFor(lab.baseline));
    commitText('lab-fault', lab.fault_commit);
    updateTime(find('lab-fault-time'), timeFor(lab.fault_commit));
    find('lab-fault-row').hidden = !lab.fault_commit;
    text('lab-compare', lab.baseline && lab.fault_commit ? 'Compare healthy and outage revisions' : 'Review the Git diff');
  }
  text('restore-command', lab.restore_command);
  find('restore-preview').hidden = !lab.restore_command;
  const lastRun = lab.runs?.at(-1);
  const download = find('lab-download');
  download.hidden = !lastRun;
  if (lastRun) download.href = reportUrl(lastRun.id);

  const checks = Array.isArray(lab.checks) ? lab.checks : [];
  const rows = checks.map((check) => {
    const row = document.createElement('tr');
    makeCell(row, checkLabels[check.label] ?? check.label, { heading: true });
    const ratio = Number.isFinite(check.received) && Number.isFinite(check.sent) ? `${check.received} / ${check.sent}` : dash;
    makeCell(row, ratio, { code: true });
    makeCell(row, formatSeconds(check.seconds, 3));
    const commit = makeCell(row, short(check.commit), { code: true });
    if (check.commit) commit.title = check.commit;
    return row;
  });
  find('lab-checks').replaceChildren(...rows);
  find('lab-empty').hidden = Boolean(rows.length);
  find('lab-table-wrap').hidden = !rows.length;
}

function renderInterfaces(snapshot) {
  if (!changed('interfaces', snapshot)) return;
  find('interface-time-row').hidden = !snapshot?.captured_at;
  updateTime(find('interface-time'), snapshot?.captured_at);
  const data = Array.isArray(snapshot?.interfaces) ? snapshot.interfaces : [];
  const rows = data.map((item) => {
    const row = document.createElement('tr');
    makeCell(row, item.name, { code: true, heading: true });
    for (const key of ['state', 'link']) {
      const cell = document.createElement('td');
      const label = element('span', 'badge');
      badge(label, ...(portStates[item[key]] ?? portStates.unknown));
      cell.append(label);
      row.append(cell);
    }
    return row;
  });
  find('interface-rows').replaceChildren(...rows);
  find('interfaces-empty').hidden = Boolean(rows.length);
  find('interface-table-wrap').hidden = !rows.length;
  renderIncidents(snapshot?.incidents ?? []);
}

function renderIncidents(incidents) {
  if (!changed('incidents', incidents)) return;
  const sorted = [...incidents].sort((a, b) => Number(Boolean(a.recovered_at)) - Number(Boolean(b.recovered_at)) ||
    Date.parse(b.detected_at) - Date.parse(a.detected_at));
  const rows = sorted.map((incident) => {
    const row = document.createElement('tr');
    makeCell(row, incident.interface, { code: true, heading: true });
    const cell = makeCell(row, '');
    const state = element('span', 'badge');
    if (incident.recovered_at) badge(state, 'Link recovered', 'success');
    else if (incident.state_at_detection === 'admin-down') badge(state, 'Administratively down when observed', 'warning');
    else badge(state, 'Outage observed', 'danger');
    cell.append(state);
    for (const timestamp of [incident.detected_at, incident.recovered_at]) {
      const time = document.createElement('time');
      time.dir = 'ltr';
      updateTime(time, timestamp);
      makeCell(row, '').append(time);
    }
    makeCell(row, formatSeconds(incident.duration_seconds, 3));
    return row;
  });
  find('incident-rows').replaceChildren(...rows);
  find('incidents-empty').hidden = Boolean(rows.length);
  find('incidents-wrap').hidden = !rows.length;
}

function renderBenchmark(current, reference) {
  const selector = find('bench-source');
  const running = current?.kind === 'running';
  const hasBoth = Boolean(reference && current && current.kind !== 'documented');
  if (running && !benchmarkWasRunning) selector.value = 'current';
  benchmarkWasRunning = running;
  find('bench-source-control').hidden = !hasBoth;
  const benchmark = hasBoth && selector.value === 'reference' ? reference : current ?? reference;
  if (!changed('benchmark', benchmark)) return;
  const kind = benchmarkKinds[benchmark?.kind];
  find('bench-kind').hidden = !kind;
  if (kind) badge(find('bench-kind'), ...kind);
  find('bench-time-row').hidden = !benchmark?.captured_at;
  updateTime(find('bench-time'), benchmark?.captured_at);
  text('bench-window', Number.isFinite(benchmark?.window_seconds)
    ? `${benchmark.window_seconds}-second window for each benchmark round.`
    : 'Compare Git save time and fetch count for the same change.');
  const data = Array.isArray(benchmark?.rows) ? benchmark.rows : [];
  const rows = data.map((item) => {
    const row = document.createElement('tr');
    makeCell(row, modes[item.mode] ?? item.mode, { heading: true });
    makeCell(row, item.round);
    makeCell(row, formatSeconds(item.saved_seconds));
    makeCell(row, item.pull_count);
    const commit = makeCell(row, short(item.git_commit), { code: true });
    if (item.git_commit) commit.title = item.git_commit;
    return row;
  });
  const means = new Map();
  for (const mode of Object.keys(modes)) {
    const values = data.filter((item) => item.mode === mode && Number.isFinite(item.saved_seconds));
    if (values.length) means.set(mode, values.reduce((total, row) => total + row.saved_seconds, 0) / values.length);
  }
  const maximum = Math.max(0.01, ...means.values());
  const bars = [...means].map(([mode, average]) => {
    const row = element('div', 'chart-row');
    const track = element('span', 'chart-track');
    const bar = element('span', `chart-bar ${mode}`);
    track.setAttribute('aria-hidden', 'true');
    bar.style.width = `${Math.round(Math.max(0, Math.min(1, average / maximum)) * 100)}%`;
    track.append(bar);
    row.append(element('span', '', modes[mode]), track, element('span', 'chart-value', formatSeconds(average)));
    return row;
  });
  find('bench-bars').replaceChildren(...bars);
  find('bench-rows').replaceChildren(...rows);
  if (benchmark?.kind === 'running') text('bench-empty', 'Waiting for the first completed round.');
  else text('bench-empty', 'Run a benchmark to see its results.');
  find('bench-empty').hidden = Boolean(rows.length);
  find('bench-results').hidden = !rows.length;
}

function jobTime(job) {
  const start = displayTime(job.started_at ?? job.queued_at ?? job.requested_at);
  const end = displayTime(job.completed_at);
  const time = element('p', 'job-time');
  if (start !== dash) time.append(translate('Started '), element('bdi', '', start));
  if (end !== dash) time.append(start !== dash ? ' · ' : '', translate('Finished '), element('bdi', '', end));
  return time;
}

function buildJobCard(job, opened) {
  const item = element('li', 'job-card');
  item.dataset.jobId = String(job.id);
  const heading = element('div', 'job-heading');
  const state = element('span', 'badge');
  badge(state, ...(jobStates[job.state] ?? ['Pending', 'neutral']));
  heading.append(element('strong', '', jobLabels[job.action] ?? job.action), state);
  item.append(heading);
  if (job.node) item.append(element('bdi', 'job-summary', job.node));
  const time = jobTime(job);
  if (time.hasChildNodes()) item.append(time);
  const result = job.result;
  const commit = result?.git_commit ?? result?.commit;
  if (typeof commit === 'string' && fullCommit.test(commit)) {
    const info = element('p', 'job-summary', 'Git revision ');
    const code = element('bdi');
    code.append(element('code', '', short(commit)));
    code.title = commit;
    info.append(code);
    item.append(info);
  }
  if (typeof result?.message === 'string') item.append(element('p', 'job-summary', result.message));
  const data = Array.isArray(job.logs) ? job.logs : [];
  if (data.length) {
    const details = element('details');
    details.open = opened;
    const logs = element('ol', 'job-logs');
    for (const entry of data) {
      const line = document.createElement('li');
      if (entry?.time) {
        const timeNode = document.createElement('time');
        timeNode.dir = 'ltr';
        updateTime(timeNode, entry.time);
        line.append(timeNode);
      }
      line.append(document.createTextNode(translate(entry?.message ?? String(entry ?? ''))));
      logs.append(line);
    }
    details.append(element('summary', '', 'Execution details'), logs);
    item.append(details);
  }
  return item;
}

function renderJobs() {
  const entries = status?.jobs;
  if (Array.isArray(entries)) {
    for (const job of [...entries].reverse()) {
      if (job?.id !== undefined) history.set(job.id, job);
    }
  }
  const current = status?.job;
  if (current?.id !== undefined) history.set(current.id, current);
  while (history.size > 16) history.delete(history.keys().next().value);
  const jobs = [...history.values()].reverse().filter((job) => job.node === status?.node);
  if (current?.id !== undefined) jobs.sort((left, right) => Number(right.id === current.id) - Number(left.id === current.id));
  if (!changed('jobs', [status?.node, jobs])) return;
  const container = find('job-history');
  const existing = new Map([...container.children].map((item) => [item.dataset.jobId, item]));
  const domRows = jobs.map((job) => {
    const currentRow = existing.get(String(job.id));
    if (!changed(`job-${job.id}`, job) && currentRow) return currentRow;
    const open = currentRow?.querySelector('details')?.open ?? ['queued', 'running'].includes(job.state);
    return buildJobCard(job, open);
  });
  container.replaceChildren(...domRows);
  container.hidden = !jobs.length;
  find('activity-notice').hidden = Boolean(jobs.length);
  text('activity-notice', status?.node
    ? `No dashboard operations for ${status.node} yet.`
    : 'Waiting for router data.');
}

const signatureStates = {
  verified: ['Signature verified', 'success'],
  unsigned: ['Legacy unsigned approval', 'warning'],
  invalid: ['Invalid signature', 'danger'],
  missing: ['No approved revision', 'neutral'],
};
const guardedStates = {
  running: ['Test in progress', 'info'],
  failed: ['Test failed', 'danger'],
  confirm: ['Change confirmed after verification', 'success'],
  rollback: ['Configuration rolled back automatically', 'success'],
};
const timelineLabels = {
  guarded_started: ['Guarded change started', 'info'],
  syslog_received: ['Syslog event received', 'info'],
  protected_git: ['Temporary change backed up in Git', 'info'],
  protected_confirmed: ['Connectivity verified and change confirmed', 'success'],
  protected_recovered: ['First ping reply after automatic rollback', 'success'],
  protected_complete: ['Test connectivity verified and revision saved', 'success'],
  policy_failed: ['Test route missing', 'danger'],
  client_check: ['Test client ping check', 'info'],
  config_changed: ['Configuration change time', 'info'],
  git_snapshot: ['Configuration backed up in Git', 'info'],
  pull_success: ['Configuration fetch completed', 'success'],
  pull_fail: ['Configuration fetch failed', 'danger'],
  link_down: ['Link outage observed', 'danger'],
  link_up: ['Link recovery observed', 'success'],
};

function renderAssurance() {
  const { approval, audit, lab, node } = status;
  if (changed('assurance', [node, approval, audit, lab?.guarded_runs, lab?.state])) {
    const trust = approval ?? {};
    badge(find('approval-state'), ...(signatureStates[trust.state] ?? signatureStates.missing));
    commitText('signature-commit', trust.commit);
    updateTime(find('signature-time'), trust.issued_at);
    text('signature-fingerprint', trust.fingerprint);
    find('signature-fingerprint').hidden = !trust.fingerprint;
    const proof = find('approval-proof');
    proof.hidden = trust.state !== 'verified';
    proof.href = `/api/approval-proof?${new URLSearchParams({ node })}`;

    const rules = (audit ?? []).map((rule) => {
      const item = element('li');
      const detail = element('div');
      const label = rule.rule === 'ssh_enabled' ? 'SSH service configured' : 'Test route present';
      detail.append(element('strong', '', label));
      if (rule.evidence) {
        const code = element('code', '', rule.evidence);
        code.dir = 'ltr';
        detail.append(code);
      }
      if (rule.outcome === 'fail' && rule.rule === 'required_route' && lab?.baseline && rule.commit) {
        const comparisonLink = element('a', 'text-link', 'Compare with healthy revision');
        comparisonLink.href = '#git';
        comparisonLink.addEventListener('click', () => selectComparison(lab.baseline, rule.commit));
        detail.append(comparisonLink);
      }
      const indicator = element('span', 'badge');
      if (rule.outcome === 'pass') badge(indicator, 'Pass', 'success');
      else if (rule.outcome === 'inactive') badge(indicator, 'Recovery demo inactive', 'neutral');
      else badge(indicator, rule.rule === 'required_route' ? 'Test route missing' : 'SSH service missing', 'danger');
      item.append(detail, indicator);
      return item;
    });
    find('audit-rules').replaceChildren(...rules);
    find('audit-empty').hidden = Boolean(rules.length);

    const last = lab?.guarded_runs?.at(-1);
    const result = last?.state === 'success' ? last.scenario : last?.state;
    badge(find('guarded-state'), ...(guardedStates[result] ?? ['No run yet', 'neutral']));
    if (last?.state === 'running') text('guarded-hint', 'Follow the connectivity checks and outcome in the timeline.');
    else if (last && last.state === 'success' && Number.isFinite(last.seconds)) {
      text('guarded-hint', `Time to first reply after rollback · ${formatSeconds(last.seconds, 3)}`);
    } else if (['healthy', 'restored'].includes(lab?.state)) {
      text('guarded-hint', 'The test route is ready for confirmation or rollback testing.');
    } else text('guarded-hint', 'Prepare the test route before starting.');
  }
  renderTimeline();
}

function renderTimeline() {
  const filter = find('timeline-filter').value;
  const guarded = (status.lab?.guarded_runs ?? []).flatMap((run) => run.events.map((event) => ({
    ...event, category: 'guarded',
  })));
  const git = status.git.commits.slice(0, 16).map((commit) => ({
    time: commit.time, kind: 'git_snapshot', category: 'backup', commit: commit.id,
  }));
  const pulls = status.pull.attempts ?? [];
  const backups = pulls.filter((pull, index) => pull.failed || index >= pulls.length - 5).map((pull) => ({
    time: pull.time, kind: pull.failed ? 'pull_fail' : 'pull_success', category: 'backup',
  }));
  const interfaces = (status.interfaces?.incidents ?? []).flatMap((incident) => [
    { time: incident.detected_at, kind: 'link_down', detail: incident.interface, category: 'link' },
    { time: incident.recovered_at, kind: 'link_up', detail: incident.interface, category: 'link' },
  ]);
  const syslog = (status.benchmark?.rows ?? []).flatMap((row) => [
    { time: row.changed_at, kind: 'config_changed', category: 'link' },
    { time: row.syslog_received_at, kind: 'syslog_received', category: 'link' },
  ]);
  const manualChecks = (status.lab?.checks ?? []).map((check) => ({
    time: check.observed_at, kind: 'client_check', check, category: 'link',
  }));
  const events = [...guarded, ...git, ...backups, ...interfaces, ...syslog, ...manualChecks]
    .filter((event) => event.time && (filter === 'all' || event.category === filter ||
      (filter === 'link' && event.kind === 'syslog_received')))
    .sort((a, b) => Date.parse(b.time) - Date.parse(a.time))
    .slice(0, 35);
  if (!changed('timeline', [status.node, filter, events])) return;

  const items = events.map((event) => {
    const item = element('li');
    const [label, tone] = timelineLabels[event.kind] ?? [event.kind, 'neutral'];
    item.dataset.tone = event.kind === 'client_check' && event.check?.received === 0 ? 'danger' : tone;
    const time = element('time');
    time.dir = 'ltr';
    updateTime(time, event.time, timelineDateFormat);
    const line = element('p');
    line.append(element('strong', '', label));
    if (event.check) line.append(element('bdi', 'event-detail', `${event.check.received}/${event.check.sent} Ping`));
    if (event.detail) line.append(element('bdi', 'event-detail', event.detail));
    if (event.commit) line.append(element('code', 'event-detail', short(event.commit)));
    item.append(time, line);
    return item;
  });
  find('timeline-events').replaceChildren(...items);
  find('timeline-empty').hidden = Boolean(items.length);
}

const failoverStates = {
  idle: ['No run yet', 'neutral'],
  checking: ['Checking prerequisites', 'info'],
  preparing: ['Preparing the test service', 'info'],
  switching: ['Measuring service handover', 'info'],
  cleaning: ['Cleaning lab resources', 'info'],
  success: ['Standby test succeeded', 'success'],
  failed: ['Test failed', 'danger'],
  cleanup_required: ['Lab cleanup required', 'warning'],
};
const failoverLabels = { git: 'Git recovery', vrrp: 'Automatic VRRP failover' };
const failoverEvents = {
  primary_ready: ['The primary router is serving requests', 'success'],
  standby_ready: ['The second router is in VRRP BACKUP state', 'info'],
  fault_started: ['Started the primary service fault', 'warning'],
  applying_git: ['Applying the Git service configuration on the standby', 'info'],
  http_unavailable: ['HTTP service outage observed', 'danger'],
  backup_serving: ['The standby router is serving requests', 'success'],
  failover_cleaned: ['Both routers match their original Git revisions after cleanup', 'success'],
};

function renderFailover(data) {
  if (!data || !changed('failover', data)) return;

  badge(find('failover-state'), ...(failoverStates[data.state] ?? failoverStates.idle));
  text('failover-primary', data.primary);
  text('failover-backup', data.backup);
  text('failover-endpoint', data.endpoint);
  if (!data.available) text('failover-hint', 'The standby test requires both VyOS routers in the lab inventory.');
  else if (data.cleanup_available && !activeJob()) text('failover-hint', 'Clean up the previous standby lab first.');
  else if (!data.pair_idle) text('failover-hint', 'Clean up recovery demos on both routers before starting the standby test.');
  else text('failover-hint', 'The test uses one service address and checks that both routers are restored after cleanup.');

  const rows = Object.entries(data.results).map(([mode, result]) => {
    const row = element('tr');
    makeCell(row, failoverLabels[mode] ?? mode, { heading: true });
    makeCell(row, formatSeconds(result.handover_seconds, 3));
    makeCell(row, result.observed_outage ? formatSeconds(result.outage_seconds, 3) : 'No outage sampled');
    const commits = makeCell(row);
    const refs = element('bdi', 'revision-pair', `${short(result.baseline)} → ${short(result.recovered_commit)}`);
    refs.title = [result.baseline, result.recovered_commit].filter(Boolean).join(' → ');
    commits.replaceChildren(refs);
    const proof = element('a', 'text-link', 'Download evidence');
    proof.href = `/api/failover-report?${new URLSearchParams({ mode })}`;
    makeCell(row, '').append(proof);
    return row;
  });
  find('failover-results').replaceChildren(...rows);
  find('failover-table').hidden = !rows.length;
  find('failover-measurement').hidden = !rows.length;
  find('failover-empty').hidden = Boolean(rows.length);

  const events = [...data.events].sort((a, b) => Date.parse(b.time) - Date.parse(a.time)).map((event) => {
    const item = element('li');
    const [label, tone] = failoverEvents[event.kind] ?? [event.kind, 'neutral'];
    const time = element('time');
    time.dir = 'ltr';
    updateTime(time, event.time, timelineDateFormat);
    item.dataset.tone = tone;
    const line = element('p');
    line.append(element('strong', '', label));
    if (event.commit) line.append(element('code', 'event-detail', short(event.commit)));
    item.append(time, line);
    return item;
  });
  find('failover-events').replaceChildren(...events);
  find('failover-event-panel').hidden = !events.length;
}

function renderStatus() {
  badge(find('connection'), 'Dashboard connected', 'success');
  renderDevices();
  renderPull(status.pull);
  renderGit(status.git, status.lab);
  renderLab(status.lab);
  renderDemoHistory(status.lab, status.git.commits);
  renderInterfaces(status.interfaces);
  find('interfaces-stale').hidden = !status.interfaces || status.pull.state !== 'failed';
  renderBenchmark(status.benchmark, status.benchmark_reference);
  renderAssurance();
  renderFailover(status.failover);
  renderJobs();
  const operation = find('current-operation');
  if (operation) {
    const job = activeJob() ? status.job : status.jobs?.find((entry) => entry.node === status.node);
    const selected = job?.node === status.node;
    operation.hidden = !job;
    if (job && changed('operation-link', [job.action, job.state, job.node, selected])) {
      const label = jobLabels[job.action] ?? 'Lab operation';
      if (selected) operation.href = '#activity';
      else operation.removeAttribute('href');
      text('operation-name', selected ? label : `${translate(label)} · ${job.node}`);
      badge(find('operation-state'), ...(jobStates[job.state] ?? ['Waiting for result', 'neutral']));
    }
  }
  controls();
}

let readingStatus = false;
async function refresh() {
  if (readingStatus) return;
  readingStatus = true;
  const requestedNode = selectedNode;
  try {
    const wasOnline = online;
    const query = requestedNode ? `?${new URLSearchParams({ node: requestedNode })}` : '';
    const incoming = await request(`/api/status${query}`);
    if (requestedNode !== selectedNode) return;

    status = incoming;
    selectedNode = incoming.node;
    online = true;
    if (pending && (String(status.job?.id) === String(pending.id) ||
        status.jobs?.some((job) => String(job.id) === String(pending.id)))) pending = null;
    if (pending && Date.now() - pending.sentAt > 12000 && !activeJob()) {
      showNotice('The request was not confirmed. Check Activity before retrying.');
      pending = null;
    }
    renderStatus();
    if (!wasOnline && requestedDiff) loadDiff(true);
  } catch (error) {
    if (requestedNode !== selectedNode) return;
    if (requestedNode && error.status === 422) {
      status = null;
      selectedNode = '';
      return;
    }
    online = false;
    badge(find('connection'), 'Dashboard connection interrupted', 'danger');
    controls();
  } finally {
    readingStatus = false;
    if (!status && requestedNode !== selectedNode) refresh();
  }
}

async function submitAction(payload) {
  const button = actionButtons.find((item) => item.dataset.action === payload.action);
  if (!button || button.disabled) return;
  showNotice('');
  submitting = true;
  controls();
  try {
    const accepted = await request('/api/actions', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ ...payload, node: status.node }),
    });
    if (accepted.id === null || accepted.id === undefined) throw new Error('The request was not confirmed.');
    pending = { id: accepted.id, sentAt: Date.now() };
    history.set(accepted.id, { id: accepted.id, action: payload.action, node: status.node, state: 'queued', logs: [] });
    renderJobs();
  } catch (error) {
    showNotice(error.message);
    find('notice').scrollIntoView({ block: 'nearest' });
  } finally {
    submitting = false;
    controls();
    refresh();
  }
}

function ask(payload, description, preview = '') {
  const dialog = find('confirmation');
  pendingDialog = payload;
  text('confirmation-title', jobLabels[payload.action]);
  text('confirmation-text', description);
  text('confirmation-command', preview);
  find('confirmation-command').hidden = !preview;
  dialog.returnValue = 'cancel';
  dialog.showModal();
  controls();
}

find('confirmation').addEventListener('close', () => {
  const payload = pendingDialog;
  pendingDialog = null;
  controls();
  if (payload && find('confirmation').returnValue === 'confirm') submitAction(payload);
});

const confirmations = {
  approve: () => ask({ action: 'approve', commit: comparison[1].value }, 'The dashboard will sign this revision and approve it as the comparison baseline.', comparison[1].value),
  lab_fault: () => ask({ action: 'lab_fault', confirm: true }, 'The test route will be removed temporarily on the selected router.'),
  lab_restore: () => ask({ action: 'lab_restore', confirm: true }, 'The saved restore command will be applied and connectivity will be verified.', status.lab.restore_command),
  lab_cleanup: () => ask({ action: 'lab_cleanup', confirm: true }, 'The demo’s temporary network resources will be removed.'),
  lab_guarded_confirm: () => ask({ action: 'lab_guarded_confirm', confirm: true }, 'The demo changes the test route description and confirms it after a successful ping check.'),
  lab_guarded_rollback: () => ask({ action: 'lab_guarded_rollback', confirm: true }, 'The test route will go down temporarily. VyOS rolls back the change after one minute.'),
  failover_git: () => ask({ action: 'failover_git', confirm: true }, 'The demo stops the primary test service and restores its Git configuration on the standby.'),
  failover_vrrp: () => ask({ action: 'failover_vrrp', confirm: true }, 'The demo disables the primary lab VRRP group and measures automatic handover to the standby.'),
  failover_cleanup: () => ask({ action: 'failover_cleanup', confirm: true }, 'Temporary standby test resources will be removed.'),
  benchmark: () => {
    const rounds = Number(find('bench-rounds').value);
    ask({ action: 'benchmark', rounds, confirm: true }, 'The benchmark temporarily changes the interface description and restores it afterwards. It takes a few minutes.');
  },
};

actionButtons.forEach((button) => button.addEventListener('click', () => {
  const action = button.dataset.action;
  if (Object.hasOwn(confirmations, action)) confirmations[action]();
  else submitAction({ action });
}));

find('compare-form').addEventListener('submit', (event) => {
  event.preventDefault();
  loadDiff(true);
});

comparison.forEach((select, index) => select.addEventListener('change', () => {
  manualSelection[index] = true;
  controls();
  loadDiff();
}));

find('bench-source').addEventListener('change', () => renderBenchmark(status?.benchmark, status?.benchmark_reference));
find('timeline-filter').addEventListener('change', () => { if (status) renderTimeline(); });
find('language-switch').addEventListener('click', (event) => {
  if (event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) return;

  event.preventDefault();
  const params = new URLSearchParams({ lang: english ? 'ar' : 'en' });
  if (selectedNode) params.set('node', selectedNode);
  window.location.assign(`/?${params}${window.location.hash}`);
});
deviceSelector.addEventListener('change', () => {
  selectedNode = deviceSelector.value;
  status = null;
  online = false;
  diffSequence += 1;
  requestedDiff = '';
  manualSelection.fill(false);
  comparison.forEach((select) => {
    select.replaceChildren(element('option', '', 'Waiting for backups'));
    select.disabled = true;
  });
  text('diff-revisions', dash);
  text('diff-summary', 'Waiting for backups');
  diffMessage('The diff appears here once backups are loaded.');
  rendered.delete('git');
  showNotice('');
  controls();
  refresh();
});
find('lab-compare')?.addEventListener('click', (event) => {
  if (event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) return;

  selectComparison(status?.lab?.baseline, status?.lab?.fault_commit);
});

document.querySelectorAll('a[href^="#"]').forEach((link) => {
  if (!views.some((view) => link.hash === `#${view.id}`)) return;

  link.addEventListener('click', (event) => {
    if (!link.hash || event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) return;

    event.preventDefault();
    if (window.location.hash !== link.hash) window.history.pushState(null, '', link.hash);
    const view = showView();
    if (!viewLinks.includes(link)) {
      view.tabIndex = -1;
      view.focus({ preventScroll: true });
    }
    window.scrollTo(0, 0);
  });
});
window.addEventListener('hashchange', showView);
showView();

refresh();
window.setInterval(refresh, 2300);
