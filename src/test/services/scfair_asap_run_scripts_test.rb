# frozen_string_literal: true

require_relative 'test_base_without_fixtures'
require 'minitest/mock'
require 'tmpdir'

ENV['ASAP_RUN_CONTAINER'] ||= 'asap_run_test'

# How the scFAIR Python scripts are installed and run in the asap_run container: copied atomically (a concurrent run
# never reads a half-written script), the fragments check with the extractor it imports, every run bounded in time
# and memory inside the container, and failures reported to the user in one short line without server paths (the
# traceback goes to the log).
class ScfairAsapRunScriptsTest < TestBaseWithoutFixtures
  FakeStatus = Struct.new(:exitstatus, :termsig) do
    def success? = exitstatus.zero?
    def signaled? = !termsig.nil?
  end

  def with_repo_root
    Dir.mktmpdir('scfair_scripts_') do |root|
      previous = ENV['SCFAIR_EXTRACT_REPO_ROOT']
      ENV['SCFAIR_EXTRACT_REPO_ROOT'] = root
      yield root
    ensure
      ENV['SCFAIR_EXTRACT_REPO_ROOT'] = previous
    end
  end

  test 'install! replaces a script by rename: a run that opened the old copy keeps reading it whole' do
    Dir.mktmpdir('scfair_scripts_') do |dir|
      source = File.join(dir, 'source', 'check.py')
      FileUtils.mkdir_p(File.dirname(source))
      File.write(source, "print('new')\n" * 1000)
      dest_dir = File.join(dir, 'scripts')
      FileUtils.mkdir_p(dest_dir)
      dest = File.join(dest_dir, 'check.py')
      File.write(dest, "print('old')\n" * 1000)

      File.open(dest) do |running|
        assert_equal [dest], Scfair::AsapRunScripts.install!([source], dest_dir)
        assert_equal "print('old')\n" * 1000, running.read, 'An in-place copy would truncate the open file'
      end
      assert_equal File.read(source), File.read(dest)
      assert_equal ['check.py'], Dir.children(dest_dir), 'No temporary file is left'

      inode = File.stat(dest).ino
      Scfair::AsapRunScripts.install!([source], dest_dir)
      assert_equal inode, File.stat(dest).ino, 'An identical copy is left as it is'
    end
  end

  test 'the fragments check is installed with the extractor it imports' do
    assert_equal [Scfair::AsapRunScripts::FRAGMENTS_CHECK, Scfair::AsapRunScripts::EXTRACTOR],
                 Scfair::FragmentsCheckRunner::SCRIPTS
    with_repo_root do |root|
      fragments = File.join(root, 'f.tsv.bgz')
      File.write(fragments, 'x')
      commands = []
      capture = lambda do |*cmd|
        commands << cmd
        File.write(cmd[cmd.index('--output') + 1], '{"rows": 1}')
        ['', '', FakeStatus.new(0, nil)]
      end
      Open3.stub(:capture3, capture) do
        assert_equal({ 'rows' => 1 }, Scfair::FragmentsCheckRunner.new(logger: nil).summary(fragments_path: fragments, dataset_path: nil))
      end
      assert_equal %w[scfair_fragments_check.py scfair_loom_h5ad_extract_parser.py],
                   Dir.children(File.join(root, 'scripts')).sort
      assert_includes commands.first, File.join(root, 'scripts', 'scfair_fragments_check.py')
    end
  end

  def extract_failure(stderr, exitstatus, logger: nil)
    with_repo_root do |root|
      upload = File.join(root, 'input_file.h5ad')
      File.write(upload, 'x')
      commands = []
      capture = lambda do |*cmd|
        commands << cmd
        ['', stderr.gsub('ROOT', root), FakeStatus.new(exitstatus, nil)]
      end
      error = Open3.stub(:capture3, capture) do
        assert_raises(ScfairMinimalExtractService::ExtractionError) do
          ScfairMinimalExtractService.new(file_path: upload, logger: logger).extract
        end
      end
      return [error, commands.first, root]
    end
  end

  test 'the extractor runs under a wall-clock timeout and an address-space cap, with one thread' do
    _error, command, root = extract_failure('', 1)
    limits = ScfairMinimalExtractService.limits
    assert_equal [4 * 3600, 32.gigabytes], limits.to_a
    assert_equal ['docker', 'exec', '-i'], command.first(3)
    container_at = command.index(ENV.fetch('ASAP_RUN_CONTAINER'))
    assert_includes command.first(container_at), 'OMP_NUM_THREADS=1'
    assert_equal ['timeout', '--kill-after=30', '14400', 'prlimit', "--as=#{32.gigabytes}", '--', 'python3',
                  File.join(root, 'scripts', 'scfair_loom_h5ad_extract_parser.py')],
                 command[(container_at + 1)..(container_at + 8)]

    previous = ENV.to_h.slice('SCFAIR_EXTRACT_TIMEOUT_SECONDS', 'SCFAIR_EXTRACT_MEMORY_GB')
    ENV['SCFAIR_EXTRACT_TIMEOUT_SECONDS'] = '600'
    ENV['SCFAIR_EXTRACT_MEMORY_GB'] = '1.5'
    assert_equal [600, (1.5 * 1.gigabyte).to_i], ScfairMinimalExtractService.limits.to_a
    ENV['SCFAIR_EXTRACT_MEMORY_GB'] = 'lots'
    assert_equal 32.gigabytes, ScfairMinimalExtractService.limits.memory_bytes, 'An unreadable value keeps the default'
  ensure
    %w[SCFAIR_EXTRACT_TIMEOUT_SECONDS SCFAIR_EXTRACT_MEMORY_GB].each { |key| ENV[key] = previous&.dig(key) }
  end

  test 'a run stopped by its limits says the file is too large or took too long' do
    error, = extract_failure('', 124)
    assert_instance_of ScfairMinimalExtractService::LimitExceededError, error
    assert_equal 'The file is too large or took too long to check: the check stopped after 4 hours', error.message

    error, = extract_failure("Traceback ...\nSCFAIR_ERROR: the file needs more memory than the check allows\n", 4)
    assert_equal 'The file is too large to check: reading it needs more than 32 GB of memory', error.message
  end

  test 'an extractor error shows one line without server paths, and the traceback goes to the log' do
    log = StringIO.new
    stderr = "Traceback (most recent call last):\n  File \"ROOT/scripts/scfair_loom_h5ad_extract_parser.py\", line 1\n" \
             "KeyError: 'X'\nSCFAIR_ERROR: KeyError: \"Unable to open object (object 'X' doesn't exist)\"\n"
    error, _command, root = extract_failure(stderr, 1, logger: Logger.new(log))
    assert_equal "The file could not be read: KeyError: \"Unable to open object (object 'X' doesn't exist)\"", error.message
    assert_includes log.string, "#{root}/scripts/scfair_loom_h5ad_extract_parser.py"

    error, = extract_failure("Segmentation fault at ROOT/x\n", 139)
    assert_equal 'The file could not be read: the extractor failed (details in the server log)', error.message
  end

  test 'the fragments check hits its limits as LimitExceeded, other failures as Error' do
    with_repo_root do |root|
      fragments = File.join(root, 'f.tsv.bgz')
      File.write(fragments, 'x')
      run = lambda do |exitstatus, stderr|
        Open3.stub(:capture3, ['', stderr, FakeStatus.new(exitstatus, nil)]) do
          Scfair::FragmentsCheckRunner.new(logger: nil).summary(fragments_path: fragments, dataset_path: nil)
        end
      end
      error = assert_raises(Scfair::FragmentsCheckRunner::LimitExceeded) { run.call(137, '') }
      assert_equal 'the file is too large or took too long to check: the check stopped after 4 hours', error.message
      error = assert_raises(Scfair::FragmentsCheckRunner::Error) { run.call(1, "Trace #{root}\nSCFAIR_ERROR: OSError: x\n") }
      assert_equal 'OSError: x', error.message
    end
  end

  test 'format detection runs bounded too' do
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'upload.h5ad')
      File.binwrite(path, "\x89HDF\r\n\x1a\n".b + ("\0".b * 64))
      commands = []
      capture = lambda do |*cmd, **_opts|
        commands << cmd
        ["h5ad\n", '', FakeStatus.new(0, nil)]
      end
      Open3.stub(:capture3, capture) do
        assert_equal 'h5ad', ComplianceFileCheckQueueService.detect_compliance_format(path)
      end
      assert_includes commands.first, 'prlimit'
      assert_includes commands.first, "--as=#{4.gigabytes}"
      assert_equal %w[timeout --kill-after=30 300], commands.first[commands.first.index('timeout'), 3]
    end
  end

  test 'a file the extractor refuses fails with the reason alone' do
    with_repo_root do |root|
      upload = File.join(root, 'input_file.h5ad')
      File.write(upload, 'x')
      stderr = "Traceback (most recent call last):\n  File \"#{root}/scripts/x.py\"\n" \
               "SCFAIR_REFUSED: the file reads data outside itself: /uns/title (dataset stored in an external file)\n"
      error = Open3.stub(:capture3, ['', stderr, FakeStatus.new(3, nil)]) do
        assert_raises(ScfairMinimalExtractService::RefusedFileError) do
          ScfairMinimalExtractService.new(file_path: upload, logger: nil).extract
        end
      end
      assert_equal 'File refused: the file reads data outside itself: /uns/title (dataset stored in an external file)',
                   error.message
      assert_kind_of ScfairMinimalExtractService::ExtractionError, error
    end
  end
end
