require 'fileutils'
require 'json'
require 'tempfile'
require 'time'

module PullStatus
  ROOT = '/home/oxidized/.config/oxidized'.freeze

  def self.path(node, root)
    raise ArgumentError, 'Invalid node name' unless /\A[\w.@-]+\z/.match?(node)

    File.join(root, 'dashboard-status', "#{node}.json")
  end

  def self.read(node, root: ROOT)
    JSON.parse(File.read(path(node, root)))
  rescue Errno::ENOENT
    {}
  end

  def self.record(node, event, job_status, root: ROOT)
    state = read(node, root: root)
    timestamp = Time.now.utc.iso8601(6)
    state['last_attempt'] = timestamp
    state['status'] = job_status
    state['failed'] = event == 'node_fail'
    state['last_success'] = timestamp if event == 'node_success'
    history = state.fetch('attempts', [])
    state['attempts'] = (history + [{ time: timestamp, failed: state['failed'] }]).last(40)

    write_atomically(path(node, root), JSON.generate(state))
  end

  def self.write_atomically(destination, content)
    directory = File.dirname(destination)
    FileUtils.mkdir_p(directory)
    Tempfile.create('pull-status', directory) do |file|
      file.write(content)
      file.close
      File.rename(file.path, destination)
    end
  end
end

if $PROGRAM_NAME == __FILE__
  PullStatus.record(ENV.fetch('OX_NODE_NAME'), ENV.fetch('OX_EVENT'), ENV.fetch('OX_JOB_STATUS'))
end
