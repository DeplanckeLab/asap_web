# frozen_string_literal: true

require 'test_helper'
require Rails.root.join('lib/pca_v8_std_methods').to_s

# No PCA method was marked "Recommended": the step had no default_std_method.
class PcaDefaultMethodTest < ActiveSupport::TestCase
  FakeStep = Struct.new(:attrs_json) do
    def update!(attrs)
      self.attrs_json = attrs[:attrs_json]
    end
  end

  test 'RunPCA [Seurat] becomes the recommended method when none is set' do
    step = FakeStep.new({ 'project_types' => ['sc'] }.to_json)
    assert_equal 'seurat', PcaV8StdMethods.ensure_default_std_method!(step)
    h = JSON.parse(step.attrs_json)
    assert_equal %w[seurat], h['default_std_method']
    assert_equal ['sc'], h['project_types'], 'other step attrs are kept'
    assert PcaV8StdMethods.definitions.any? { |d| d[:name] == 'seurat' }
  end

  test 'a recommended method already set in the database is kept' do
    step = FakeStep.new({ 'default_std_method' => ['pca'] }.to_json)
    assert_nil PcaV8StdMethods.ensure_default_std_method!(step)
    assert_equal %w[pca], JSON.parse(step.attrs_json)['default_std_method']

    step = FakeStep.new({ 'default_std_method' => ['scanpy'] }.to_json)
    assert_nil PcaV8StdMethods.ensure_default_std_method!(step, method_names: %w[scanpy seurat])
    assert_equal %w[scanpy], JSON.parse(step.attrs_json)['default_std_method']
  end

  # Dev's PCA form marked no method as recommended after the 18 Dec 2026 deploy. One possible cause: a default naming
  # no method of the step (dev's Scanpy row is "scanpy"), which the form resolves to nothing.
  test 'a recommended method naming no method of the step is replaced' do
    step = FakeStep.new({ 'default_std_method' => ['pca'], 'project_types' => ['sc'] }.to_json)
    assert_equal 'seurat', PcaV8StdMethods.ensure_default_std_method!(step, method_names: %w[scanpy seurat])
    h = JSON.parse(step.attrs_json)
    assert_equal %w[seurat], h['default_std_method']
    assert_equal ['sc'], h['project_types']
  end
end
