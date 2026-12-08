# frozen_string_literal: true

require 'test_helper'
require 'minitest/mock'
require 'tmpdir'

# Gene set members carry a stable_id when they were saved from this project. The heatmap step must receive it:
# Accession is not unique in a loom (R copies Flg / Flg.1, aliases, "__unknown"), so it is the only exact row.
class HeatmapGeneResolverTest < ActiveSupport::TestCase
  Project = Struct.new(:id, :user_id, :key)

  setup do
    @tmp = Dir.mktmpdir('heatmap_gene_resolver')
    @old_user_data_dir = ENV['USER_DATA_DIR']
    ENV['USER_DATA_DIR'] = @tmp
    @project = Project.new(1, 7, 'hmkey')
    dir = File.join(@tmp, '7', 'hmkey', 'gene_set_collections')
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, 'manual_gene_sets.json'), JSON.generate(
      'items' => [{
        'id' => 'manual_local:1',
        'genes' => [
          { 'symbol' => 'Flg.1', 'ensembl_id' => 'ENSMUSG00000102439', 'stable_id' => '12' },
          { 'symbol' => 'Abc', 'ensembl_id' => '', 'stable_id' => '' },
          { 'symbol' => '', 'ensembl_id' => '', 'stable_id' => '15' },
          { 'symbol' => '', 'ensembl_id' => '', 'stable_id' => '' }
        ]
      }]
    ))
  end

  teardown do
    ENV['USER_DATA_DIR'] = @old_user_data_dir
    FileUtils.remove_entry(@tmp)
  end

  test 'manual gene set members keep their stable_id' do
    result = HeatmapGeneResolver.resolve(project: @project, item_id: 'manual_local:1')
    assert_equal [], result.warnings
    assert_equal [
      { symbol: 'Flg.1', ensembl_id: 'ENSMUSG00000102439', stable_id: '12' },
      { symbol: 'Abc', ensembl_id: '' },
      { symbol: '', ensembl_id: '', stable_id: '15' }
    ], result.genes
  end

  test 'write_heatmap_config! passes stable_id to heatmap.v8.py' do
    genes = HeatmapGeneResolver.resolve(project: @project, item_id: 'manual_local:1').genes
    out = File.join(@tmp, 'run')
    HeatmapGeneResolver.stub(:resolve, HeatmapGeneResolver::Result.new(genes: genes, warnings: [])) do
      Basic.write_heatmap_config!(project: @project, output_dir: out, h_var: {}, p: {})
    end
    config = JSON.parse(File.read(File.join(out, 'heatmap_config.json')))
    assert_equal [
      { 'symbol' => 'Flg.1', 'ensembl_id' => 'ENSMUSG00000102439', 'stable_id' => '12' },
      { 'symbol' => 'Abc', 'ensembl_id' => '' },
      { 'symbol' => '', 'ensembl_id' => '', 'stable_id' => '15' }
    ], config['gene_identifiers']
  end
end
