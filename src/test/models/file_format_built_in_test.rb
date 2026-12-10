# frozen_string_literal: true

require 'test_helper'

# The upload form and the file format page know ZARR and H5MU before the file_formats table has rows for them.
class FileFormatBuiltInTest < ActiveSupport::TestCase
  test 'built_in gives an unsaved format for ZARR and H5MU, introduced in release 8' do
    zarr = FileFormat.built_in('zarr')
    assert_equal 'ZARR', zarr.name
    assert_equal 'zarr.zip', zarr.ext
    assert_equal 8, zarr.introduced_in_version_id
    assert zarr.new_record?
    assert_equal 'h5mu', FileFormat.built_in('H5MU').ext
    assert_nil FileFormat.built_in('H5AD')
  end

  test 'with_built_in adds the built-in formats a list lacks and keeps a row of the same name' do
    h5ad = FileFormat.new(name: 'H5AD', label: 'H5AD', ext: 'h5ad')
    zarr_row = FileFormat.new(name: 'ZARR', label: 'Zarr row', ext: 'zarr.zip')
    names = FileFormat.with_built_in([h5ad]).map(&:name)
    assert_equal %w[H5AD ZARR H5MU], names

    list = FileFormat.with_built_in([h5ad, zarr_row])
    assert_equal %w[H5AD ZARR H5MU], list.map(&:name)
    assert_same zarr_row, list.find { |ff| ff.name == 'ZARR' }
  end
end
