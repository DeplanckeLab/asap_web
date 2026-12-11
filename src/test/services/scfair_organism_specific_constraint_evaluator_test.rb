# frozen_string_literal: true

require_relative 'test_base_without_fixtures'
require 'minitest/mock'

class ScfairOrganismSpecificConstraintEvaluatorTest < TestBaseWithoutFixtures
  CHECK = 'ontology.organism_specific'

  # Clade keys of the organism maps (e.g. NCBITaxon:7147 Diptera) are matched through the NCBI
  # lineage; stub it so no taxonomy table is needed.
  LINEAGES = {
    7227 => [7227, 32351, 7215, 7214, 43746, 7147, 50557, 33208, 1], # Drosophila melanogaster
    3702 => [3702, 3701, 3700, 3398, 58024, 3193, 35493, 33090, 2759, 1], # Arabidopsis thaliana
    6279 => [6279, 6278, 6296, 6295, 6274, 6236, 6231, 33208, 1], # Brugia malayi (Nematoda)
    6183 => [6183, 6181, 31245, 6179, 6178, 6157, 33208, 1], # Schistosoma mansoni (Platyhelminthes)
    10090 => [10090, 10088, 10066, 9989, 40674, 7742, 33208, 1] # Mus musculus
  }.freeze

  LineageStub = Struct.new(:lineages) do
    def self_and_ancestors(tax_id)
      lineages.fetch(tax_id.to_i, [tax_id.to_i])
    end
  end

  def with_lineage(&block)
    NcbiTaxonomyLineageResolver.stub(:shared, LineageStub.new(LINEAGES), &block)
  end

  test 'accepts HsapDv development stage prefix for human' do
    result = Scfair::OrganismSpecificConstraintEvaluator.new(
      field_values: {
        'uns/organism_ontology_term_id' => ['NCBITaxon:9606'],
        'obs/development_stage_ontology_term_id' => ['HsapDv:0000095'],
        'obs/cell_type_ontology_term_id' => ['CL:0000540'],
        'obs/tissue_ontology_term_id' => ['UBERON:0002048'],
        'obs/self_reported_ethnicity_ontology_term_id' => ['HANCESTRO:0005']
      },
      format: 'h5ad'
    ).call

    dev = result[:valid_checks].find { |check| check[:field] == "#{CHECK}.development_stage" }
    assert_equal 'passed', dev[:status]
  end

  test 'rejects wrong development stage prefix for human' do
    result = Scfair::OrganismSpecificConstraintEvaluator.new(
      field_values: {
        'uns/organism_ontology_term_id' => ['NCBITaxon:9606'],
        'obs/development_stage_ontology_term_id' => ['MmusDv:0000001']
      },
      format: 'h5ad'
    ).call

    assert result[:errors].any? { |entry| entry[:field] == "#{CHECK}.development_stage" }
  end

  def dev_stage_check(organism, value)
    result = with_lineage do
      Scfair::OrganismSpecificConstraintEvaluator.new(
        field_values: {
          'uns/organism_ontology_term_id' => [organism],
          'obs/development_stage_ontology_term_id' => [value]
        },
        format: 'h5ad'
      ).call
    end
    result[:valid_checks].find { |check| check[:field] == "#{CHECK}.development_stage" }
  end

  # Round 3, decision 4: WBls covers Nematoda and Platyhelminthes, not only C. elegans.
  test 'accepts WBls development stages for nematodes and flatworms only' do
    assert_equal 'passed', dev_stage_check('NCBITaxon:6279', 'WBls:0000081')[:status]
    assert_equal 'passed', dev_stage_check('NCBITaxon:6183', 'WBls:0000709')[:status]
    assert_equal 'failed', dev_stage_check('NCBITaxon:10090', 'WBls:0000709')[:status]
    assert_equal 'failed', dev_stage_check('NCBITaxon:7227', 'WBls:0000081')[:status]
  end

  test 'accepts UBERON development stage for organisms with a clade stage ontology' do
    assert_equal 'passed', dev_stage_check('NCBITaxon:9606', 'UBERON:0000113')[:status]
    assert_equal 'passed', dev_stage_check('NCBITaxon:7227', 'FBdv:00005369 || UBERON:0000113')[:status]
  end

  test 'requires UBERON development stage for organisms without a clade stage ontology' do
    assert_equal 'passed', dev_stage_check('NCBITaxon:9913', 'UBERON:0000113')[:status]
    assert_equal 'failed', dev_stage_check('NCBITaxon:9913', 'HsapDv:0000087')[:status]
    assert_equal 'passed', dev_stage_check('NCBITaxon:9913', 'unknown')[:status]
  end

  test 'rejects UBERON development stage for plants' do
    assert_equal 'failed', dev_stage_check('NCBITaxon:3702', 'UBERON:0000113')[:status]
  end

  test 'requires CL or FBbt cell type prefixes for drosophila' do
    result = with_lineage do
      Scfair::OrganismSpecificConstraintEvaluator.new(
        field_values: {
          'uns/organism_ontology_term_id' => ['NCBITaxon:7227'],
          'obs/cell_type_ontology_term_id' => ['FBbt:00007002']
        },
        format: 'h5ad'
      ).call
    end

    cell = result[:valid_checks].find { |check| check[:field] == "#{CHECK}.cell_type" }
    assert_equal 'passed', cell[:status]
  end

  test 'requires UBERON or FBbt tissue prefixes for drosophila tissue' do
    result = with_lineage do
      Scfair::OrganismSpecificConstraintEvaluator.new(
        field_values: {
          'uns/organism_ontology_term_id' => ['NCBITaxon:7227'],
          'obs/tissue_type' => ['tissue'],
          'obs/tissue_ontology_term_id' => ['FBbt:10000000']
        },
        format: 'h5ad'
      ).call
    end

    tissue = result[:valid_checks].find { |check| check[:field] == "#{CHECK}.tissue" }
    assert_equal 'passed', tissue[:status]
  end

  test 'requires PO prefixes for plant tissue, cell type and development stage' do
    result = with_lineage do
      Scfair::OrganismSpecificConstraintEvaluator.new(
        field_values: {
          'uns/organism_ontology_term_id' => ['NCBITaxon:3702'],
          'obs/tissue_type' => ['tissue'],
          'obs/tissue_ontology_term_id' => ['PO:0025034 || UBERON:0002048'],
          'obs/cell_type_ontology_term_id' => ['PO:0000282'],
          'obs/development_stage_ontology_term_id' => ['PO:0007094']
        },
        format: 'h5ad'
      ).call
    end

    by_rule = result[:valid_checks].index_by { |check| check[:field] }
    assert_equal 'failed', by_rule["#{CHECK}.tissue"][:status]
    assert_equal 'passed', by_rule["#{CHECK}.cell_type"][:status]
    assert_equal 'passed', by_rule["#{CHECK}.development_stage"][:status]
    tissue_error = result[:errors].find { |entry| entry[:field] == "#{CHECK}.tissue" }
    assert_includes tissue_error[:message], 'UBERON:0002048'
  end

  test 'requires ethnicity na for non-human organism' do
    result = Scfair::OrganismSpecificConstraintEvaluator.new(
      field_values: {
        'uns/organism_ontology_term_id' => ['NCBITaxon:10090'],
        'obs/tissue_type' => ['tissue'],
        'obs/self_reported_ethnicity_ontology_term_id' => ['na']
      },
      format: 'h5ad'
    ).call

    ethnicity = result[:valid_checks].find { |check| check[:field] == "#{CHECK}.ethnicity" }
    assert_equal 'passed', ethnicity[:status]
  end

  test 'rejects ethnicity terms for non-human organism' do
    result = Scfair::OrganismSpecificConstraintEvaluator.new(
      field_values: {
        'uns/organism_ontology_term_id' => ['NCBITaxon:10090'],
        'obs/tissue_type' => ['tissue'],
        'obs/self_reported_ethnicity_ontology_term_id' => ['HANCESTRO:0005']
      },
      format: 'h5ad'
    ).call

    assert result[:errors].any? { |entry| entry[:field] == "#{CHECK}.ethnicity" }
  end

  test 'rejects ethnicity na for human organism' do
    result = Scfair::OrganismSpecificConstraintEvaluator.new(
      field_values: {
        'uns/organism_ontology_term_id' => ['NCBITaxon:9606'],
        'obs/tissue_type' => ['tissue'],
        'obs/self_reported_ethnicity_ontology_term_id' => ['na']
      },
      format: 'h5ad'
    ).call

    assert result[:errors].any? { |entry| entry[:field] == "#{CHECK}.ethnicity" }
  end

  test 'accepts Cellosaurus CVCL terms for cell line tissue' do
    result = Scfair::OrganismSpecificConstraintEvaluator.new(
      field_values: {
        'obs/tissue_type' => ['cell line'],
        'obs/tissue_ontology_term_id' => ['CVCL_0031']
      },
      format: 'h5ad'
    ).call

    tissue = result[:valid_checks].find { |check| check[:field] == "#{CHECK}.tissue" }
    assert_equal 'passed', tissue[:status]
    assert result[:errors].none? { |entry| entry[:field] == "#{CHECK}.tissue" }
  end

  test 'validates celegans sex terms' do
    result = Scfair::OrganismSpecificConstraintEvaluator.new(
      field_values: {
        'uns/organism_ontology_term_id' => ['NCBITaxon:6239'],
        'obs/sex_ontology_term_id' => ['PATO:0001340']
      },
      format: 'h5ad'
    ).call

    sex = result[:valid_checks].find { |check| check[:field] == "#{CHECK}.sex" }
    assert_equal 'passed', sex[:status]
  end

  test 'celegans: pooled sexes of its allowed terms pass; other PATO terms in a pool fail' do
    run = lambda do |values|
      Scfair::OrganismSpecificConstraintEvaluator.new(
        field_values: { 'uns/organism_ontology_term_id' => ['NCBITaxon:6239'], 'obs/sex_ontology_term_id' => values },
        format: 'h5ad'
      ).call[:valid_checks].find { |check| check[:field] == "#{CHECK}.sex" }
    end

    assert_equal 'passed', run.call(['PATO:0000384 || PATO:0001340', 'unknown'])[:status]
    assert_equal 'failed', run.call(['PATO:0000383 || PATO:0000384'])[:status]
  end

  def ethnicity_check(field_values)
    result = Scfair::OrganismSpecificConstraintEvaluator.new(
      field_values: { 'uns/organism_ontology_term_id' => ['NCBITaxon:9606'] }.merge(field_values),
      format: 'h5ad'
    ).call
    result[:valid_checks].find { |check| check[:field] == "#{CHECK}.ethnicity" }
  end

  test 'rejects human ethnicity "na" on any cell that is not a cell line' do
    donor_columns = %w[tissue_type donor_id development_stage_ontology_term_id sex_ontology_term_id self_reported_ethnicity_ontology_term_id]
    rows = [
      ['tissue', 'D1', 'HsapDv:0000095', 'PATO:0000383', 'HANCESTRO:0005', 5],
      ['tissue', 'D2', 'HsapDv:0000095', 'PATO:0000383', 'na', 2],
      ['cell line', 'na', 'na', 'na', 'na', 3]
    ]
    per_cell = ethnicity_check(
      'obs/tissue_type' => ['tissue', 'cell line'],
      'obs/self_reported_ethnicity_ontology_term_id' => %w[HANCESTRO:0005 na],
      Scfair::ObsCombinations::KEY => { 'donor_context' => { 'columns' => donor_columns, 'rows' => rows } }
    )
    assert_equal 'failed', per_cell[:status]

    cell_line_only_na = ethnicity_check(
      'obs/tissue_type' => ['tissue', 'cell line'],
      'obs/self_reported_ethnicity_ontology_term_id' => %w[HANCESTRO:0005 na],
      Scfair::ObsCombinations::KEY => { 'donor_context' => { 'columns' => donor_columns, 'rows' => [rows[0], rows[2]] } }
    )
    assert_equal 'passed', cell_line_only_na[:status]

    # Without combinations: "na" next to other values fails when no observation is a cell line.
    no_cell_line = ethnicity_check('obs/tissue_type' => ['tissue'], 'obs/self_reported_ethnicity_ontology_term_id' => %w[HANCESTRO:0005 na])
    assert_equal 'failed', no_cell_line[:status]
    with_cell_line = ethnicity_check('obs/tissue_type' => ['tissue', 'cell line'], 'obs/self_reported_ethnicity_ontology_term_id' => %w[HANCESTRO:0005 na])
    assert_equal 'passed', with_cell_line[:status]
  end

  test 'primary cell culture tissue may be "unknown" but not "na"' do
    check = lambda do |value|
      result = Scfair::OrganismSpecificConstraintEvaluator.new(
        field_values: {
          'uns/organism_ontology_term_id' => ['NCBITaxon:9606'],
          'obs/tissue_type' => ['primary cell culture'],
          'obs/tissue_ontology_term_id' => [value]
        },
        format: 'h5ad'
      ).call
      result[:valid_checks].find { |entry| entry[:field] == "#{CHECK}.tissue" }[:status]
    end

    assert_equal 'passed', check.call('unknown')
    assert_equal 'failed', check.call('na')
  end
end
