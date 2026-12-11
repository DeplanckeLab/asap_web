# frozen_string_literal: true

require_relative 'test_base_without_fixtures'
require_relative 'perturb_test_helpers'
require 'minitest/mock'

# Per-cell obs tuples (extract "obs.combinations") let cross-field rules see which values occur
# on the same cell instead of the first distinct value of each column.
class ScfairObsCombinationsTest < TestBaseWithoutFixtures
  include PerturbTestHelpers

  KEY = Scfair::ObsCombinations::KEY

  LineageStub = Struct.new(:lineages) do
    def self_and_ancestors(tax_id)
      lineages.fetch(tax_id.to_i, [tax_id.to_i])
    end
  end
  PLANT_LINEAGE = { 3702 => [3702, 3701, 3700, 3398, 58024, 3193, 35493, 33090, 2759, 1] }.freeze

  def combos(groups)
    { KEY => groups.transform_values { |columns, rows| { 'columns' => columns, 'rows' => rows } } }
  end

  def cross_field(field_values)
    Scfair::CrossFieldConstraintEvaluator.new(field_values: field_values, format: 'h5ad').call
  end

  def check(result, field)
    result[:valid_checks].find { |c| c[:field] == field }
  end

  test 'rows maps tuples to column hashes with cell counts' do
    values = combos('assay_suspension' => [%w[assay_ontology_term_id suspension_type], [['EFO:0009899', 'cell', 4], ['EFO:0009899', nil, 1]]])

    assert_equal [
      { 'assay_ontology_term_id' => 'EFO:0009899', 'suspension_type' => 'cell', 'n_cells' => 4 },
      { 'assay_ontology_term_id' => 'EFO:0009899', 'suspension_type' => nil, 'n_cells' => 1 }
    ], Scfair::ObsCombinations.rows(values, 'assay_suspension')
    assert_nil Scfair::ObsCombinations.rows(values, 'tissue_context')
    assert_nil Scfair::ObsCombinations.rows_with(values, 'assay_suspension', 'tissue_type')
  end

  test 'CF-1 checks the suspension type of every assay, not only the first values' do
    values = {
      'obs/assay_ontology_term_id' => %w[EFO:0009899 EFO:0030026],
      'obs/suspension_type' => %w[cell]
    }
    # Without combinations only the first values (EFO:0009899 + cell) are paired: no violation.
    assert_empty cross_field(values)[:errors]

    with_combos = values.merge(combos('assay_suspension' => [
      %w[assay_ontology_term_id suspension_type],
      [['EFO:0009899', 'cell', 10], ['EFO:0030026', 'cell', 5]]
    ]))
    result = cross_field(with_combos)

    assert(result[:errors].any? { |e| e[:message].include?('EFO:0030026') }, result[:errors].inspect)
  end

  test 'CF-4 finds an embryo tissue on organoid cells even when it is not the first value' do
    values = {
      'obs/tissue_type' => %w[tissue organoid],
      'obs/tissue_ontology_term_id' => %w[UBERON:0002048 UBERON:0000922]
    }.merge(combos('tissue_context' => [
      %w[tissue_type tissue_ontology_term_id cell_type_ontology_term_id],
      [['tissue', 'UBERON:0002048', 'CL:0000540', 9], ['organoid', 'UBERON:0000922', 'CL:0000540', 3]]
    ]))

    result = cross_field(values)

    assert_equal 'failed', check(result, Scfair::Rules.cross_field_rule_field('CF-4'))[:status]
  end

  test 'CF-2 applies cell line forced values only to cell line cells' do
    groups = lambda do |rows|
      combos('donor_context' => [
        %w[tissue_type donor_id development_stage_ontology_term_id sex_ontology_term_id self_reported_ethnicity_ontology_term_id],
        rows
      ])
    end
    base = { 'obs/tissue_type' => ['tissue', 'cell line'] }

    ok = cross_field(base.merge(groups.call([
      ['tissue', 'D1', 'HsapDv:0000095', 'PATO:0000383', 'HANCESTRO:0005', 8],
      ['cell line', 'na', 'na', 'na', 'na', 2]
    ])))
    assert_empty ok[:errors]
    assert_equal 'passed', check(ok, Scfair::Rules.cross_field_rule_field('CF-3'))[:status]

    bad = cross_field(base.merge(groups.call([
      ['tissue', 'D1', 'HsapDv:0000095', 'PATO:0000383', 'HANCESTRO:0005', 8],
      ['cell line', 'D2', 'na', 'na', 'na', 2],
      ['tissue', 'na', 'HsapDv:0000095', 'PATO:0000383', 'HANCESTRO:0005', 1]
    ])))
    assert_equal 'failed', check(bad, Scfair::Rules.cross_field_rule_field('CF-2d'))[:status]
    assert_equal 'failed', check(bad, Scfair::Rules.cross_field_rule_field('CF-3'))[:status]
  end

  test 'CF-2f: a non-Cellosaurus tissue on cell line cells is an error (schema MUST)' do
    values = { 'obs/tissue_type' => ['tissue', 'cell line'] }.merge(combos('tissue_context' => [
      %w[tissue_type tissue_ontology_term_id cell_type_ontology_term_id],
      [['tissue', 'UBERON:0002048', 'CL:0000057', 8], ['cell line', 'UBERON:0002048', 'CL:0000057', 2]]
    ]))
    result = cross_field(values)
    field = Scfair::Rules.cross_field_rule_field('CF-2f')

    assert_equal 'failed', check(result, field)[:status]
    assert(result[:errors].any? { |e| e[:field] == field && e[:message].include?('MUST be a Cellosaurus term') }, result.inspect)
    assert(result[:warnings].none? { |w| w[:field] == field })
  end

  test 'CF-8 checks out-of-tissue spots when in_tissue mixes 0 and 1' do
    base = {
      'obs/assay_ontology_term_id' => ['EFO:0022857'],
      'uns/spatial/is_single' => ['true'],
      'obs/in_tissue' => %w[0 1],
      'obs/cell_type_ontology_term_id' => %w[CL:0000540 unknown]
    }
    field = Scfair::Rules.cross_field_rule_field(Scfair::Rules::CF8_RULE_KEY)

    ok = cross_field(base.merge(combos('spatial_spots' => [
      %w[in_tissue cell_type_ontology_term_id], [['1', 'CL:0000540', 50], ['0', 'unknown', 12]]
    ])))
    assert_equal 'passed', check(ok, field)[:status]

    bad = cross_field(base.merge(combos('spatial_spots' => [
      %w[in_tissue cell_type_ontology_term_id], [['1', 'CL:0000540', 50], ['0', 'CL:0000540', 2]]
    ])))
    assert_equal 'failed', check(bad, field)[:status]
  end

  test 'cross-field violations are summarized beyond a few examples per rule' do
    rows = (1..6).map { |i| ["EFO:0030026", "cell#{i}", 1] }
    result = cross_field(combos('assay_suspension' => [%w[assay_ontology_term_id suspension_type], rows]))

    cf1 = result[:errors].select { |e| e[:message].include?('EFO:0030026') || e[:message].include?('more cell value combination') }
    assert_equal 4, cf1.size
    assert_match(/3 more cell value combinations/, cf1.last[:message])
  end

  test 'tissue terms follow the tissue_type of their own cells' do
    values = {
      'uns/organism_ontology_term_id' => ['NCBITaxon:9606'],
      'obs/tissue_type' => ['tissue', 'cell line'],
      'obs/tissue_ontology_term_id' => %w[UBERON:0002048 CVCL_0030]
    }
    with_combos = values.merge(combos('tissue_context' => [
      %w[tissue_type tissue_ontology_term_id cell_type_ontology_term_id],
      [['tissue', 'UBERON:0002048', 'CL:0000540', 7], ['cell line', 'CVCL_0030', 'na', 3]]
    ]))

    assert_equal({ 'tissue' => ['UBERON:0002048'], 'cell line' => ['CVCL_0030'] },
                 Scfair::TissueOntologyValidation.tissue_terms_by_type(with_combos, 'h5ad'))

    legacy = Scfair::ExtractOntologyFormatValidator.new(field_values: values, format: 'h5ad').call
    assert(legacy[:errors].any? { |e| e[:field] == 'obs/tissue_ontology_term_id' }, 'first tissue_type rejects CVCL')

    format_result = Scfair::ExtractOntologyFormatValidator.new(field_values: with_combos, format: 'h5ad').call
    refute(format_result[:errors].any? { |e| e[:field] == 'obs/tissue_ontology_term_id' }, format_result[:errors].inspect)

    organism = Scfair::OrganismSpecificConstraintEvaluator.new(field_values: with_combos, format: 'h5ad').call
    tissue = organism[:valid_checks].find { |c| c[:field] == 'ontology.organism_specific.tissue' }
    assert_equal 'passed', tissue[:status], organism[:errors].inspect
  end

  test 'a UBERON term on cell line cells fails even when another group is valid' do
    values = {
      'uns/organism_ontology_term_id' => ['NCBITaxon:9606'],
      'obs/tissue_type' => ['tissue', 'cell line'],
      'obs/tissue_ontology_term_id' => %w[UBERON:0002048]
    }.merge(combos('tissue_context' => [
      %w[tissue_type tissue_ontology_term_id cell_type_ontology_term_id],
      [['tissue', 'UBERON:0002048', 'CL:0000540', 7], ['cell line', 'UBERON:0002048', 'na', 3]]
    ]))

    organism = Scfair::OrganismSpecificConstraintEvaluator.new(field_values: values, format: 'h5ad').call
    tissue = organism[:valid_checks].find { |c| c[:field] == 'ontology.organism_specific.tissue' }
    assert_equal 'failed', tissue[:status]
  end

  test 'ethnicity checks skip only the cell line cells' do
    values = {
      'uns/organism_ontology_term_id' => ['NCBITaxon:9606'],
      'obs/tissue_type' => ['cell line', 'tissue'],
      'obs/self_reported_ethnicity_ontology_term_id' => %w[na]
    }.merge(combos('donor_context' => [
      %w[tissue_type self_reported_ethnicity_ontology_term_id], [['cell line', 'na', 3], ['tissue', 'na', 5]]
    ]))

    result = Scfair::OrganismSpecificConstraintEvaluator.new(field_values: values, format: 'h5ad').call
    ethnicity = result[:valid_checks].find { |c| c[:field] == 'ontology.organism_specific.ethnicity' }
    assert_equal 'failed', ethnicity[:status], 'human tissue cells must not use "na"'
  end

  test 'experimental_condition labels are checked per cell' do
    columns = %w[experimental_condition_ontology_term_id experimental_condition perturbation_types]
    base = {
      Scfair::Rules.metadata_column_list_key('obs') => columns,
      'obs/experimental_condition_ontology_term_id' => %w[CHEBI:16412 na],
      'obs/experimental_condition' => ['lipopolysaccharide', 'na'],
      'obs/perturbation_types' => ['chemical', 'no perturbations']
    }
    label_check = lambda do |rows|
      result = Scfair::ExperimentalConditionValidator.new(field_values: base.merge(combos('experimental_condition' => [columns, rows])), format: 'h5ad').call
      result[:valid_checks].find { |c| c[:field] == 'obs.experimental_condition.label_values' }
    end

    # Without ChEBI in the test database the name of CHEBI:16412 is not verified (a warning, maintainer decision 8);
    # with ChEBI loaded it is compared with the ChEBI name.
    chebi_loaded = Scfair::OntologyLineageResolver.new.ontology_loaded_for?('CHEBI:16412')
    assert_equal chebi_loaded ? 'passed' : 'warning',
                 label_check.call([['CHEBI:16412', 'lipopolysaccharide', 'chemical', 4], ['na', 'na', 'no perturbations', 2]])[:status]
    assert_equal 'failed', label_check.call([['CHEBI:16412', 'na', 'chemical', 4], ['na', 'lipopolysaccharide', 'no perturbations', 2]])[:status]
  end

  test 'PECO terms need a plant perturbation type on the same cells' do
    columns = %w[experimental_condition_ontology_term_id experimental_condition perturbation_types]
    base = {
      'uns/organism_ontology_term_id' => ['NCBITaxon:3702'],
      Scfair::Rules.metadata_column_list_key('obs') => columns,
      'obs/experimental_condition_ontology_term_id' => %w[PECO:0007189 na],
      'obs/experimental_condition' => ['salt exposure', 'na'],
      'obs/perturbation_types' => ['chemical', 'no perturbations']
    }
    # PECO:0007189 is loaded in ASAP, under PECO:0001001.
    peco = Object.new
    def peco.exists?(_term) = true
    def peco.ontology_loaded_for?(_term) = true
    def peco.descendant_of?(_term, _root) = true
    peco_check = lambda do |rows|
      NcbiTaxonomyLineageResolver.stub(:shared, LineageStub.new(PLANT_LINEAGE)) do
        Scfair::OntologyLineageResolver.stub(:new, peco) do
          result = Scfair::ExperimentalConditionValidator.new(field_values: base.merge(combos('experimental_condition' => [columns, rows])), format: 'h5ad').call
          result[:valid_checks].find { |c| c[:field] == 'obs.experimental_condition.plant_condition_terms' }
        end
      end
    end

    assert_equal 'passed', peco_check.call([['PECO:0007189', 'salt exposure', 'chemical', 4], ['na', 'na', 'no perturbations', 2]])[:status]
    assert_equal 'failed', peco_check.call([['PECO:0007189', 'salt exposure', 'no perturbations', 4], ['na', 'na', 'chemical', 2]])[:status]
  end

  test 'perturb strategy rules apply per cell' do
    perturb_columns = %w[genetic_perturbation_id genetic_perturbation_strategy perturbation_types]
    base = perturb_field_values(format: 'h5ad').merge(
      'obs/genetic_perturbation_id' => %w[guide_a na],
      'obs/genetic_perturbation_strategy' => ['CRISPR knockout screen', 'no perturbations'],
      'obs/perturbation_types' => ['genetic', 'no perturbations']
    )
    validate = lambda do |rows, extra = {}|
      values = base.merge(extra).merge(combos('genetic_perturbation' => [perturb_columns, rows]))
      Scfair::PerturbExtensionValidator.new(field_values: values, format: 'h5ad').call[:errors].map { |e| e[:message] }
    end

    assert_empty validate.call([['guide_a', 'CRISPR knockout screen', 'genetic', 5], ['na', 'no perturbations', 'no perturbations', 3]])

    swapped = validate.call([['guide_a', 'no perturbations', 'genetic', 5], ['na', 'CRISPR knockout screen', 'no perturbations', 3]])
    assert(swapped.any? { |m| m.include?('for observations whose genetic_perturbation_id is "na"') }, swapped.inspect)
    assert(swapped.any? { |m| m.include?('only for observations whose genetic_perturbation_id is "na"') }, swapped.inspect)

    no_genetic = validate.call([['guide_a', 'CRISPR knockout screen', 'chemical', 5], ['na', 'no perturbations', 'no perturbations', 3]])
    assert(no_genetic.any? { |m| m.include?('perturbation_types must include "genetic"') }, no_genetic.inspect)
  end

  test 'control strategy requires role control only for the identifiers of control cells' do
    perturb_columns = %w[genetic_perturbation_id genetic_perturbation_strategy perturbation_types]
    base = perturb_field_values(format: 'h5ad').merge(
      'uns/genetic_perturbations/guide_c/role' => ['control'],
      'uns/genetic_perturbations/guide_c/protospacer_sequence' => ['ACGTACGTACGTACGTACGT'],
      'uns/genetic_perturbations/guide_c/protospacer_adjacent_motif' => ["3' NGG"],
      'obs/genetic_perturbation_id' => %w[guide_a guide_c],
      'obs/genetic_perturbation_strategy' => ['CRISPR knockout screen', 'control'],
      'obs/perturbation_types' => ['genetic']
    )
    validate = lambda do |rows|
      values = base.merge(combos('genetic_perturbation' => [perturb_columns, rows]))
      Scfair::PerturbExtensionValidator.new(field_values: values, format: 'h5ad').call[:errors].map { |e| e[:message] }
    end

    assert_empty validate.call([['guide_a', 'CRISPR knockout screen', 'genetic', 5], ['guide_c', 'control', 'genetic', 3]])

    bad = validate.call([['guide_c', 'CRISPR knockout screen', 'genetic', 5], ['guide_a', 'control', 'genetic', 3]])
    assert(bad.any? { |m| m.include?('genetic_perturbations[guide_a]/role must be control') }, bad.inspect)
    # schema_perturb.md: a cell whose perturbations all have role "control" MUST have strategy "control".
    assert(bad.any? { |m| m.include?('must be "control" for observations whose perturbations all have role "control" (found: guide_c ("CRISPR knockout screen"))') }, bad.inspect)
  end

  test 'a truncated combination group warns each category that reads it as not fully verified' do
    values = combos('tissue_context' => [%w[tissue_type tissue_ontology_term_id cell_type_ontology_term_id],
                                         [['tissue', 'UBERON:0002048', 'CL:0000057', 5]]],
                    'assay_suspension' => [%w[assay_ontology_term_id suspension_type], [['EFO:0009899', 'cell', 4]]])
    values[KEY]['tissue_context'].merge!('truncated' => true, 'n_rows_total' => 250_000, 'n_cells_not_listed' => 1234)
    warnings = Scfair::ObsCombinationsCoverageValidator.new(field_values: values).call[:warnings]

    assert_equal %w[cross-field.constraints ontology.format ontology.organism_specific ontology.semantics],
                 warnings.map { |w| w[:check_id] }.sort
    assert(warnings.all? { |w| w[:field] == 'obs.combinations.tissue_context' })
    assert_includes warnings.first[:message], 'Not fully verified'
    assert_includes warnings.first[:message], 'hold 250,000 distinct per-cell combinations'
    assert_includes warnings.first[:message], 'did not see 1,234 cells'
  end

  test 'a truncated group from an older extract warns without counts; complete groups are silent' do
    values = combos('donor_context' => [%w[tissue_type donor_id], [['tissue', 'd1', 3]]],
                    'assay_suspension' => [%w[assay_ontology_term_id suspension_type], [['EFO:0009899', 'cell', 4]]])
    assert_empty Scfair::ObsCombinationsCoverageValidator.new(field_values: values).call[:warnings]

    values[KEY]['donor_context']['truncated'] = true
    warnings = Scfair::ObsCombinationsCoverageValidator.new(field_values: values).call[:warnings]

    assert_equal %w[cross-field.constraints ontology.organism_specific], warnings.map { |w| w[:check_id] }.sort
    assert_includes warnings.first[:message], 'did not see every cell'
  end

  test 'the compliance checker reports a truncated group from the extract' do
    doc = { 'obs' => { 'combinations' => { 'genetic_perturbation' => {
      'columns' => %w[genetic_perturbation_id genetic_perturbation_strategy perturbation_types],
      'rows' => [['g1', 'CRISPRi', 'genetic', 2]], 'truncated' => true, 'n_rows_total' => 100_001,
      'n_cells_not_listed' => 1
    } } } }
    result = Scfair::ExtractComplianceChecker.new(extract: doc, format: 'h5ad').call
    flagged = result.warnings.select { |w| w[:field] == 'obs.combinations.genetic_perturbation' }

    assert_equal %w[extension.perturb obs.experimental_condition], flagged.map { |w| w[:check_id] }.sort
  end
end
