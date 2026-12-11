# frozen_string_literal: true

require 'tmpdir'
require 'digest'
require 'minitest/mock'
require_relative 'test_base_without_fixtures'

# Release review E2: a report names the rules file (SHA-256) and the asap_web commit that produced it.
class ScfairValidatorProvenanceTest < TestBaseWithoutFixtures
  teardown { Scfair::ValidatorProvenance.reset! }

  test 'rules_sha256 is the SHA-256 of the rules file in use' do
    path = Scfair::Rules.for.rules_path
    provenance = Scfair::ValidatorProvenance.call(path)

    assert_equal Digest::SHA256.file(path.to_s).hexdigest, provenance[:rules_sha256]
    assert_equal 'config/scfair/7.1.0/rules.yaml', provenance[:rules_file]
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
             rules_file: 'config/scfair/7.1.0/rules.yaml', rules_sha256: 'ab' * 32, validator_commit: nil }
    result = CompliancePipeline.wrap_file_check_result(core)

    assert_equal 'ab' * 32, result.provenance[:rules_sha256]
    assert_equal 'config/scfair/7.1.0/rules.yaml', result.provenance[:rules_file]
  end

  test 'the report shows the rules SHA-256 and the commit, and nothing for older reports' do
    html = ApplicationController.render(
      partial: 'compliance/validator_provenance',
      locals: { result: { rules_file: 'config/scfair/7.1.0/rules.yaml', rules_sha256: 'ab' * 32,
                          validator_commit: '0123456789abcdef0123456789abcdef01234567' } }
    )
    assert_includes html, 'rules.yaml sha256 abababababab'
    assert_includes html, "title=\"SHA-256 of config/scfair/7.1.0/rules.yaml: #{'ab' * 32}\""
    assert_includes html, 'asap_web 0123456789'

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
