# frozen_string_literal: true

require 'test_helper'
require Rails.root.join('lib/hvg_v8_std_methods').to_s

# The Scanpy HVG methods had no "Number of top genes" field and no -o (hvg.v8.py then prints output.json to stdout),
# and Seurat v3 [Scanpy], which models raw counts, could only take normalization outputs.
class HvgV8StdMethodsTest < ActiveSupport::TestCase
  def defn(name)
    HvgV8StdMethods.definitions.find { |d| d[:name] == name }
  end

  test 'Scanpy methods pass -o and a Number of top genes field' do
    %w[hvg_seurat hvg_seurat_v3 hvg_cell_ranger].each do |name|
      d = defn(name)
      opts = HvgV8StdMethods.send(:command_json_for, d)['opts']
      assert_includes opts, { 'opt' => '-o', 'param_key' => 'output_dir' }, name
      assert_includes opts, { 'opt' => '--n_top_genes', 'param_key' => 'n_top_genes' }, name

      attrs = HvgV8StdMethods.send(:attrs_json_for, d)
      assert_equal 2000, attrs.dig('n_top_genes', 'default'), name
      layout = JSON.parse(HvgV8StdMethods.send(:attr_layout_json_for, d))
      assert_equal %w[n_top_genes], layout[0]['horiz_elements'][1]['attr_list'], name
    end
  end

  test 'Seurat v3 [Scanpy] takes count matrices, the other Scanpy methods keep the step input' do
    im = HvgV8StdMethods.send(:attrs_json_for, defn('hvg_seurat_v3'))['input_matrix']
    assert_equal %w[parsing cell_filtering gene_filtering], im['source_steps']
    assert_equal 'gene_filtering', im['preferred_source_steps'].first
    %w[hvg_seurat hvg_cell_ranger vst].each do |name|
      assert_nil HvgV8StdMethods.send(:attrs_json_for, defn(name))['input_matrix'], name
    end
  end

  test 'R methods are unchanged' do
    opts = HvgV8StdMethods.send(:command_json_for, defn('vst'))['opts']
    assert_equal %w[-f --input_meta --output_meta --method -o --n_top_genes --loess_span --clip_max], opts.map { |o| o['opt'] }
  end
end
