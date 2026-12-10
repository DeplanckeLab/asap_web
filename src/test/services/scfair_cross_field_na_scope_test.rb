# frozen_string_literal: true

require_relative 'test_base_without_fixtures'

class ScfairCrossFieldNaScopeTest < TestBaseWithoutFixtures
  KEY = Scfair::ObsCombinations::KEY
  DONOR = %w[tissue_type donor_id development_stage_ontology_term_id sex_ontology_term_id self_reported_ethnicity_ontology_term_id].freeze
  TISSUE = %w[tissue_type tissue_ontology_term_id cell_type_ontology_term_id].freeze

  def evaluate(organism: 'NCBITaxon:9606', donor_rows: nil, tissue_rows: nil, extra: {})
    groups = {}
    groups['donor_context'] = { 'columns' => DONOR, 'rows' => donor_rows } if donor_rows
    groups['tissue_context'] = { 'columns' => TISSUE, 'rows' => tissue_rows } if tissue_rows
    values = { 'uns/organism_ontology_term_id' => [organism], 'obs/tissue_type' => ['tissue', 'cell line'] }.merge(extra)
    values[KEY] = groups if groups.any?
    Scfair::CrossFieldConstraintEvaluator.new(field_values: values, format: 'h5ad').call
  end

  def status(result, key)
    result[:valid_checks].find { |c| c[:field] == Scfair::Rules.cross_field_rule_field(key) }[:status]
  end

  def messages(result, key, kind: :errors)
    field = Scfair::Rules.cross_field_rule_field(key)
    result[kind].select { |e| e[:field] == field }.map { |e| e[:message] }
  end

  test 'CF-10 allows "na" development stage only on cell line cells, and warns on "na" sex elsewhere' do
    ok = evaluate(donor_rows: [
      ['tissue', 'D1', 'HsapDv:0000095', 'PATO:0000383', 'HANCESTRO:0005', 5],
      ['cell line', 'na', 'na', 'na', 'na', 2]
    ])
    assert_equal 'passed', status(ok, 'CF-10')

    bad = evaluate(donor_rows: [
      ['tissue', 'D1', 'na', 'na', 'HANCESTRO:0005', 5],
      ['cell line', 'na', 'na', 'na', 'na', 2]
    ])
    assert_equal 'failed', status(bad, 'CF-10')
    # Development stage "na" is an error; sex "na" may be valid (no sex phenotype): a warning.
    assert_equal 1, messages(bad, 'CF-10').size
    assert_includes messages(bad, 'CF-10').first, 'development_stage_ontology_term_id is "na" for cells with tissue_type "tissue"'
    assert_equal 1, messages(bad, 'CF-10', kind: :warnings).size
    assert_includes messages(bad, 'CF-10', kind: :warnings).first, 'sex_ontology_term_id is "na" for cells with tissue_type "tissue"'
  end

  test 'CF-10 sex "na" outside cell lines is a warning, not an error, for other organisms' do
    result = evaluate(donor_rows: [['tissue', 'D1', 'HsapDv:0000095', 'na', 'HANCESTRO:0005', 5]])

    assert_equal 'warning', status(result, 'CF-10')
    assert_empty messages(result, 'CF-10')
    assert_match(/no applicable sex phenotype/, messages(result, 'CF-10', kind: :warnings).first)
  end

  test 'CF-10 allows "na" sex outside cell lines for Ctenophora' do
    result = evaluate(organism: 'NCBITaxon:10197', donor_rows: [['tissue', 'D1', 'CTENO:0000024', 'na', 'na', 5]])

    assert_equal 'passed', status(result, 'CF-10')
  end

  test 'CF-11 requires cell line cell types to be all "na" or none, and never "na" elsewhere' do
    ok = evaluate(tissue_rows: [['tissue', 'UBERON:0002048', 'CL:0000540', 5], ['cell line', 'CVCL_0030', 'na', 2]])
    assert_equal 'passed', status(ok, 'CF-11')

    mixed = evaluate(tissue_rows: [['cell line', 'CVCL_0030', 'na', 2], ['cell line', 'CVCL_0030', 'CL:0000540', 1]])
    assert_equal 'failed', status(mixed, 'CF-11')
    assert_match(/some cell line observations but not others/, messages(mixed, 'CF-11').first)

    outside = evaluate(tissue_rows: [['organoid', 'UBERON:0002048', 'na', 2]])
    assert_match(/tissue_type "organoid"/, messages(outside, 'CF-11').first)
  end

  test 'without combinations "na" fails only when the dataset has no cell line' do
    no_cell_line = evaluate(extra: {
      'obs/tissue_type' => ['tissue'],
      'obs/development_stage_ontology_term_id' => %w[na HsapDv:0000095],
      'obs/cell_type_ontology_term_id' => %w[na CL:0000540]
    })
    assert_equal 'failed', status(no_cell_line, 'CF-10')
    assert_equal 'failed', status(no_cell_line, 'CF-11')

    sex_only = evaluate(extra: { 'obs/tissue_type' => ['tissue'], 'obs/sex_ontology_term_id' => %w[na PATO:0000383] })
    assert_equal 'warning', status(sex_only, 'CF-10')
    assert_equal 1, messages(sex_only, 'CF-10', kind: :warnings).size

    with_cell_line = evaluate(extra: {
      'obs/development_stage_ontology_term_id' => %w[na HsapDv:0000095],
      'obs/cell_type_ontology_term_id' => %w[na CL:0000540]
    })
    assert_equal 'passed', status(with_cell_line, 'CF-10')
    assert_equal 'passed', status(with_cell_line, 'CF-11')
  end
end
