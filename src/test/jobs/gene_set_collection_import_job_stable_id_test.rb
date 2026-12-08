# frozen_string_literal: true

require 'test_helper'
require 'fileutils'
require 'tmpdir'
require 'ostruct'

# The import job stores a member's stable_id only when the member names one loom row:
# make.unique copies ("Flg", "Flg.1", "Flg.2") share an Accession, unknown genes share "__unknown".
class GeneSetCollectionImportJobStableIdTest < ActiveSupport::TestCase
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

  GMT = "set1\tdescription\tENSMUSG00000102439\tFlg2\tFlg.1\tMyGeneB\tAbsentGene\n"

  test 'persists a stable_id only for members naming a single row' do
    Dir.mktmpdir('asap_import_stable') do |dir|
      project = OpenStruct.new(user_id: 7, key: 'tstimportstable')
      loom_dir = Pathname.new(dir) + '7' + 'tstimportstable' + 'parsing'
      FileUtils.mkdir_p(loom_dir)
      File.write(loom_dir + 'output.loom', '')
      File.write(loom_dir + 'autocomplete_genes.json', PAYLOAD.to_json)

      job = GeneSetCollectionImportJob.new
      dataset_lookup = with_env('USER_DATA_DIR' => dir) do
        job.send(:build_dataset_stable_lookup, project, 'parsing/output.loom')
      end
      parsed_items = job.send(:parse_uploaded_gmt_items!, GMT)
      items = job.send(
        :normalize_uploaded_collection_items_for_storage,
        parsed_items,
        db_version: 'unused',
        collection_id: 'local_collection:1',
        timestamp: '2026-01-01T00:00:00Z',
        resolve_gene_ids: false,
        dataset_lookup: dataset_lookup
      )

      genes = items.first['genes'].map { |gene| [gene[:symbol].presence || gene[:ensembl_id], gene[:stable_id]] }
      assert_equal(
        [
          ['ENSMUSG00000102439', ''], # three copies: resolved at read time, not pinned
          ['Flg2', '15'],
          ['Flg.1', '13'],            # the copy's own name in the file
          ['MyGeneB', '21'],
          ['AbsentGene', '']
        ],
        genes
      )
    end
  end

  test 'keeps a stable_id given by the uploaded file' do
    lookup = AsapData::DatasetStableLookup.build_from_autocomplete_payload(PAYLOAD)
    genes = GeneSetCollectionImportJob.new.send(
      :resolve_manual_gene_ids_with_lookups,
      [{ symbol: 'Flg', ensembl_id: 'ENSMUSG00000102439', stable_id: '14' }],
      {},
      {},
      dataset_lookup: lookup
    )
    assert_equal '14', genes.first[:stable_id]
  end

  private

  def with_env(overrides)
    previous = overrides.keys.index_with { |key| ENV[key] }
    overrides.each { |key, value| ENV[key] = value }
    yield
  ensure
    previous.each do |key, value|
      if value.nil?
        ENV.delete(key)
      else
        ENV[key] = value
      end
    end
  end
end
