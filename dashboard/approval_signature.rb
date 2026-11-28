require 'base64'
require 'json'
require 'openssl'
require 'time'
require_relative 'pull_status'

class ApprovalSignature
  PURPOSE = 'oxidized-git-approval-v1'.freeze
  COMMIT = /\A[0-9a-f]{40}\z/

  def initialize(directory)
    @private_path = File.join(directory, 'approval-signing-key.pem')
    @public_path = File.join(directory, 'approval-signing-public.pem')
    @lock = Mutex.new
  end

  def sign(node, commit)
    raise ArgumentError, 'Invalid Git commit' unless COMMIT.match?(commit)

    @lock.synchronize do
      key = signing_key
      record = { 'node' => node, 'commit' => commit, 'issued_at' => Time.now.utc.iso8601(6),
                 'fingerprint' => fingerprint(key) }
      record.merge('signature' => Base64.strict_encode64(key.sign(nil, payload(record))))
    end
  end

  def valid?(record, node, commit)
    return false unless record.is_a?(Hash) && record['node'] == node && record['commit'] == commit &&
                        COMMIT.match?(commit) && record['issued_at'].is_a?(String)

    key = trusted_key
    record['fingerprint'] == fingerprint(key) &&
      key.verify(nil, Base64.strict_decode64(record.fetch('signature')), payload(record))
  rescue Errno::ENOENT, OpenSSL::PKey::PKeyError, TypeError, ArgumentError, KeyError
    false
  end

  def proof(record)
    record.merge('format' => PURPOSE, 'public_key' => File.read(@public_path))
  end

  private

  def signing_key
    unless File.exist?(@private_path)
      raise OpenSSL::PKey::PKeyError, 'Trusted public key exists without its private key' if File.exist?(@public_path)

      generated = OpenSSL::PKey.generate_key('ED25519')
      PullStatus.write_atomically(@private_path, generated.private_to_pem)
    end

    key = OpenSSL::PKey.read(File.read(@private_path))
    PullStatus.write_atomically(@public_path, key.public_to_pem) unless File.exist?(@public_path)
    unless key.public_to_der == trusted_key.public_to_der
      raise OpenSSL::PKey::PKeyError, 'The signing key does not match the trusted public key'
    end

    key
  end

  def trusted_key
    OpenSSL::PKey.read(File.read(@public_path))
  end

  def fingerprint(key)
    "SHA256:#{Base64.strict_encode64(OpenSSL::Digest::SHA256.digest(key.public_to_der)).delete_suffix('=')}"
  end

  def payload(record)
    JSON.generate([PURPOSE, record.fetch('node'), record.fetch('commit'), record.fetch('issued_at')])
  end
end
