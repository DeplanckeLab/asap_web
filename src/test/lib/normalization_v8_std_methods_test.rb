require 'test_helper'
require Rails.root.join('lib/normalization_v8_std_methods').to_s

class NormalizationV8StdMethodsTest < ActiveSupport::TestCase
  Rec = Struct.new(:id, :version_id)

  def built(name)
    defn = NormalizationV8StdMethods.definitions.find { |d| d[:name] == name }
    NormalizationV8StdMethods.send(:build_attrs, defn, step: Rec.new(1, 8), docker_image: Rec.new(2, 8), speed: Rec.new(3, 8))
  end

  # Method options as set_run resolves them: command_json value, then run attr, then attrs_json default; omit_when_null
  def cli(attrs, h_var)
    h_attrs = JSON.parse(attrs[:attrs_json])
    JSON.parse(attrs[:command_json])['opts'].filter_map do |opt|
      next unless h_attrs.key?(opt['param_key'])

      value = Basic.command_json_resolve_param_raw(opt, h_var, h_attrs[opt['param_key']]).to_s
      next if Basic.skip_command_json_arg_or_opt_entry?(opt, h_var, {}, value)

      [opt['opt'], value]
    end.to_h
  end

  test 'SCTransform form shows the number of variable genes and folds cells to fit and seed' do
    a = built('seurat_sct')
    h = JSON.parse(a[:attrs_json])
    assert_equal %w[variable_features_n n_cells seed_use], h.keys
    assert_equal [false, true, true], h.values.map { |v| v['advanced'] == true }
    cards = JSON.parse(a[:attr_layout_json]).first['horiz_elements']
    assert_equal [['input_matrix'], %w[variable_features_n n_cells seed_use]], cards.map { |c| c['attr_list'] }
  end

  test 'empty cells to fit leaves --n_cells out, so the script picks it from the dataset size' do
    a = built('seurat_sct')
    assert_equal({ '--variable_features_n' => '3000', '--seed_use' => '1448145' }, cli(a, { 'n_cells' => '' }))
    assert_equal({ '--variable_features_n' => '5000', '--n_cells' => '20000', '--seed_use' => '7' },
                 cli(a, { 'variable_features_n' => '5000', 'n_cells' => '20000', 'seed_use' => '7' }))
  end

  test 'the other normalization methods keep their form and command line' do
    %w[seurat seurat_rc seurat_clr scanpy].each do |name|
      a = built(name)
      assert_equal '{}', a[:attrs_json], name
      assert_equal NormalizationV8StdMethods::ATTR_LAYOUT_JSON, a[:attr_layout_json], name
      refute_match(/--n_cells|--variable_features_n|--seed_use/, a[:command_json], name)
    end
  end
end
