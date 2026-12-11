# frozen_string_literal: true

require 'test_helper'
require 'minitest/mock'

# H5DataService reads it when loaded; every call is stubbed here.
ENV['ASAP_RUN_CONTAINER'] ||= 'asap_run_test'

# The score of a local gene set is the mean of every loom row its members name, computed by ASAP.jar
# (ModuleScore -m mean) from the rows this service resolves.
class LocalGeneSetExpressionScoresTest < ActiveSupport::TestCase
  PAYLOAD = {
    'schema_version' => 4,
    'search' => [
      'Flg ENSMUSG00000102439 {12}', 'Flg ENSMUSG00000102439 {13}', 'Flg ENSMUSG00000102439 {14}',
      'Flg2 ENSMUSG00000049133 {15}',
      'MyGeneA __unknown {20}', 'MyGeneB __unknown {21}'
    ],
    'aliases' => {},
    'feature_names' => {},
    'original_genes' => { '13' => 'Flg.1', '14' => 'Flg.2' }
  }.freeze

  # Loom order of the rows above (row index = position).
  STABLE_IDS = %w[12 13 14 15 20 21].freeze
  ITEM = {
    id: 'manual_local:abc',
    genes: [
      { symbol: 'Flg', ensembl_id: 'ENSMUSG00000102439', stable_id: '' },
      { symbol: 'MyGeneB', ensembl_id: '__unknown', stable_id: '' },
      { symbol: 'Absent', ensembl_id: '__unknown', stable_id: '' },
      { symbol: 'Flg.1', ensembl_id: '', stable_id: '' } # same row as a copy above: counted once
    ]
  }.freeze

  def service
    lookup = AsapData::DatasetStableLookup.build_from_autocomplete_payload(PAYLOAD)
    service = LocalGeneSetExpressionScores.new(Object.new)
    service.define_singleton_method(:find_local_or_manual_gene_set_item) { |_id| ITEM }
    service.define_singleton_method(:dataset_stable_lookup) { |_path| lookup }
    service
  end

  def score(dataset_path: '/matrix', &run_command)
    H5DataService.stub(:get_metadata_vector, STABLE_IDS) do
      service.call(item_id_raw: ITEM[:id], loom_path: Pathname.new('/nonexistent/parsing/output.loom'),
                   dataset_path: dataset_path, run_command: run_command)
    end
  end

  test 'hands every copy of a member and the right unknown gene to ModuleScore -m mean' do
    seen = nil
    scores = score(dataset_path: 'layers/_norm_1_seurat') do |cmd|
      seen = cmd.dup
      seen << File.read(cmd[cmd.index('-indexes_file') + 1])
      '{"time_idle":0.0,"overlap":4,"scores":[0.25,0.5,9.0]}'
    end

    assert_equal [0.25, 0.5, 9.0], scores
    assert_equal ['java', '-jar', File.join(ENV.fetch('LOCAL_ASAP_RUN_DIR'), 'ASAP.jar'), '-T', 'ModuleScore', '-m', 'mean',
                  '-loom', '/nonexistent/parsing/output.loom'], seen.first(9)
    assert_equal ['-dataset', '/layers/_norm_1_seurat'], seen[11, 2]
    # Rows Flg, Flg.1, Flg.2, MyGeneB.
    assert_equal '0,1,2,5', seen.last
  end

  test 'reports the error ASAP.jar gives' do
    failed = Object.new
    def failed.success?
      false
    end

    def failed.exitstatus
      255
    end
    jar_error = '{"displayed_error":"Row 7 is outside the Loom file, which has 6 genes"}'

    error = Open3.stub(:capture3, ->(*_cmd) { [jar_error, '', failed] }) do
      assert_raises(ArgumentError) { score }
    end
    assert_equal 'Gene set score failed: Row 7 is outside the Loom file, which has 6 genes', error.message
  end
end
