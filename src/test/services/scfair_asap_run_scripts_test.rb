# frozen_string_literal: true

require_relative 'test_base_without_fixtures'
require 'minitest/mock'
require 'tmpdir'

ENV['ASAP_RUN_CONTAINER'] ||= 'asap_run_test'

# How the scFAIR Python scripts are installed and run in the asap_run container: copied atomically (a concurrent run
# never reads a half-written script), the fragments check with the extractor it imports, and a file the extractor
# refuses reported by its reason alone.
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
