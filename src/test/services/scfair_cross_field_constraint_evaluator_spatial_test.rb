# frozen_string_literal: true

require 'minitest/mock'
require_relative 'test_base_without_fixtures'
require_relative 'spatial_test_helpers'

class ScfairCrossFieldConstraintEvaluatorSpatialTest < TestBaseWithoutFixtures
  include SpatialTestHelpers

  def evaluate(field_values)
    with_spatial_lineage do
      Scfair::CrossFieldConstraintEvaluator.new(field_values: field_values, format: 'h5ad').call
    end
  end

  def rule_check(result, field)
    result[:valid_checks].find { |check| check[:field] == field }
  end
  test 'CF-6 fails when spatial is_single is false and is_primary_data is true' do
    result = Scfair::CrossFieldConstraintEvaluator.new(
      field_values: {
        'obs/assay_ontology_term_id' => ['EFO:0022857'],
        'uns/spatial/is_single' => ['false'],
        'obs/is_primary_data' => ['true']
      },
      format: 'h5ad'
    ).call

    cf6 = result[:valid_checks].find { |check| check[:field] == 'cross-field.CF-6-spatial-primary-data' }
    assert_equal 'failed', cf6[:status]
  end

  test 'CF-8 is skipped unless spatial is_single is true' do
    result = Scfair::CrossFieldConstraintEvaluator.new(
      field_values: {
        'obs/assay_ontology_term_id' => ['EFO:0022857'],
        'uns/spatial/is_single' => ['false'],
        'obs/in_tissue' => ['0'],
        'obs/cell_type_ontology_term_id' => ['CL:0000540']
      },
      format: 'h5ad'
    ).call

    cf8 = result[:valid_checks].find { |check| check[:field] == 'cross-field.CF-8-visium-in-tissue' }
    assert_equal 'skipped', cf8[:status]
    assert_match(/spatial\.is_single=true/, cf8[:message])
  end

  test 'CF-8 passes when all spots are out of tissue and cell type is unknown' do
    result = Scfair::CrossFieldConstraintEvaluator.new(
      field_values: {
        'obs/assay_ontology_term_id' => ['EFO:0022857'],
        'uns/spatial/is_single' => ['true'],
        'obs/in_tissue' => ['0'],
        'obs/cell_type_ontology_term_id' => ['unknown']
      },
      format: 'h5ad'
    ).call

    cf8 = result[:valid_checks].find { |check| check[:field] == 'cross-field.CF-8-visium-in-tissue' }
    assert_equal 'passed', cf8[:status]
  end

  test 'CF-9 fails when spatial metadata is present for a non-spatial assay' do
    result = Scfair::CrossFieldConstraintEvaluator.new(
      field_values: {
        'obs/assay_ontology_term_id' => ['EFO:0009899'],
        'uns/spatial/is_single' => ['true']
      },
      format: 'h5ad'
    ).call

    cf9 = result[:valid_checks].find { |check| check[:field] == 'cross-field.CF-9-spatial-metadata-presence' }
    assert_equal 'failed', cf9[:status]
    assert_match(/must not be present/, cf9[:message])
  end

  test 'CF-9 fails when a spatial assay is missing spatial metadata' do
    result = Scfair::CrossFieldConstraintEvaluator.new(
      field_values: {
        'obs/assay_ontology_term_id' => ['EFO:0022857']
      },
      format: 'h5ad'
    ).call

    cf9 = result[:valid_checks].find { |check| check[:field] == 'cross-field.CF-9-spatial-metadata-presence' }
    assert_equal 'failed', cf9[:status]
    assert_match(/Missing uns\/spatial/, cf9[:message])
  end

  test 'CF-9 passes when spatial assay and spatial metadata are both present' do
    result = Scfair::CrossFieldConstraintEvaluator.new(
      field_values: {
        'obs/assay_ontology_term_id' => ['EFO:0022857'],
        'uns/spatial/is_single' => ['true']
      },
      format: 'h5ad'
    ).call

    cf9 = result[:valid_checks].find { |check| check[:field] == 'cross-field.CF-9-spatial-metadata-presence' }
    assert_equal 'passed', cf9[:status]
  end

  test 'CF-5 fails when spatial and non-spatial assays are mixed' do
    result = Scfair::CrossFieldConstraintEvaluator.new(
      field_values: {
        'obs/assay_ontology_term_id' => ['EFO:0022857', 'EFO:0009899']
      },
      format: 'h5ad'
    ).call

    cf5 = result[:valid_checks].find { |check| check[:field] == 'cross-field.CF-5-spatial-assay-uniformity' }
    assert_equal 'failed', cf5[:status]
  end

  test 'CF-6 fails on Python-style True when any cell is primary data' do
    result = Scfair::CrossFieldConstraintEvaluator.new(
      field_values: {
        'obs/assay_ontology_term_id' => ['EFO:0022857'],
        'uns/spatial/is_single' => ['False'],
        'obs/is_primary_data' => %w[False True]
      },
      format: 'h5ad'
    ).call

    cf6 = result[:valid_checks].find { |check| check[:field] == 'cross-field.CF-6-spatial-primary-data' }
    assert_equal 'failed', cf6[:status]
  end

  test 'CF-6 passes when every cell has is_primary_data False' do
    result = Scfair::CrossFieldConstraintEvaluator.new(
      field_values: {
        'obs/assay_ontology_term_id' => ['EFO:0022857'],
        'uns/spatial/is_single' => ['False'],
        'obs/is_primary_data' => ['False']
      },
      format: 'h5ad'
    ).call

    cf6 = result[:valid_checks].find { |check| check[:field] == 'cross-field.CF-6-spatial-primary-data' }
    assert_equal 'passed', cf6[:status]
  end

  test 'CF-5 does not apply to several assays of other spatial assays' do
    result = evaluate('obs/assay_ontology_term_id' => %w[EFO:0920126 EFO:0008992])

    assert_equal 'skipped', rule_check(result, 'cross-field.CF-5-spatial-assay-uniformity')[:status]
  end

  test 'CF-5 applies to bead-based assays, EFO:0920001 itself and Curio Seeker included' do
    %w[EFO:0920001 EFO:0920002 EFO:NEW_BEAD].each do |bead|
      result = evaluate('obs/assay_ontology_term_id' => [bead, 'EFO:0009899'])

      assert_equal 'failed', rule_check(result, 'cross-field.CF-5-spatial-assay-uniformity')[:status], bead
    end
  end

  test 'CF-5 does not treat Visium HD as Visium spot-based' do
    result = evaluate('obs/assay_ontology_term_id' => %w[EFO:0920058 EFO:0009899])

    assert_equal 'skipped', rule_check(result, 'cross-field.CF-5-spatial-assay-uniformity')[:status]
  end

  test 'CF-6 lets a multi-library dataset of another spatial assay be primary data' do
    result = evaluate(
      'obs/assay_ontology_term_id' => ['EFO:0920126'],
      'uns/spatial/is_single' => ['False'],
      'obs/is_primary_data' => ['True']
    )

    assert_equal 'skipped', rule_check(result, 'cross-field.CF-6-spatial-primary-data')[:status]
  end

  test 'CF-6 fails for a bead-based dataset with is_single False and primary data' do
    result = evaluate(
      'obs/assay_ontology_term_id' => ['EFO:0920002'],
      'uns/spatial/is_single' => ['False'],
      'obs/is_primary_data' => ['True']
    )

    assert_equal 'failed', rule_check(result, 'cross-field.CF-6-spatial-primary-data')[:status]
  end

  test 'CF-8 does not apply to Visium HD' do
    result = evaluate(
      'obs/assay_ontology_term_id' => ['EFO:0920058'],
      'uns/spatial/is_single' => ['true'],
      'obs/in_tissue' => ['0'],
      'obs/cell_type_ontology_term_id' => ['CL:0000540']
    )

    assert_equal 'skipped', rule_check(result, 'cross-field.CF-8-visium-in-tissue')[:status]
  end

  # schema.md assay_ontology_term_id (scFAIR c92e823): "If any value of assay_ontology_term_id is a spatial assay
  # ..., then every value MUST be a spatial assay".
  test 'CF-12 fails when spatial and non-spatial assays are mixed, for every spatial family' do
    %w[EFO:0920126 EFO:0920058 EFO:0022857 EFO:0920002].each do |spatial|
      result = evaluate('obs/assay_ontology_term_id' => [spatial, 'EFO:0009899'])

      check = rule_check(result, 'cross-field.CF-12-spatial-assay-mix')
      assert_equal 'failed', check[:status], spatial
      error = result[:errors].find { |entry| entry[:field] == 'cross-field.CF-12-spatial-assay-mix' }
      assert_match(/mixes spatial assays \(#{spatial}\) and non-spatial assays \(EFO:0009899\)/, error[:message], spatial)
    end
  end

  test 'CF-12 passes for several spatial assays and does not apply without a spatial assay' do
    mixed_spatial = evaluate('obs/assay_ontology_term_id' => %w[EFO:0920126 EFO:0008992])
    non_spatial = evaluate('obs/assay_ontology_term_id' => %w[EFO:0009899 EFO:0009922])

    assert_equal 'passed', rule_check(mixed_spatial, 'cross-field.CF-12-spatial-assay-mix')[:status]
    refute mixed_spatial[:errors].any? { |entry| entry[:field] == 'cross-field.CF-12-spatial-assay-mix' }
    assert_equal 'skipped', rule_check(non_spatial, 'cross-field.CF-12-spatial-assay-mix')[:status]
  end

  test 'CF-9 requires uns spatial for every spatial assay family' do
    %w[EFO:0920126 EFO:0008992 EFO:0920058 EFO:0920125 EFO:0920002].each do |assay|
      present = evaluate('obs/assay_ontology_term_id' => [assay], 'uns/spatial/is_single' => ['true'])
      missing = evaluate('obs/assay_ontology_term_id' => [assay])

      assert_equal 'passed', rule_check(present, 'cross-field.CF-9-spatial-metadata-presence')[:status], assay
      assert_equal 'failed', rule_check(missing, 'cross-field.CF-9-spatial-metadata-presence')[:status], assay
    end
  end
end
