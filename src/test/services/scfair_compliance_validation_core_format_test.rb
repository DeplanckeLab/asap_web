# frozen_string_literal: true

require_relative 'test_base_without_fixtures'

# Validators address the AnnData layout as 'h5ad' whatever its container (schema.md "File formats").
class ScfairComplianceValidationCoreFormatTest < TestBaseWithoutFixtures
  def detect(path)
    Scfair::ComplianceValidationCore.new(file_path: path, schema_id: 'scfair_7_1_0').send(:detect_format, path)
  end

  test 'AnnData-Zarr stores are validated with the AnnData (h5ad) paths' do
    assert_equal 'h5ad', detect('/data/fus/1/input_file.h5ad')
    assert_equal 'h5ad', detect('/data/fus/1/input_file.zarr.zip')
    assert_equal 'h5ad', detect('/data/fus/1/input_file.h5mu')
    assert_equal 'h5ad', detect('/data/spatial.zarr/')
    assert_equal 'loom', detect('/data/fus/1/input_file.loom')
    assert_nil detect('/data/fus/1/input_file.zip')
  end
end
