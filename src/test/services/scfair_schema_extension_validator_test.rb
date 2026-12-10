# frozen_string_literal: true

require 'minitest/mock'
require_relative 'test_base_without_fixtures'
require_relative 'spatial_test_helpers'
require_relative 'perturb_test_helpers'

class ScfairSchemaExtensionValidatorTest < TestBaseWithoutFixtures
  include SpatialTestHelpers
  include PerturbTestHelpers

  test 'skips ATAC fragment warning when multiome is mixed with other assays' do
    result = Scfair::SchemaExtensionValidator.new(
      field_values: { 'obs/assay_ontology_term_id' => ['EFO:0030059', 'EFO:0009899'] },
      format: 'h5ad'
    ).call

    refute result[:warnings].any? { |entry| entry[:field] == 'extension.atac' }
    atac = result[:valid_checks].find { |entry| entry[:field] == 'extension.atac' }
    assert_equal 'skipped', atac[:status]
    assert_match(/mixed with other assays/, atac[:message])
  end

  test 'skips ATAC fragment warning when scATAC-seq is mixed with other assays' do
    result = Scfair::SchemaExtensionValidator.new(
      field_values: { 'obs/assay_ontology_term_id' => ['EFO:0010891', 'EFO:0009899'] },
      format: 'h5ad'
    ).call

    refute result[:warnings].any? { |entry| entry[:field] == 'extension.atac' }
    atac = result[:valid_checks].find { |entry| entry[:field] == 'extension.atac' }
    assert_equal 'skipped', atac[:status]
  end

  test 'warns about ATAC fragments for scATAC-seq-only assays' do
    result = Scfair::SchemaExtensionValidator.new(
      field_values: { 'obs/assay_ontology_term_id' => ['EFO:0010891'] },
      format: 'h5ad'
    ).call

    assert result[:warnings].any? { |entry| entry[:field] == 'extension.atac' }
  end

  test 'records extension warnings in warnings list and valid_checks' do
    field_values = {
      'obs/assay_ontology_term_id' => ['EFO:0030059']
    }

    result = Scfair::SchemaExtensionValidator.new(field_values: field_values, format: 'h5ad').call

    assert_equal 1, result[:warnings].size
    assert result[:warnings].any? { |entry| entry[:field] == 'extension.atac' }
    assert_equal 1, result[:valid_checks].count { |entry| entry[:status] == 'warning' }
  end

  def analysis_json_check(result)
    result[:valid_checks].find { |entry| entry[:field] == 'extension.analysis_json' }
  end

  # analysis_pipeline is OPTIONAL (schema.md): an absent key is skipped, never a warning.
  test 'skips analysis_json without a warning when analysis_pipeline is absent outside project compliance' do
    result = Scfair::SchemaExtensionValidator.new(
      field_values: { 'obs/assay_ontology_term_id' => ['EFO:0030059'] },
      format: 'h5ad'
    ).call

    refute result[:warnings].any? { |entry| entry[:field] == 'extension.analysis_json' }
    assert_equal 'skipped', analysis_json_check(result)[:status]
    assert_equal 'analysis_pipeline not present (optional)', analysis_json_check(result)[:message]
  end

  test 'skips analysis_json with the project message when analysis_pipeline is absent for loom project validation' do
    result = Scfair::SchemaExtensionValidator.new(
      field_values: { '/col_attrs/assay_ontology_term_id' => ['EFO:0030059'] },
      format: 'loom',
      project_compliance: true
    ).call

    refute result[:warnings].any? { |entry| entry[:field] == 'extension.analysis_json' }
    assert_equal 'skipped', analysis_json_check(result)[:status]
    assert_equal 'ASAP will save/update the performed analysis in /attrs/analysis_pipeline before project validation and at download time.',
                 analysis_json_check(result)[:message]
  end

  test 'skips analysis_json with the project message when analysis_pipeline is absent for h5ad project validation' do
    result = Scfair::SchemaExtensionValidator.new(
      field_values: { 'obs/assay_ontology_term_id' => ['EFO:0030059'] },
      format: 'h5ad',
      project_compliance: true
    ).call

    refute result[:warnings].any? { |entry| entry[:field] == 'extension.analysis_json' }
    assert_equal 'ASAP will save/update the performed analysis in uns/analysis_pipeline before project validation and at download time.',
                 analysis_json_check(result)[:message]
  end

  test 'validates a present analysis_pipeline against schema_analysis_json.md' do
    example = File.read(Rails.root.join('test/fixtures/files/scfair/analysis_pipeline_example.json'))
    ok = Scfair::SchemaExtensionValidator.new(field_values: { 'uns/analysis_pipeline' => [example] }, format: 'h5ad').call

    assert_equal 'passed', analysis_json_check(ok)[:status]
    refute ok[:errors].any? { |entry| entry[:field] == 'extension.analysis_json' }

    doc = JSON.parse(example)
    doc['steps'][0]['step_category'] = 'Mapping'
    bad = Scfair::SchemaExtensionValidator.new(
      field_values: { '/attrs/analysis_pipeline' => [JSON.generate(doc)] },
      format: 'loom'
    ).call

    assert_equal 'failed', analysis_json_check(bad)[:status]
    assert_includes bad[:errors], { field: 'extension.analysis_json', message: 'steps[0].step_category "Mapping" is not an allowed category (or "Other")' }

    not_object = Scfair::SchemaExtensionValidator.new(field_values: { 'uns/analysis_pipeline' => ['"a string"'] }, format: 'h5ad').call
    assert_includes not_object[:errors], { field: 'extension.analysis_json', message: 'analysis_pipeline MUST be a JSON object (found string)' }
  end

  test 'skips spatial extension when no spatial metadata or assay is present' do
    result = Scfair::SchemaExtensionValidator.new(
      field_values: { 'obs/assay_ontology_term_id' => ['EFO:0009899'] },
      format: 'h5ad'
    ).call

    spatial = result[:valid_checks].find { |entry| entry[:field] == 'extension.spatial' }
    assert_equal 'skipped', spatial[:status]
  end

  test 'requires spatial is_single for spatial assays' do
    result = Scfair::SchemaExtensionValidator.new(
      field_values: {
        'obs/assay_ontology_term_id' => ['EFO:0022857'],
        'uns/spatial/A1/images/hires' => ['__array__']
      },
      format: 'h5ad'
    ).call

    assert result[:errors].any? { |entry| entry[:field].start_with?('extension.spatial') }
    spatial = result[:valid_checks].find { |entry| entry[:field] == 'extension.spatial' }
    assert_equal 'failed', spatial[:status]
  end

  test 'requires visium obs fields only when spatial is_single is true' do
    result = Scfair::SchemaExtensionValidator.new(
      field_values: {
        'obs/assay_ontology_term_id' => ['EFO:0022857'],
        'uns/spatial/is_single' => ['true']
      },
      format: 'h5ad'
    ).call

    message = result[:errors].find { |entry| entry[:field] == 'extension.spatial.obs' }[:message]
    assert_includes message, 'obs/array_row'
    assert_includes message, 'obs/array_col'
    assert_includes message, 'obs/in_tissue'
  end

  test 'does not require visium obs fields when spatial is_single is false' do
    result = Scfair::SchemaExtensionValidator.new(
      field_values: {
        'obs/assay_ontology_term_id' => ['EFO:0022857'],
        'uns/spatial/is_single' => ['false']
      },
      format: 'h5ad'
    ).call

    spatial = result[:valid_checks].find { |entry| entry[:field] == 'extension.spatial' }
    assert_equal 'passed', spatial[:status]
  end

  test 'detects spatial extension from flattened loom metadata' do
    result = Scfair::SchemaExtensionValidator.new(
      field_values: visium_spatial_field_values(format: 'loom'),
      format: 'loom'
    ).call

    spatial = result[:valid_checks].find { |entry| entry[:field] == 'extension.spatial' }
    assert_equal 'passed', spatial[:status]
  end

  test 'passes a multi-library Xenium dataset written to the spatial schema' do
    fields = other_spatial_field_values(libraries: %w[lib1 lib2]).merge(
      'uns/spatial/lib1/segmentation/cell/segment_id' => ['__array__'],
      'metadata/obs/columns' => %w[assay_ontology_term_id spatial_library_id segment_id]
    )

    result = with_spatial_lineage { Scfair::SchemaExtensionValidator.new(field_values: fields, format: 'h5ad').call }

    assert_empty result[:errors].select { |entry| entry[:field].start_with?('extension.spatial') }
    spatial = result[:valid_checks].find { |entry| entry[:field] == 'extension.spatial' }
    assert_equal 'passed', spatial[:status]
  end

  test 'passes on spatial image size warnings' do
    fields = other_spatial_field_values(assay: 'EFO:0920058').merge(
      'uns/spatial/lib1/images/hires' => ['__array__'],
      'uns/spatial/lib1/images/hires#shape' => ['8000,8000,3'],
      'uns/spatial/lib1/images/hires#dtype' => ['uint8'],
      'uns/spatial/lib1/scalefactors/tissue_hires_scalef' => ['0.1']
    )

    result = with_spatial_lineage { Scfair::SchemaExtensionValidator.new(field_values: fields, format: 'h5ad').call }

    assert result[:warnings].any? { |entry| entry[:field] == 'extension.spatial.images.hires' }
    assert_equal 'passed', result[:valid_checks].find { |entry| entry[:field] == 'extension.spatial' }[:status]
  end

  test 'rejects spatial embedding and spatial obs columns on a non-spatial dataset' do
    fields = {
      'obs/assay_ontology_term_id' => ['EFO:0009899'],
      'obs/in_tissue' => ['1'],
      'obsm/spatial' => ['__array__'],
      'obsm/spatial#shape' => ['10,2']
    }

    result = with_spatial_lineage { Scfair::SchemaExtensionValidator.new(field_values: fields, format: 'h5ad').call }

    assert result[:errors].any? { |entry| entry[:field] == 'extension.spatial.obsm' }
    assert result[:errors].any? { |entry| entry[:field] == 'extension.spatial.obs' }
    assert_equal 'failed', result[:valid_checks].find { |entry| entry[:field] == 'extension.spatial' }[:status]
  end

  test 'skips perturb extension when no perturb metadata is present' do
    result = Scfair::SchemaExtensionValidator.new(
      field_values: { 'obs/assay_ontology_term_id' => ['EFO:0009899'] },
      format: 'h5ad'
    ).call

    perturb = result[:valid_checks].find { |entry| entry[:field] == 'extension.perturb' }
    assert_equal 'skipped', perturb[:status]
  end

  test 'accepts a perturbation dataset of any organism (no perturb-specific organism list)' do
    result = Scfair::SchemaExtensionValidator.new(
      field_values: perturb_field_values(format: 'h5ad', organism: 'NCBITaxon:7227'),
      format: 'h5ad'
    ).call

    assert_empty result[:errors]
    refute result[:valid_checks].any? { |entry| entry[:field] == 'extension.perturb.organism' }
    refute Scfair::Rules.perturb_extension_rules.key?(:allowed_organisms)
  end

  test 'passes valid perturb extension metadata' do
    result = Scfair::SchemaExtensionValidator.new(
      field_values: perturb_field_values(format: 'h5ad'),
      format: 'h5ad'
    ).call

    perturb = result[:valid_checks].find { |entry| entry[:field] == 'extension.perturb' }
    assert_equal 'passed', perturb[:status]
    assert result[:errors].empty?
  end

  test 'requires genetic_perturbation_strategy when genetic_perturbation_id is present' do
    fields = perturb_field_values(format: 'h5ad')
    fields.delete('obs/genetic_perturbation_strategy')

    result = Scfair::SchemaExtensionValidator.new(field_values: fields, format: 'h5ad').call

    assert result[:errors].any? { |entry| entry[:field] == 'extension.perturb.strategy' }
    perturb = result[:valid_checks].find { |entry| entry[:field] == 'extension.perturb' }
    assert_equal 'failed', perturb[:status]
  end

  test 'requires genetic_perturbation_id when uns genetic_perturbations is present' do
    fields = perturb_field_values(format: 'loom')
    fields.delete('/col_attrs/genetic_perturbation_id')
    fields.delete('/col_attrs/genetic_perturbation_strategy')

    result = Scfair::SchemaExtensionValidator.new(field_values: fields, format: 'loom').call

    assert result[:errors].any? { |entry| entry[:field] == 'extension.perturb.obs.id' }
  end

  test 'validates protospacer sequence length and alphabet' do
    fields = perturb_field_values(format: 'h5ad', protospacer: 'ACGT')

    result = Scfair::SchemaExtensionValidator.new(field_values: fields, format: 'h5ad').call

    assert result[:errors].any? { |entry| entry[:message].include?('protospacer_sequence') }
  end

  test 'rejects legacy target_genomic_regions key naming' do
    fields = perturb_field_values(format: 'h5ad')
    fields['uns/genetic_perturbations/guide_a/target_genomic_regions'] = ['1:100-200(+)']

    result = Scfair::SchemaExtensionValidator.new(field_values: fields, format: 'h5ad').call

    assert result[:errors].any? { |entry| entry[:message].include?('unexpected key target_genomic_regions') }
  end
end
