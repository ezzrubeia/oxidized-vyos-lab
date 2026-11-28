require 'open3'

class GitBackups
  COMMIT_ID = /\A[0-9a-f]{40}\z/i
  HISTORY_LIMIT = 60
  COMMIT_FORMAT = '%H%x1f%cI%x1f%s'.freeze
  COMMIT_HISTORY = /^#[ \t]*(?:#[ \t]*)?Last commits:[ \t]*\r?\n(?:^#[^\r\n]*(?:\r?\n|\z)){0,4}/
  SENSITIVE_FIELD = /\b(?:password|passphrase|secret|community|token|private[- ]key|preshared[- ]key|authentication)\b/i

  def initialize(root, node)
    @repo = File.join(root, 'configs.git')
    @node = node
    @cache_lock = Mutex.new
    @reference_cache = {}
  end

  def latest
    id = git('log', '-1', '--format=%H', 'HEAD', '--', @node)&.strip
    id if configuration_at(id)
  end

  def configuration_at(commit)
    return unless commit.is_a?(String) && COMMIT_ID.match?(commit)

    git('cat-file', 'blob', "#{commit}:#{@node}")
  end

  def summary(approved, references: [])
    head = latest
    commits, last_change = history(head)
    actual = configuration_at(head)
    reference = configuration_at(approved)
    state = if actual.nil?
              'no_backup'
            elsif reference.nil?
              'no_baseline'
            elsif comparable_lines(actual) == comparable_lines(reference)
              'match'
            else
              'drift'
            end
    selected = references.dup
    selected << approved if reference
    extra = selected.compact.uniq - commits.map { |commit| commit[:id] }
    { approved: reference ? approved : nil, latest: head, state: state,
      commits: commits + extra.filter_map { |id| commit_details(id) }, last_change_at: last_change }
  end

  def commit_details(id)
    return unless id.is_a?(String) && COMMIT_ID.match?(id)

    @cache_lock.synchronize do
      return @reference_cache[id] if @reference_cache.key?(id)
      return unless configuration_at(id)

      @reference_cache[id] = parse_commit(utf8(git('show', '-s', "--format=#{COMMIT_FORMAT}", "#{id}^{commit}").to_s).chomp)
    end
  end

  def diff(from, to)
    return unless configuration_at(from) && configuration_at(to)

    output = git('diff', '--no-ext-diff', '--no-textconv', '--no-color', '--unified=0',
                 '--ignore-blank-lines', from, to, '--', @node)
    return unless output

    lines = utf8(output).lines(chomp: true).filter_map do |line|
      next unless line.start_with?('+set ', '-set ')

      text = line[1..]
      { kind: line.start_with?('+') ? 'add' : 'remove',
        text: SENSITIVE_FIELD.match?(text) ? 'Sensitive configuration line hidden' : text }
    end
    { from: from, to: to, lines: lines }
  end

  private

  def history(head)
    return [[], nil] unless head

    @cache_lock.synchronize do
      return @history if @cached_head == head

      output = git('log', '-n', HISTORY_LIMIT.to_s, "--format=#{COMMIT_FORMAT}", head, '--', @node)
      commits = utf8(output.to_s).lines(chomp: true).filter_map do |line|
        parse_commit(line)
      end
      last_change = commits.each_cons(2).find do |newer, older|
        comparable_lines(configuration_at(newer[:id])) != comparable_lines(configuration_at(older[:id]))
      end
      last_changed_at = last_change&.first&.fetch(:time)
      last_changed_at ||= commits.last[:time] if commits.any? && commits.size < HISTORY_LIMIT
      @cached_head = head
      @history = [commits, last_changed_at]
    end
  end

  def parse_commit(line)
    id, time, subject = line.split("\x1f", 3)
    { id: id, time: time, subject: subject.to_s } if COMMIT_ID.match?(id)
  end

  def comparable_lines(configuration)
    configuration.to_s.gsub(COMMIT_HISTORY, '').lines(chomp: true).reject do |line|
      /\A[ \t]*\z/.match?(line)
    end
  end

  def git(*args)
    output, _, status = Open3.capture3('git', "--git-dir=#{@repo}", *args, binmode: true)
    output if status.success?
  end

  def utf8(output)
    output.dup.force_encoding(Encoding::UTF_8).scrub
  end
end
