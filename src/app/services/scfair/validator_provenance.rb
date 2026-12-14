# frozen_string_literal: true

module Scfair
  # What produced a compliance report, so a result can be traced to the exact rules and code: the
  # asap_web git commit of the running app, which identifies rules.yaml and every validator file
  # (production runs committed code only), and the path of the rules file in that commit.
  # Reports made before Dec 2026 may also hold rules_sha256, which is no longer recorded.
  module ValidatorProvenance
    # Deployments without a .git directory can name the commit in this environment variable
    # or in a REVISION file at the Rails root (one line, the commit hash).
    COMMIT_ENV = 'ASAP_GIT_COMMIT'
    COMMIT_PATTERN = /\A\h{7,64}\z/
    # The repository the commit links to, and where the Rails root (src/) sits in it.
    REPOSITORY_URL = ENV.fetch('ASAP_GIT_REPOSITORY_URL', 'https://github.com/DeplanckeLab/asap_web').chomp('/')
    RAILS_ROOT_IN_REPOSITORY = 'src'
    RULES_FILE_PATTERN = %r{\A[\w.-]+(/[\w.+-]+)*\z}

    module_function

    def call(rules_path)
      {
        rules_file: relative_rules_path(rules_path),
        validator_commit: validator_commit
      }
    end

    # GitHub page of the commit; nil for a missing or malformed commit.
    def commit_url(commit)
      text = commit.to_s.strip
      text.match?(COMMIT_PATTERN) ? "#{REPOSITORY_URL}/commit/#{text}" : nil
    end

    # GitHub page of the rules file (a path relative to the Rails root) in that commit.
    def rules_file_url(commit, rules_file)
      text = commit.to_s.strip
      path = rules_file.to_s.strip
      return nil unless text.match?(COMMIT_PATTERN) && path.match?(RULES_FILE_PATTERN) && !path.split('/').include?('..')

      "#{REPOSITORY_URL}/blob/#{text}/#{RAILS_ROOT_IN_REPOSITORY}/#{path}"
    end

    # The commit of the code this process loaded: read once, at the first report.
    def validator_commit
      return @validator_commit if defined?(@validator_commit)

      @validator_commit = commit_from_env || commit_from_revision_file || commit_from_git_dir
    end

    def reset!
      remove_instance_variable(:@validator_commit) if defined?(@validator_commit)
    end

    def relative_rules_path(path)
      return nil if path.blank?

      Pathname.new(path.to_s).relative_path_from(Rails.root).to_s
    rescue ArgumentError
      path.to_s
    end

    def commit_from_env
      normalize(ENV.fetch(COMMIT_ENV, nil))
    end

    def commit_from_revision_file
      path = Rails.root.join('REVISION')
      File.file?(path) ? normalize(File.read(path, 200)) : nil
    rescue SystemCallError
      nil
    end

    # Reads .git without running git: HEAD is a commit, or a ref resolved in refs/ or packed-refs.
    # Looks in the Rails root and its parents (the repository root holds .git; src/ is the Rails root).
    def commit_from_git_dir
      git_dir = find_git_dir
      return nil unless git_dir

      head = File.read(File.join(git_dir, 'HEAD')).strip
      return normalize(head) unless head.start_with?('ref:')

      ref = head.delete_prefix('ref:').strip
      common_dir = common_git_dir(git_dir)
      [git_dir, common_dir].uniq.each do |dir|
        ref_file = File.join(dir, ref)
        return normalize(File.read(ref_file)) if File.file?(ref_file)
      end
      packed = File.join(common_dir, 'packed-refs')
      return nil unless File.file?(packed)

      line = File.foreach(packed).find { |entry| entry.strip.end_with?(" #{ref}") }
      line ? normalize(line.split.first) : nil
    rescue SystemCallError
      nil
    end

    def find_git_dir
      dir = Rails.root.to_s
      loop do
        candidate = File.join(dir, '.git')
        return candidate if File.directory?(candidate)
        # A worktree or submodule: .git is a file "gitdir: <path>".
        if File.file?(candidate)
          target = File.read(candidate, 4096).to_s[/\Agitdir:\s*(.+)$/, 1]&.strip
          return File.expand_path(target, dir) if target.present?
        end
        parent = File.dirname(dir)
        return nil if parent == dir

        dir = parent
      end
    end

    # A worktree keeps its refs in the main repository (named in its commondir file).
    def common_git_dir(git_dir)
      common = File.join(git_dir, 'commondir')
      return git_dir unless File.file?(common)

      File.expand_path(File.read(common).strip, git_dir)
    end

    def normalize(value)
      text = value.to_s.strip
      text.match?(COMMIT_PATTERN) ? text.downcase : nil
    end
  end
end
