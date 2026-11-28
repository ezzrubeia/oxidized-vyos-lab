require 'net/ssh'
require 'shellwords'
require 'timeout'

class LabRouter
  NODE = 'vyos-lab'.freeze
  CONFIG_ROOT = '/home/oxidized/.config/oxidized'.freeze
  HOOK_DIRECTORY = '/config/scripts/commit/post-hooks.d'.freeze
  DESCRIPTION = %w[set interfaces ethernet eth0 description].freeze

  def self.read_description(configuration)
    lines = configuration.lines.select { |line| line.start_with?(DESCRIPTION.join(' ') + ' ') }
    raise 'The lab configuration must have one eth0 description' unless lines.one?

    Shellwords.split(lines.first).fetch(DESCRIPTION.length)
  end

  def initialize(node = NODE, root: CONFIG_ROOT)
    line = File.foreach(File.join(root, 'router.db')).find { |record| record.split('|', 2).first == node }
    row = line&.chomp&.split('|', -1)
    raise 'The lab device is absent from router.db' unless row

    _, @address, model, @username, password, port = row
    port = port.to_s.empty? ? 22 : Integer(port, 10)
    raise 'Expected a VyOS lab device and a valid SSH port' unless model == 'vyos' && (1..65_535).cover?(port)

    @options = { port: port, password: password, config: false, timeout: 8,
                 non_interactive: true, auth_methods: %w[password keyboard-interactive],
                 verify_host_key: :always, user_known_hosts_file: ['/home/oxidized/.ssh/known_hosts'] }
  end

  def description
    self.class.read_description(run(vbash('run show configuration commands'), 'Reading VyOS configuration'))
  end

  def set_description(value)
    command = "configure && #{DESCRIPTION.join(' ')} #{Shellwords.escape(value)} && commit && exit"
    run(vbash(command), 'Applying the lab interface description')
  end

  def install_hook(name, sender)
    file = hook_file(name)
    @created_hook_directories = []
    [File.dirname(HOOK_DIRECTORY), HOOK_DIRECTORY].each do |directory|
      command = "if test -d #{directory}; then echo existing; else sudo -n mkdir -- #{directory} && echo created; fi"
      if run(command, 'Preparing the VyOS post-commit hook directory').strip == 'created'
        @created_hook_directories << directory
      end
    end
    script = "set -eC\numask 022\nprintf %s #{Shellwords.escape("#!/bin/bash\n#{sender}\n")} > #{file}\nchmod 755 #{file}"
    run("sudo -n /bin/bash -c #{Shellwords.escape(script)}", 'Installing the temporary VyOS post-commit hook')
  end

  def remove_hook(name)
    run("sudo -n /usr/bin/rm -f -- #{hook_file(name)}", 'Removing the temporary VyOS post-commit hook')
    @created_hook_directories&.reverse_each do |directory|
      run("sudo -n /usr/bin/rmdir --ignore-fail-on-non-empty -- #{directory}", 'Removing the empty lab hook directory')
    end
  end

  def clock_offset
    connect do |ssh|
      5.times.map do
        before = Process.clock_gettime(Process::CLOCK_REALTIME, :nanosecond)
        router = Integer(Timeout.timeout(5) { ssh.exec!('/usr/bin/date +%s%N') }.strip, 10)
        after = Process.clock_gettime(Process::CLOCK_REALTIME, :nanosecond)
        [router - (before + after) / 2, (after - before) / 2]
      end.min_by(&:last)
    end
  end

  def with_forward(local_port)
    ready = Queue.new
    stop = false
    worker = Thread.new do
      connect do |ssh|
        ssh.forward.remote(local_port, '127.0.0.1', 0, '127.0.0.1') { |port| ready << port }
        ssh.loop(0.1) { !stop }
      end
    rescue StandardError => error
      ready << error
    end
    remote_port = Timeout.timeout(15) { ready.pop }
    raise 'The VyOS loopback SSH forwarding request failed' unless remote_port.is_a?(Integer)

    yield remote_port
  ensure
    stop = true
    worker&.join
  end

  def run(command, label)
    output = +''
    status = nil
    Timeout.timeout(35) do
      connect do |ssh|
        ssh.open_channel do |channel|
          channel.exec(command) do |exec, accepted|
            raise "#{label} was rejected by VyOS" unless accepted

            exec.on_data { |_, data| output << data }
            exec.on_request('exit-status') { |_, data| status = data.read_long }
          end
        end
        ssh.loop
      end
    end
    raise "#{label} failed (exit #{status.inspect})" unless status == 0

    output
  end

  private

  def connect(&block)
    Net::SSH.start(@address, @username, **@options, &block)
  end

  def vbash(command)
    script = "source /opt/vyatta/etc/functions/script-template || exit 1\n#{command}"
    "vbash -c #{Shellwords.escape(script)}"
  end

  def hook_file(name)
    raise ArgumentError, 'Invalid lab hook name' unless /\Aoxidized-phase4-[a-f0-9]{32}\z/.match?(name)

    File.join(HOOK_DIRECTORY, name)
  end
end
