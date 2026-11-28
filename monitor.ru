require_relative 'dashboard/server'

run Dashboard.new(ENV['APPROVED_CONFIG_COMMIT'])
