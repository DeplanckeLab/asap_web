# frozen_string_literal: true

require 'test_helper'
require 'tmpdir'

ENV['ASAP_RUN_CONTAINER'] ||= 'asap_run_test'

# File types accepted by the single-file scFAIR check (schema.md General Requirements "File formats").
class ComplianceFileCheckQueueServiceTest < ActiveSupport::TestCase
  test 'accepts .h5ad, .loom and AnnData-Zarr .zarr.zip uploads' do
    %w[data.h5ad DATA.LOOM spatial.zarr.zip].each do |name|
      assert ComplianceFileCheckQueueService.allowed_extension?(name), name
    end
    %w[data.zip data.zarr data.csv].each do |name|
      refute ComplianceFileCheckQueueService.allowed_extension?(name), name
    end
  end

  test 'gives a downloaded file the extension of its detected format' do
    assert_equal '.zarr.zip', ComplianceFileCheckQueueService.extension_for_format('zarr.zip')
    assert_equal '.loom', ComplianceFileCheckQueueService.extension_for_format('loom')
    assert_equal '.h5ad', ComplianceFileCheckQueueService.extension_for_format('h5ad')
  end

  test 'recognises a ZIP archive by its signature' do
    Dir.mktmpdir do |dir|
      archive = File.join(dir, 'store.zarr.zip')
      File.binwrite(archive, "PK\x03\x04rest".b)
      other = File.join(dir, 'file.h5ad')
      File.binwrite(other, "\x89HDF\r\n\x1a\n".b)
      assert ComplianceFileCheckQueueService.zip_file?(archive)
      refute ComplianceFileCheckQueueService.zip_file?(other)
    end
  end

  test 'the unsupported format message names the accepted formats' do
    assert_match(/AnnData-Zarr \(\.zarr\.zip, for spatial datasets\)/, ComplianceFileCheckQueueService.unsupported_format_error_message)
  end
end
