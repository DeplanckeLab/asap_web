# frozen_string_literal: true

require 'minitest/mock'
require_relative '../services/test_base_without_fixtures'

class CompliancePipelineTest < TestBaseWithoutFixtures
  # The legacy ScfairLoomValidatorService and its COMPLIANCE_USE_EXTRACT_PIPELINE switch were removed: the
  # extract-based file check is the only path, whatever the old variable says.
  test 'validate_loom_file always runs the extract-based file check' do
    captured = nil
    fake_service = Object.new
    fake_service.define_singleton_method(:validate) do
      {
        valid: true, errors: [], warnings: [], info: [], valid_checks: [],
        schema_version: '7.1.0+scfair1.0', validated_at: '2026-01-01T00:00:00Z',
        field_values: {}, check_groups: [], format: 'loom', schema_id: 'scfair_7_1_0'
      }
    end

    with_env('COMPLIANCE_USE_EXTRACT_PIPELINE' => 'false') do
      ScfairComplianceService.stub(:new, ->(**kwargs, &_blk) { captured = kwargs; fake_service }) do
        result = CompliancePipeline.validate_loom_file('/tmp/p/parsing/output.loom')

        assert result.valid?
        assert_equal 'loom', result.format
      end
    end

    assert_equal '/tmp/p/parsing/output.loom', captured[:file_path]
    assert_equal CompliancePipeline::DEFAULT_SCHEMA_ID, captured[:schema_id]
    assert_equal false, captured[:project_compliance]
    refute CompliancePipeline.respond_to?(:use_extract_pipeline?)
    refute Object.const_defined?(:ScfairLoomValidatorService)
  end

  test 'a failed check is labelled with the format of its file' do
    failing = ->(**_kwargs, &_blk) { raise 'extractor failed' }
    {
      '/tmp/p/input_file.loom' => 'loom', '/tmp/p/input_file.h5ad' => 'h5ad', '/tmp/p/input_file.h5mu' => 'h5ad',
      '/tmp/p/input_file.zarr.zip' => 'h5ad', '/tmp/p/input_file.zarr/' => 'h5ad'
    }.each do |path, format|
      ScfairComplianceService.stub(:new, failing) do
        result = CompliancePipeline.validate_loom_file_check(path)
        refute result.valid?
        assert_equal format, result.format, path
      end
    end
  end

  test 'displayable_valid_checks omits failed and warning mirrored entries' do
    checks = [
      { field: '/attrs/title', status: 'passed', message: 'Found title' },
      { field: '/attrs/organism_ontology_term_id', status: 'failed', message: 'Missing metadata' },
      { field: '/attrs/organism', status: 'warning', message: 'Check label' }
    ]

    visible = CompliancePipeline.displayable_valid_checks(checks)

    assert_equal 1, visible.size
    assert_equal '/attrs/title', visible.first[:field]
  end

  test 'wrap_file_check_result maps file-check hash to pipeline result' do
    core = {
      valid: true,
      errors: [],
      warnings: [{ field: 'obs/tissue', message: 'warn' }],
      info: [],
      valid_checks: [{ field: '/attrs/title', status: 'passed', message: 'ok' }],
      schema_version: '7.1.0',
      validated_at: '2026-01-01T00:00:00Z',
      field_values: { '/attrs/title' => ['x'] },
      check_groups: [{ id: 'uns.required_presence', label: 'Presence', items: [] }],
      format: 'loom',
      anndata_version: '0.7',
      facet_metadata: { 'n_obs' => 2, 'facets' => { 'donor_id' => [{ 'id' => nil, 'label' => 'd1', 'n_cells' => 2 }] } }
    }

    result = CompliancePipeline.wrap_file_check_result(core)

    assert result.valid?
    assert_equal 'loom', result.format
    assert_equal '0.7', result.anndata_version
    assert_equal 1, result.check_groups.size
    assert_equal ['x'], result.field_values[:'/attrs/title']
    # Cell counts per metadata value keep their string keys for the output JSON.
    assert_equal 2, result.facet_metadata.dig('facets', 'donor_id', 0, 'n_cells')
  end

  test 'validate_project_loom delegates to file-check service' do
    loom_path = '/tmp/test_compliance_pipeline.loom'
    fake_core = {
      valid: false,
      errors: [{ field: 'validation', message: 'boom' }],
      warnings: [],
      info: [],
      valid_checks: [],
      schema_version: '7.1.0',
      validated_at: '2026-01-01T00:00:00Z',
      field_values: {},
      check_groups: [],
      format: 'loom'
    }

    result = CompliancePipeline.wrap_file_check_result(fake_core)
    refute result.valid?
    assert_equal 1, result.errors.size
  end

  test 'validate_project_h5ad runs the project compliance rule set on the h5ad' do
    captured = nil
    fake_service = Object.new
    fake_service.define_singleton_method(:validate) do
      {
        valid: true, errors: [], warnings: [], info: [], valid_checks: [],
        schema_version: '7.1.0+scfair1.0', validated_at: '2026-01-01T00:00:00Z',
        field_values: {}, check_groups: [], format: 'h5ad', schema_id: 'scfair_7_1_0'
      }
    end
    project = Object.new

    CompliancePipeline.stub(:asap_data_db_name_for_project, ->(p) { p.equal?(project) ? 'asap_data_v9' : nil }) do
      ScfairComplianceService.stub(:new, ->(**kwargs, &_blk) { captured = kwargs; fake_service }) do
        result = CompliancePipeline.validate_project_h5ad('/tmp/p/parsing/output.h5ad', project)

        assert result.valid?
        assert_equal 'h5ad', result.format
      end
    end

    assert_equal '/tmp/p/parsing/output.h5ad', captured[:file_path]
    assert_equal CompliancePipeline::DEFAULT_SCHEMA_ID, captured[:schema_id]
    assert_equal true, captured[:project_compliance]
    assert_equal 'asap_data_v9', captured[:remote_db]
  end

  test 'validate_project_h5ad fails closed when validation raises' do
    ScfairComplianceService.stub(:new, ->(**_kwargs, &_blk) { raise 'extract crashed' }) do
      result = CompliancePipeline.validate_project_h5ad('/tmp/p/parsing/output.h5ad', nil)

      refute result.valid?
      assert_equal 'h5ad', result.format
      assert_match(/extract crashed/, result.errors.first[:message])
    end
  end

  test 'ensure_loom_attrs_before_project_validation refreshes analysis_pipeline and anndata_mapping' do
    user_data = Dir.mktmpdir('compliance_pipeline_user_data')
    project_dir = File.join(user_data, '9', 'ABCD')
    FileUtils.mkdir_p(File.join(project_dir, 'parsing'))
    loom_rel = 'parsing/output.loom'
    loom_path = File.join(project_dir, loom_rel)
    File.write(loom_path, 'loom')

    project = Struct.new(:user_id, :key).new(9, 'ABCD')
    persisted = []
    refreshed = []

    with_env('USER_DATA_DIR' => user_data) do
      with_replaced_singleton(AnalysisJsonPersistService, :call, lambda { |project:, loom_filepath:|
        persisted << [project.key, loom_filepath]
        { ok: true, annot_id: 1, nber_steps: 0, loom_filepath: loom_filepath }
      }) do
        with_replaced_singleton(Basic, :refresh_anndata_mapping_for_loom, lambda { |_logger, proj, rel|
          refreshed << [proj.key, rel]
          { ok: true, loom_filepath: rel }
        }) do
          CompliancePipeline.ensure_loom_attrs_before_project_validation!(loom_path, project, nil)
        end
      end
    end

    assert_equal [['ABCD', loom_rel]], persisted
    assert_equal [['ABCD', loom_rel]], refreshed
  ensure
    FileUtils.remove_entry(user_data) if user_data && File.directory?(user_data)
  end

  test 'ensure_loom_attrs_before_project_validation skips loom outside project' do
    project = Struct.new(:user_id, :key).new(9, 'ABCD')
    persisted = []
    refreshed = []

    with_replaced_singleton(AnalysisJsonPersistService, :call, lambda { |*|
      persisted << true
      { ok: true }
    }) do
      with_replaced_singleton(Basic, :refresh_anndata_mapping_for_loom, lambda { |*|
        refreshed << true
        { ok: true }
      }) do
        CompliancePipeline.ensure_loom_attrs_before_project_validation!('/tmp/other.loom', project, nil)
        CompliancePipeline.ensure_loom_attrs_before_project_validation!('/tmp/x.loom', nil, nil)
      end
    end

    assert_empty persisted
    assert_empty refreshed
  end

  test 'loom_rel_under_project returns relative path inside project dir' do
    user_data = Dir.mktmpdir('compliance_pipeline_rel')
    project = Struct.new(:user_id, :key).new(3, 'KEY1')
    loom_path = File.join(user_data, '3', 'KEY1', 'parsing', 'output.loom')

    with_env('USER_DATA_DIR' => user_data) do
      assert_equal 'parsing/output.loom', CompliancePipeline.loom_rel_under_project(project, loom_path)
      assert_nil CompliancePipeline.loom_rel_under_project(project, '/tmp/other.loom')
      assert_nil CompliancePipeline.loom_rel_under_project(nil, loom_path)
    end
  ensure
    FileUtils.remove_entry(user_data) if user_data && File.directory?(user_data)
  end

  test 'asap_data_db_name_for_project reads version env_json' do
    version = Struct.new(:env_data).new(
      { 'asap_data_db_name' => 'asap_data_v8', 'asap_data_db_version' => 8 }
    )
    project = Struct.new(:version_for_catalog).new(version)

    assert_equal 'asap_data_v8', CompliancePipeline.asap_data_db_name_for_project(project)
    assert_nil CompliancePipeline.asap_data_db_name_for_project(nil)
  end

  private

  def with_replaced_singleton(mod, method_name, impl)
    original = mod.method(method_name)
    mod.define_singleton_method(method_name, &impl)
    yield
  ensure
    mod.define_singleton_method(method_name, original)
  end

  def with_env(overrides)
    previous = {}
    overrides.each do |key, value|
      previous[key] = ENV.key?(key) ? ENV[key] : :missing
      if value.nil?
        ENV.delete(key)
      else
        ENV[key] = value
      end
    end
    yield
  ensure
    previous.each do |key, value|
      if value == :missing
        ENV.delete(key)
      else
        ENV[key] = value
      end
    end
  end
end
