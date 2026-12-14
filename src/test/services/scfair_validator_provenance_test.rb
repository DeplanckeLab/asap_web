# frozen_string_literal: true

require 'tmpdir'
require 'minitest/mock'
require_relative 'test_base_without_fixtures'

# Release review E2: a report names the rules file and the asap_web commit that produced it, linked on GitHub.
class ScfairValidatorProvenanceTest < TestBaseWithoutFixtures
  teardown { Scfair::ValidatorProvenance.reset! }

  test 'the provenance names the rules file and the commit, not a SHA-256 of the rules' do
    provenance = Scfair::ValidatorProvenance.call(Scfair::Rules.for.rules_path)

    assert_equal %i[rules_file validator_commit], provenance.keys
    assert_equal 'config/scfair/7.1.0/rules.yaml', provenance[:rules_file]
  end

  test 'GitHub links to the commit and to the rules file in it; nothing for a malformed value' do
    commit = '0123456789abcdef0123456789abcdef01234567'
    assert_equal 'https://github.com/DeplanckeLab/asap_web/commit/0123456789abcdef0123456789abcdef01234567',
                 Scfair::ValidatorProvenance.commit_url(commit)
    assert_equal 'https://github.com/DeplanckeLab/asap_web/blob/0123456789abcdef0123456789abcdef01234567/src/config/scfair/7.1.0/rules.yaml',
                 Scfair::ValidatorProvenance.rules_file_url(commit, 'config/scfair/7.1.0/rules.yaml')
    assert_nil Scfair::ValidatorProvenance.commit_url('main; x')
    assert_nil Scfair::ValidatorProvenance.rules_file_url(nil, 'config/scfair/7.1.0/rules.yaml')
    assert_nil Scfair::ValidatorProvenance.rules_file_url(commit, '../../etc/passwd')
    assert_nil Scfair::ValidatorProvenance.rules_file_url(commit, '/srv/x/rules.yaml')
  end

  test 'the commit comes from ASAP_GIT_COMMIT first, and a malformed value is ignored' do
    commit = '0123456789abcdef0123456789abcdef01234567'
    with_env(Scfair::ValidatorProvenance::COMMIT_ENV => commit) do
      Scfair::ValidatorProvenance.reset!
      assert_equal commit, Scfair::ValidatorProvenance.validator_commit
    end
    with_env(Scfair::ValidatorProvenance::COMMIT_ENV => 'not a commit; rm -rf') do
      Scfair::ValidatorProvenance.reset!
      refute_equal 'not a commit; rm -rf', Scfair::ValidatorProvenance.validator_commit
    end
  end

  test 'a branch ref is resolved from refs or packed-refs without running git' do
    Dir.mktmpdir do |dir|
      git = File.join(dir, '.git')
      FileUtils.mkdir_p(File.join(git, 'refs', 'heads'))
      File.write(File.join(git, 'HEAD'), "ref: refs/heads/main\n")
      File.write(File.join(git, 'packed-refs'), "# pack-refs with: peeled\nabcdef0123456789abcdef0123456789abcdef01 refs/heads/main\n")
      Rails.stub(:root, Pathname.new(File.join(dir, 'src'))) do
        assert_equal 'abcdef0123456789abcdef0123456789abcdef01', Scfair::ValidatorProvenance.commit_from_git_dir
        File.write(File.join(git, 'refs', 'heads', 'main'), "1111111111111111111111111111111111111111\n")
        assert_equal '1111111111111111111111111111111111111111', Scfair::ValidatorProvenance.commit_from_git_dir
      end
    end
  end

  test 'the project pipeline keeps the provenance of the file-check result' do
    core = { valid: true, errors: [], warnings: [], info: [], valid_checks: [], schema_version: '7.1.0+scfair1.0',
             rules_file: 'config/scfair/7.1.0/rules.yaml', validator_commit: 'ab' * 20 }
    result = CompliancePipeline.wrap_file_check_result(core)

    assert_equal 'ab' * 20, result.provenance[:validator_commit]
    assert_equal 'config/scfair/7.1.0/rules.yaml', result.provenance[:rules_file]
  end

  test 'the report links rules.yaml and the commit on GitHub, and shows nothing for older reports' do
    commit = '0123456789abcdef0123456789abcdef01234567'
    html = ApplicationController.render(
      partial: 'compliance/validator_provenance',
      locals: { result: { rules_file: 'config/scfair/7.1.0/rules.yaml', validator_commit: commit } }
    )
    assert_includes html, "href=\"https://github.com/DeplanckeLab/asap_web/blob/#{commit}/src/config/scfair/7.1.0/rules.yaml\""
    assert_includes html, "href=\"https://github.com/DeplanckeLab/asap_web/commit/#{commit}\""
    assert_includes html, '>rules.yaml</a>'
    assert_includes html, 'asap_web 0123456789'
    refute_includes html, 'sha256'

    # A report recorded with rules_sha256 links the rules too when it has a commit, and still shows its SHA-256 otherwise.
    linked = ApplicationController.render(partial: 'compliance/validator_provenance',
                                          locals: { result: { 'rules_sha256' => 'ab' * 32, 'validator_commit' => commit } })
    assert_includes linked, '>rules.yaml</a>'
    sha_only = ApplicationController.render(partial: 'compliance/validator_provenance',
                                            locals: { result: { 'rules_sha256' => 'ab' * 32 } })
    assert_includes sha_only, 'rules.yaml sha256 abababababab'

    old = ApplicationController.render(partial: 'compliance/validator_provenance', locals: { result: { 'valid' => true } })
    assert_empty old.strip
  end

  private

  def with_env(overrides)
    previous = overrides.keys.to_h { |key| [key, ENV.fetch(key, nil)] }
    overrides.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    yield
  ensure
    previous.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end
end
