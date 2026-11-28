require 'oxidized/model/vyos'
require 'net/ssh'
require 'timeout'
require_relative 'vyos_interface_state'

class Vyos < Oxidized::Model
  post do
    collect_interface_state
    nil
  end

  private

  def collect_interface_state
    interfaces = VyosInterfaceState.parse(cmd('show interfaces | no-more'))
    if interfaces.empty?
      logger.warn "No interface state collected for #{node.name}"
      return
    end

    VyosInterfaceState.write(node.name, interfaces, root: Oxidized::Config::ROOT)
  rescue Timeout::Error, IOError, SystemCallError, Net::SSH::Exception => error
    logger.warn "Interface state unavailable for #{node.name} (#{error.class})"
  end
end
