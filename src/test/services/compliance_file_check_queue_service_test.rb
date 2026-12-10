# frozen_string_literal: true

require 'test_helper'
require 'tmpdir'
require 'minitest/mock'

ENV['ASAP_RUN_CONTAINER'] ||= 'asap_run_test'

# File types accepted by the single-file scFAIR check (schema.md General Requirements "File formats").
class ComplianceFileCheckQueueServiceTest < ActiveSupport::TestCase
  test 'accepts .h5ad, .loom, .h5mu and AnnData-Zarr .zarr.zip uploads' do
    %w[data.h5ad DATA.LOOM multiome.h5mu spatial.zarr.zip].each do |name|
      assert ComplianceFileCheckQueueService.allowed_extension?(name), name
    end
    %w[data.zip data.zarr data.csv].each do |name|
      refute ComplianceFileCheckQueueService.allowed_extension?(name), name
    end
  end

  test 'gives a downloaded file the extension of its detected format' do
    assert_equal '.zarr.zip', ComplianceFileCheckQueueService.extension_for_format('zarr.zip')
    assert_equal '.h5mu', ComplianceFileCheckQueueService.extension_for_format('h5mu')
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

  test 'a downloaded .h5mu with a user block before the HDF5 signature reaches format detection' do
    Dir.mktmpdir do |dir|
      h5mu = File.join(dir, 'download')
      File.binwrite(h5mu, ("\0".b * 512) + "\x89HDF\r\n\x1a\n".b + ("\0".b * 64))
      status = Object.new
      def status.success? = true
      Open3.stub(:capture3, ["h5mu\n", '', status]) do
        assert_equal 'h5mu', ComplianceFileCheckQueueService.detect_compliance_format(h5mu)
      end
    end
  end

  test 'the unsupported format message names the accepted formats' do
    message = ComplianceFileCheckQueueService.unsupported_format_error_message
    assert_match(/AnnData-Zarr \(\.zarr\.zip, for spatial datasets\)/, message)
    assert_match(/H5MU \(\.h5mu, for multiome datasets\)/, message)
  end
end
