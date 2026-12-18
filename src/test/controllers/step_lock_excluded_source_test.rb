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

  test 'other excluded methods are named without a hint, nothing when none was excluded' do
    assert_equal 'Other [Tool] output is not used by this step', note('hvg', [FakeMethod.new('other', 'Other [Tool]')])
    assert_equal '', note('scaling', [])
  end
end
