# frozen_string_literal: true

require_relative 'test_base_without_fixtures'
require 'minitest/mock'

# The docker exec of scfair_feature_filtered_fix.py: arguments, limits, summary and error messages.
class ScfairFeatureFilteredFixRunnerTest < TestBaseWithoutFixtures
  Status = Struct.new(:exitstatus) do
    def success?
      exitstatus.zero?
    end
  end

  def with_env(root)
    saved = ENV.to_h.slice('SCFAIR_EXTRACT_REPO_ROOT', 'ASAP_RUN_CONTAINER')
    ENV['SCFAIR_EXTRACT_REPO_ROOT'] = root
    ENV['ASAP_RUN_CONTAINER'] = 'asap_run_test'
    yield
  ensure
    %w[SCFAIR_EXTRACT_REPO_ROOT ASAP_RUN_CONTAINER].each { |k| saved.key?(k) ? ENV[k] = saved[k] : ENV.delete(k) }
  end

  def run_with(exitstatus:, stderr: '', summary: nil, **options)
    Dir.mktmpdir('fix-runner') do |root|
      loom = File.join(root, 'users', '1', 'k', 'parsing', 'output.loom')
      FileUtils.mkdir_p(File.dirname(loom))
      File.write(loom, 'loom')
      commands = []
      capture = lambda do |*command|
        @extractor_installed = File.file?(File.join(root, 'scripts', 'scfair_loom_h5ad_extract_parser.py'))
        commands << command
        output = command[command.index('--output') + 1]
        File.write(output, summary.to_json) if summary
        ['', stderr, Status.new(exitstatus)]
      end
      with_env(root) do
        result = Open3.stub(:capture3, capture) do
          Scfair::FeatureFilteredFixRunner.call(loom, field: '/row_attrs/feature_is_filtered', logger: nil, **options)
        end
        return [result, commands.first, loom, root]
      end
    end
  end

  test 'runs the script in asap_run with the field, the backup path and the write lock' do
    result, command, loom, root = run_with(exitstatus: 0, summary: { 'n_true' => 31 },
                                           archive_to: '/row_attrs/feature_is_filtered.bkp.1')

    assert_equal({ 'n_true' => 31 }, result)
    assert_equal %w[docker exec -i], command.first(3)
    assert_includes command, 'asap_run_test'
    script_at = command.index { |arg| arg.end_with?('scfair_feature_filtered_fix.py') }
    assert_equal File.join(root, 'scripts', 'scfair_feature_filtered_fix.py'), command[script_at]
    assert @extractor_installed, 'the extractor is installed with it'
    assert_equal loom, command[script_at + 1]
    assert_equal 'row_attrs/feature_is_filtered', command[command.index('--field') + 1]
    assert_equal 'row_attrs/feature_is_filtered.bkp.1', command[command.index('--archive-to') + 1]
    assert_equal "#{loom}.asap_h5_lock", command[command.index('--lock-file') + 1]
    refute_includes command, '--dry-run'
  end

  test 'a dry run takes no lock and passes no backup path' do
    _result, command, = run_with(exitstatus: 0, summary: {}, dry_run: true)

    assert_includes command, '--dry-run'
    refute_includes command, '--lock-file'
    refute_includes command, '--archive-to'
  end

  test 'a failure gives the error the script reported, or the limit it hit' do
    error = assert_raises(Scfair::FeatureFilteredFixRunner::Error) do
      run_with(exitstatus: 1, stderr: "Traceback...\nSCFAIR_ERROR: ValueError: X (/layers/X) could not be read\n")
    end
    assert_equal 'ValueError: X (/layers/X) could not be read', error.message

    error = assert_raises(Scfair::FeatureFilteredFixRunner::Error) { run_with(exitstatus: 124) }
    assert_match(/took too long to process: the computation stopped after 4 hours/, error.message)
  end
end
