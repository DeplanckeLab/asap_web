# frozen_string_literal: true

require 'test_helper'
require 'fileutils'
require 'tmpdir'
require 'ostruct'

# Gene set members resolved to loom rows when Accession is not unique (make.unique copies
# of Flg, genes missing from the DB sharing "__unknown").
class ProjectsGeneSetRowsTest < ActiveSupport::TestCase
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

  def lookup
    AsapData::DatasetStableLookup.build_from_autocomplete_payload(PAYLOAD)
  end

  test 'GMT export writes the symbol for __unknown members and keeps them apart' do
    collection = {
      items: [{
        identifier: 'set1',
        name: 'Set 1',
        genes: [
          { symbol: 'Flg', ensembl_id: 'ENSMUSG00000102439' },
          { symbol: 'Flg', ensembl_id: 'ENSMUSG00000102439' },
          { symbol: 'MyGeneA', ensembl_id: '__unknown' },
          { symbol: 'MyGeneB', ensembl_id: '__unknown' },
          { symbol: '', ensembl_id: '__unknown' }
        ]
      }]
    }
    controller = ProjectsController.new

    assert_equal "set1\tSet 1\tENSMUSG00000102439\tMyGeneA\tMyGeneB\n",
                 controller.send(:build_gene_set_collection_gmt_export, collection, mode: :ensembl)
    assert_equal "set1\tSet 1\tFlg\tMyGeneA\tMyGeneB\n",
                 controller.send(:build_gene_set_collection_gmt_export, collection, mode: :symbol)
  end

  test 'JSON export lists every row of a member and pins stable_id only when it names one row' do
    genes = ProjectsController.new.send(
      :enrich_export_genes_with_dataset_stable_id,
      [
        { symbol: 'Flg', ensembl_id: 'ENSMUSG00000102439', stable_id: '' },
        { symbol: 'Flg2', ensembl_id: 'ENSMUSG00000049133', stable_id: '' },
        { symbol: 'Flg', ensembl_id: 'ENSMUSG00000102439', stable_id: '13' },
        { symbol: 'MyGeneB', ensembl_id: '__unknown', stable_id: '' },
        { symbol: 'Absent', ensembl_id: '__unknown', stable_id: '' }
      ],
      dataset_lookup: lookup
    )

    assert_equal ['', %w[12 13 14]], [genes[0][:stable_id], genes[0][:stable_ids]]
    assert_equal ['15', %w[15]], [genes[1][:stable_id], genes[1][:stable_ids]]
    assert_equal ['13', %w[13]], [genes[2][:stable_id], genes[2][:stable_ids]]
    assert_equal ['21', %w[21]], [genes[3][:stable_id], genes[3][:stable_ids]]
    assert_equal ['', []], [genes[4][:stable_id], genes[4][:stable_ids]]
  end

  test 'in-dataset check ignores __unknown and resolver lists every row' do
    controller = ProjectsController.new
    absent_unknown = { symbol: 'Absent', ensembl_id: '__unknown', stable_id: '' }
    present_unknown = { symbol: 'MyGeneA', ensembl_id: '__unknown', stable_id: '' }

    refute controller.send(:manual_gene_in_dataset?, absent_unknown, lookup)
    assert controller.send(:manual_gene_in_dataset?, present_unknown, lookup)
    assert_equal [], controller.send(:resolve_manual_gene_stable_ids, absent_unknown, lookup)
    assert_equal %w[20], controller.send(:resolve_manual_gene_stable_ids, present_unknown, lookup)
    assert_equal %w[12 13 14],
                 controller.send(:resolve_manual_gene_stable_ids, { symbol: 'Flg', ensembl_id: 'ENSMUSG00000102439', stable_id: '' }, lookup)
    assert_equal %w[14],
                 controller.send(:resolve_manual_gene_stable_ids, { symbol: 'Flg.2', ensembl_id: '', stable_id: '' }, lookup)
  end

  test 'gene_set_item_genes returns every row of a manual member' do
    Dir.mktmpdir('asap_gene_set_rows') do |dir|
      project = OpenStruct.new(
        id: 0,
        user_id: 7,
        key: 'tstgenesetrows',
        organism_id: 1,
        version: OpenStruct.new(env_json: { asap_data_db_name: 'asap_data_test' }.to_json)
      )
      loom_dir = Pathname.new(dir) + '7' + 'tstgenesetrows' + 'parsing'
      FileUtils.mkdir_p(loom_dir)
      File.write(loom_dir + 'output.loom', '')
      File.write(loom_dir + 'autocomplete_genes.json', PAYLOAD.to_json)

      item = {
        id: 'manual_local:abc',
        identifier: 'abc',
        name: 'Mine',
        genes: [
          { symbol: 'Flg', ensembl_id: 'ENSMUSG00000102439', stable_id: '' },
          { symbol: 'MyGeneB', ensembl_id: '__unknown', stable_id: '' },
          { symbol: 'Absent', ensembl_id: '__unknown', stable_id: '' },
          { symbol: 'Flg2', ensembl_id: 'ENSMUSG00000049133', stable_id: '15' }
        ]
      }

      controller = ProjectsController.new
      controller.instance_variable_set(:@project, project)
      controller.params = ActionController::Parameters.new(item_id: item[:id], loom_file: 'parsing/output.loom')
      rendered = nil
      controller.define_singleton_method(:render) { |**opts| rendered = opts }
      controller.define_singleton_method(:current_user) { nil }
      controller.define_singleton_method(:find_manual_gene_set_item) { |id| id == item[:id] ? item : nil }

      with_env('USER_DATA_DIR' => dir) { controller.gene_set_item_genes }

      payload = rendered[:json]
      assert_equal 'ok', payload[:status]
      # stable_id only when the member names one row; the copies of Flg are listed in stable_ids.
      assert_equal(
        [
          ['Flg', '', %w[12 13 14]],
          ['MyGeneB', '21', %w[21]],
          ['Flg2', '15', %w[15]]
        ],
        payload[:genes].map { |gene| [gene[:symbol], gene[:stable_id], gene[:stable_ids]] }
      )
      assert_equal ['Absent'], payload[:missing_genes].map { |gene| gene[:symbol] }
    end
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
