require 'fileutils'
require 'json'
require 'tempfile'
require 'time'

module VyosInterfaceState
  LABELS = { 'u' => 'up', 'D' => 'down', 'A' => 'admin-down' }.freeze
  INTERFACE_NAME = /\A[A-Za-z0-9_.:@-]+\z/
  NODE_NAME = /\A[A-Za-z0-9_.@-]+\z/
  STATUS = /\A([uDA])\/([uD])\z/
  RECOVERED_LIMIT = 100

  def self.parse(output)
    return [] unless output.is_a?(String)

    lines = output.lines
    header = lines.index { |line| line.match?(/\A\s*Interface\s+IP\s+Address\s/) }
    return [] unless header

    columns = lines[header].split
    status_column = columns.index('S/L')
    return [] unless status_column

    # The heading "IP Address" occupies one column in each data row.
    lines.drop(header + 1).filter_map do |line|
      fields = line.split
      name = fields.first
      status = STATUS.match(fields[status_column - 1].to_s)
      next unless INTERFACE_NAME.match?(name) && status

      { 'name' => name, 'state' => LABELS.fetch(status[1]), 'link' => LABELS.fetch(status[2]) }
    end
  end

  def self.write(node_name, interfaces, root:)
    raise ArgumentError, 'Invalid interface snapshot node name' unless NODE_NAME.match?(node_name)

    directory = File.join(root, 'interface-state')
    FileUtils.mkdir_p(directory, mode: 0o750)
    destination = File.join(directory, "#{node_name}.json")
    previous = read_snapshot(destination)
    captured_at = Time.now.utc
    incidents = update_incidents(previous, interfaces, captured_at)
    snapshot = { captured_at: captured_at.iso8601(6), interfaces: interfaces, incidents: incidents }
    Tempfile.create('interface-state', directory) do |file|
      file.write(JSON.generate(snapshot))
      file.close
      File.rename(file.path, destination)
    end
  end

  def self.read_snapshot(path)
    JSON.parse(File.read(path))
  rescue Errno::ENOENT, JSON::ParserError
    {}
  end

  def self.update_incidents(previous, interfaces, captured_at)
    prior = previous.fetch('interfaces', []).to_h { |row| [row.fetch('name'), row] }
    incidents = previous.fetch('incidents', [])
    open, recovered = incidents.partition { |entry| entry['recovered_at'].nil? }
    open_by_name = open.to_h { |entry| [entry.fetch('interface'), entry] }
    timestamp = captured_at.iso8601(6)

    interfaces.each do |row|
      name = row.fetch('name')
      incident = open_by_name[name]
      if row.fetch('link') == 'up' && incident
        recovered << incident.merge(
          'recovered_at' => timestamp,
          'duration_seconds' => [captured_at - Time.iso8601(incident.fetch('detected_at')), 0].max.round(3)
        )
        open_by_name.delete(name)
      elsif row.fetch('link') == 'down' && !incident
        prior_row = prior[name]
        carried = prior_row && prior_row.fetch('link') == 'down'
        open_by_name[name] = {
          'interface' => name, 'state_at_detection' => carried ? prior_row.fetch('state') : row.fetch('state'),
          'detected_at' => carried ? previous.fetch('captured_at') : timestamp
        }
      end
    end

    open_by_name.values + recovered.last(RECOVERED_LIMIT)
  end
  private_class_method :read_snapshot, :update_incidents
end
