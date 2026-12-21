# frozen_string_literal: true

require 'test_helper'
require Rails.root.join('lib/tsne_umap_v8_std_methods').to_s
require Rails.root.join('lib/seurat_tsne_umap_v8_std_methods').to_s
require Rails.root.join('lib/hvg_v8_std_methods').to_s
require Rails.root.join('lib/de_preview_v8_std_methods').to_s

# Which seeded parameters fold under "More parameters" (attrs_json "advanced": true).
class SeedAdvancedFoldsTest < ActiveSupport::TestCase
  def cards(mod, defn)
    JSON.parse(mod.send(:attr_layout_json_for, defn)).first['horiz_elements'].map { |c| [c['card-header'], c['attr_list']] }.to_h
  end

  test 't-SNE and UMAP fold the number of dimensions in the Parameters card' do
    [TsneUmapV8StdMethods, SeuratTsneUmapV8StdMethods].each do |mod|
      mod::DEFINITIONS.each do |defn|
        assert_equal true, defn[:attrs]['n_components']['advanced'], "#{mod} #{defn[:name]}"
        c = cards(mod, defn)
        refute_includes c.values.first, 'n_components', "#{mod} #{defn[:name]}: not in the input card"
        assert_equal 'n_components', c.values.last.first, "#{mod} #{defn[:name]}: first of the parameters card"
        assert_equal 1, c.values.flatten.count('n_components')
      end
    end
    # the t-SNE limit (3, or 2 from 100,000 cells) is kept
    tsne = TsneUmapV8StdMethods::DEFINITIONS.find { |d| d[:step_name] == 'tsne' }
    assert_equal 3, tsne[:attrs]['n_components']['max_val']
  end

  test 'Mean var. plot cutoffs are shown, the vst fit options stay folded' do
    defs = HvgV8StdMethods::PARAM_DEFS
    %w[mean_cutoff dispersion_cutoff].each { |k| refute defs[k]['advanced'], k }
    %w[loess_span clip_max].each { |k| assert_equal true, defs[k]['advanced'], k }
  end

  test 'DE preview fields are folded' do
    DePreviewV8StdMethods::PREVIEW_ATTRS.each_value { |a| assert_equal true, a['advanced'] }
  end
end

require Rails.root.join('lib/markers_v8_std_methods').to_s

class DeLogTransformOptTest < ActiveSupport::TestCase
  test 'DE and markers pass the input log transformation, omitted when unknown' do
    want = { 'opt' => '--log-transform', 'value' => '#{input_matrix_log_transform}', 'omit_when_null' => true }
    assert_equal want, DePreviewV8StdMethods::LOG_TRANSFORM_OPT
    assert_includes MarkersV8StdMethods::STD_METHOD_COMMAND_JSON['opts'], want
    assert_equal({ 1 => 'none', 2 => 'log10', 3 => 'log2', 4 => 'ln' }, Basic::DATA_TRANSFORMATION_NAMES)
  end

  test 'Find markers runs de.v8.py Wilcoxon in FindAllMarkers mode' do
    cmd = MarkersV8StdMethods::STD_METHOD_COMMAND_JSON
    assert_equal 'python -u de.v8.py', cmd['program']
    assert_equal 'python -u de.v8.py', MarkersV8StdMethods::STEP_COMMAND_JSON['program']
    assert_includes cmd['opts'], { 'opt' => '--method', 'value' => 'wilcoxon' }
    assert_includes cmd['opts'], { 'opt' => '--write-tsv', 'value' => 'true', 'valueless_flag' => true }
    assert_nil(cmd['opts'].find { |o| %w[--group --group-2].include?(o['opt']) })
  end
end
