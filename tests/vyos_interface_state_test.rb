require 'fileutils'
require 'minitest/autorun'
require 'tmpdir'

TEST_HOME = Dir.mktmpdir('vyos-model-test')
ENV['OXIDIZED_HOME'] = TEST_HOME
Minitest.after_run { FileUtils.remove_entry(TEST_HOME) }
File.write(File.join(TEST_HOME, 'config'), "---\nvars:\n  remove_secret: true\n")

require 'oxidized'
require_relative '../model/vyos'
Oxidized::Config.load

class VyosInterfaceStateTest < Minitest::Test
  NODE = Struct.new(:name, :ip, :group, :vars, :model)
  INPUT = Struct.new(:interface_table) do
    def cmd(command)
      body = case command
             when 'show version' then 'Version test'
             when 'show system commit | no-more' then '0 fixture commit'
             when 'show configuration commands | no-more'
               "set interfaces ethernet eth0 description 'LAB'"
             when 'show interfaces | no-more' then interface_table
             else raise "Unexpected command #{command.inspect}"
             end
      "#{command}\n#{body}\nvyos@lab:~$ "
    end
  end

  TABLE = <<~TABLE
    Interface    IP Address       MAC                VRF        MTU  S/L    Description
    -----------  ---------------  -----------------  -------  -----  -----  -----------
    eth0         192.0.2.2/24     00:00:00:00:00:01  default   1500  u/u    LAB
    dum5         198.18.79.5/32   00:00:00:00:00:02  default   1500  A/D
                 2001:db8::2/64
    eth1         -                00:00:00:00:00:03  default   1500  D/D
  TABLE

  def test_reads_current_table_and_ignores_address_continuation_lines
    assert_equal [
      { 'name' => 'eth0', 'state' => 'up', 'link' => 'up' },
      { 'name' => 'dum5', 'state' => 'admin-down', 'link' => 'down' },
      { 'name' => 'eth1', 'state' => 'down', 'link' => 'down' }
    ], VyosInterfaceState.parse(TABLE)
  end

  def test_reads_shorter_vyos_table
    table = "Interface        IP Address         S/L  Description\nlo               127.0.0.1/8        u/u\n"
    assert_equal [{ 'name' => 'lo', 'state' => 'up', 'link' => 'up' }], VyosInterfaceState.parse(table)
  end

  def test_interface_state_changes_leave_backup_bytes_unchanged
    model = build_model('fixture-link', TABLE)
    first = model.get.to_cfg
    assert_equal 'admin-down', interface(model, 'dum5').fetch('state')

    model.input.interface_table = TABLE.sub('A/D', 'u/u')
    assert_equal first, model.get.to_cfg
    assert_includes first, "set interfaces ethernet eth0 description 'LAB'"
    refute_includes first, '198.18.79.5/32'
    assert_equal 'up', interface(model, 'dum5').fetch('state')
  end

  def test_unrecognized_output_preserves_previous_snapshot
    model = build_model('fixture-unknown', TABLE)
    original = model.get.to_cfg
    snapshot = read_snapshot(model)

    model.input.interface_table = 'Unknown command'
    assert_equal original, model.get.to_cfg
    assert_equal snapshot, read_snapshot(model)
  end

  def test_link_outage_is_recorded_once_and_closed_only_by_an_up_sample
    router = 'fixture-incidents'
    up = [{ 'name' => 'eth1', 'state' => 'up', 'link' => 'up' }]
    down = [{ 'name' => 'eth1', 'state' => 'down', 'link' => 'down' }]
    write = ->(rows) do
      VyosInterfaceState.write(router, rows, root: TEST_HOME)
      JSON.parse(File.read(File.join(TEST_HOME, 'interface-state', "#{router}.json")))
    end
    assert_empty write.call(up).fetch('incidents')
    outage = write.call(down).fetch('incidents').fetch(0)
    assert_equal 'eth1', outage.fetch('interface')
    assert_equal [outage], write.call(down).fetch('incidents')
    assert_equal [outage], write.call([{ 'name' => 'eth0', 'state' => 'up', 'link' => 'up' }]).fetch('incidents')
    recovered = write.call(up).fetch('incidents').fetch(0)
    assert_equal outage.fetch('detected_at'), recovered.fetch('detected_at')
    assert_operator Time.iso8601(recovered.fetch('recovered_at')), :>=, Time.iso8601(outage.fetch('detected_at'))
    assert_operator recovered.fetch('duration_seconds'), :>=, 0
    assert_equal 2, write.call(down).fetch('incidents').size
  end

  private

  def build_model(name, table)
    model = Vyos.new
    model.node = NODE.new(name, '192.0.2.2', nil, {}, model)
    model.input = INPUT.new(table)
    model
  end

  def read_snapshot(model)
    JSON.parse(File.read(File.join(TEST_HOME, 'interface-state', "#{model.node.name}.json")))
  end

  def interface(model, name)
    read_snapshot(model).fetch('interfaces').find { |row| row['name'] == name }
  end
end
