require 'test_helper'

class StepLockExcludedSourceTest < ActiveSupport::TestCase
  FakeMethod = Struct.new(:name, :label)
  FakeStep = Struct.new(:name)

  def note(step_name, methods)
    ProjectsController.new.send(:excluded_source_methods_note, FakeStep.new(step_name), methods)
  end

  test 'SCTransform output refused by scaling points to PCA' do
    assert_equal 'SCTransform [Seurat] output is not used by this step (its residuals are already scaled: run PCA on them directly)',
                 note('scaling', [FakeMethod.new('seurat_sct', 'SCTransform [Seurat]')])
  end

  test 'a method left out by an allow-list names the accepted methods and the other source steps' do
    m = Struct.new(:name, :label, :step_id).new('seurat', 'LogNormalize [Seurat]', 7)
    pca = Struct.new(:name, :label).new('pca_sc', 'PCA')
    got = ProjectsController.new.send(:excluded_source_methods_note, pca, [m],
                                      allowed: { 'normalization' => ['SCTransform [Seurat]'] },
                                      steps: { 'scaling' => 'Scaling', 'normalization' => 'Normalization' },
                                      steps_by_id: { 7 => 'normalization', 8 => 'scaling' })
    assert_equal 'PCA uses Normalization output only from SCTransform [Seurat]: run Scaling first', got
  end

  test 'other excluded methods are named without a hint, nothing when none was excluded' do
    assert_equal 'Other [Tool] output is not used by this step', note('hvg', [FakeMethod.new('other', 'Other [Tool]')])
    assert_equal '', note('scaling', [])
  end
end
