# frozen_string_literal: true

require 'test_helper'
require 'minitest/mock'

# H5DataService reads it when loaded; every call is stubbed here.
ENV['ASAP_RUN_CONTAINER'] ||= 'asap_run_test'

# The module score of a local gene set averages every loom row its members name.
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

  # Loom order of the rows above, and one expression row (3 cells) per gene row.
  STABLE_IDS = %w[12 13 14 15 20 21].freeze
  EXPRESSION = [
    [1.0, 0.0, 0.0], # Flg
    [0.0, 2.0, 0.0], # Flg.1
    [0.0, 0.0, 4.0], # Flg.2
    [8.0, 8.0, 8.0], # Flg2
    [16.0, 0.0, 0.0], # MyGeneA
    [0.0, 0.0, 32.0] # MyGeneB
  ].freeze

  test 'averages over every copy of a member and the right unknown gene' do
    item = {
      id: 'manual_local:abc',
      genes: [
        { symbol: 'Flg', ensembl_id: 'ENSMUSG00000102439', stable_id: '' },
        { symbol: 'MyGeneB', ensembl_id: '__unknown', stable_id: '' },
        { symbol: 'Absent', ensembl_id: '__unknown', stable_id: '' },
        { symbol: 'Flg.1', ensembl_id: '', stable_id: '' } # same row as a copy above: counted once
      ]
    }
    service = LocalGeneSetExpressionScores.new(Object.new)
    lookup = AsapData::DatasetStableLookup.build_from_autocomplete_payload(PAYLOAD)
    service.define_singleton_method(:find_local_or_manual_gene_set_item) { |_id| item }
    service.define_singleton_method(:dataset_stable_lookup) { |_path| lookup }
    extract = ->(_loom, _dataset, indexes) { { 'rows' => indexes.map { |idx| EXPRESSION[idx] } } }

    scores = H5DataService.stub(:get_metadata_vector, STABLE_IDS) do
      H5DataService.stub(:extract_row_by_indexes, extract) do
        service.call(item_id_raw: item[:id], loom_path: Pathname.new('/nonexistent/parsing/output.loom'), dataset_path: '/matrix')
      end
    end

    # Rows Flg, Flg.1, Flg.2, MyGeneB.
    assert_equal [0.25, 0.5, 9.0], scores
  end
end
