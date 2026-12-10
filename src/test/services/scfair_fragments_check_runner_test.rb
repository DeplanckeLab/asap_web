# frozen_string_literal: true

require_relative 'test_base_without_fixtures'
require 'tmpdir'

# The fragments check streams the whole file in the asap_run container: its summary is kept next to the fragments
# file and reused while the fragments file, the dataset and the script are unchanged.
class ScfairFragmentsCheckRunnerTest < TestBaseWithoutFixtures
  class CountingRunner < Scfair::FragmentsCheckRunner
    attr_reader :runs

    def initialize
      super(logger: nil)
      @runs = 0
    end

    private

    def run_script(_fragments_path, _dataset_path)
      @runs += 1
      { 'rows' => @runs }
    end
  end

  def with_files
    Dir.mktmpdir('scfair_fragments_') do |dir|
      fragments = File.join(dir, 'dna_accessibility.tsv.bgz')
      dataset = File.join(dir, 'output.h5ad')
      File.write(fragments, 'fragments')
      File.write(dataset, 'dataset')
      yield fragments, dataset
    end
  end

  test 'reuses the cached summary until the fragments file or the dataset changes' do
    with_files do |fragments, dataset|
      runner = CountingRunner.new

      assert_equal({ 'rows' => 1 }, runner.summary(fragments_path: fragments, dataset_path: dataset))
      assert_equal({ 'rows' => 1 }, runner.summary(fragments_path: fragments, dataset_path: dataset))
      assert_equal 1, runner.runs
      assert File.file?("#{fragments}.scfair_check.json")

      File.write(dataset, 'dataset, rewritten')
      assert_equal({ 'rows' => 2 }, runner.summary(fragments_path: fragments, dataset_path: dataset))
      File.write(fragments, 'fragments, uploaded again')
      assert_equal({ 'rows' => 3 }, runner.summary(fragments_path: fragments, dataset_path: dataset))
      assert_equal({ 'rows' => 3 }, CountingRunner.new.summary(fragments_path: fragments, dataset_path: dataset))
    end
  end

  test 'raises a runner error when the asap_run container is not configured' do
    with_files do |fragments, dataset|
      previous = ENV.delete('ASAP_RUN_CONTAINER')
      error = assert_raises(Scfair::FragmentsCheckRunner::Error) do
        Scfair::FragmentsCheckRunner.new(logger: nil).summary(fragments_path: fragments, dataset_path: dataset)
      end
      assert_equal 'ASAP_RUN_CONTAINER is not set', error.message
      refute File.exist?("#{fragments}.scfair_check.json")
    ensure
      ENV['ASAP_RUN_CONTAINER'] = previous if previous
    end
  end
end
