# frozen_string_literal: true

require 'minitest/mock'
require_relative 'test_base_without_fixtures'

class ScfairOntologySemanticsValidatorTest < TestBaseWithoutFixtures
  test 'emits semantic subchecks without aggregate field checks' do
    field_values = { 'obs/cell_type_ontology_term_id' => ['CL:0000001'] }
    resolver = Minitest::Mock.new
    resolver.expect :exists?, true, ['CL:0000001']
    resolver.expect :descendant_of?, true, ['CL:0000001', 'CL:0000000']

    Scfair::OntologyLineageResolver.stub(:new, resolver) do
      result = Scfair::OntologySemanticsValidator.new(field_values: field_values, format: 'h5ad').call
      fields = result[:valid_checks].map { |check| check[:field] }

      refute_includes fields, 'ontology.semantics'
      refute_includes fields, 'ontology.semantics.cell_type_ontology_term_id'
      assert_includes fields, 'ontology.semantics.cell_type_ontology_term_id.existence'
      assert_includes fields, 'ontology.semantics.cell_type_ontology_term_id.allowed_terms'
      assert_includes fields, 'ontology.semantics.cell_type_ontology_term_id.banned_terms'
      assert_includes fields, 'ontology.semantics.cell_type_ontology_term_id.descendants'
      assert_includes fields, 'ontology.semantics.cell_type_ontology_term_id.special_values'
    end

    resolver.verify
  end

  test 'skips banned and descendant subchecks when rules do not define them' do
    field_values = { 'obs/disease_ontology_term_id' => ['MONDO:0000001'] }
    resolver = Minitest::Mock.new
    resolver.expect :exists?, true, ['MONDO:0000001']
    resolver.expect :descendant_of?, true, ['MONDO:0000001', 'MONDO:0000001']

    Scfair::OntologyLineageResolver.stub(:new, resolver) do
      result = Scfair::OntologySemanticsValidator.new(field_values: field_values, format: 'h5ad').call
      fields = result[:valid_checks].map { |check| check[:field] }

      assert_includes fields, 'ontology.semantics.disease_ontology_term_id.allowed_terms'
      assert_includes fields, 'ontology.semantics.disease_ontology_term_id.descendants'
      refute fields.any? { |field| field.end_with?('.banned_terms') && field.include?('disease_ontology_term_id') }
    end

    resolver.verify
  end

  test 'skips descendant checks for cellosaurus tissue terms' do
    field_values = { 'obs/tissue_ontology_term_id' => ['CVCL_0123'] }
    resolver = Minitest::Mock.new
    resolver.expect :exists?, true, ['CVCL_0123']

    Scfair::OntologyLineageResolver.stub(:new, resolver) do
      result = Scfair::OntologySemanticsValidator.new(field_values: field_values, format: 'h5ad').call
      refute result[:errors].any? { |entry| entry[:message].to_s.include?('must be under') }
      descendants = result[:valid_checks].find { |check| check[:field] == 'ontology.semantics.tissue_ontology_term_id.descendants' }
      assert_equal 'passed', descendants[:status]
    end

    resolver.verify
  end

  test 'uses cell type lineage rules for primary cell culture tissue terms' do
    field_values = {
      'obs/tissue_type' => ['primary cell culture'],
      'obs/tissue_ontology_term_id' => ['CL:0000084'],
      'obs/tissue' => ['T cell']
    }
    resolver = Minitest::Mock.new
    resolver.expect :exists?, true, ['CL:0000084']
    resolver.expect :descendant_of?, true, ['CL:0000084', 'CL:0000000']

    Scfair::OntologyLineageResolver.stub(:new, resolver) do
      result = Scfair::OntologySemanticsValidator.new(field_values: field_values, format: 'h5ad').call
      refute result[:errors].any? { |entry| entry[:message].to_s.include?('must be under UBERON:0001062') }
      descendants = result[:valid_checks].find { |check| check[:field] == 'ontology.semantics.tissue_ontology_term_id.descendants' }
      assert_equal 'passed', descendants[:status]
    end

    resolver.verify
  end

  test 'does not split extracted label pair tokens on the pair separator' do
    field_values = {
      'obs/cell_type_ontology_term_id' => %w[CL:0000037 CL:0008065],
      'obs/cell_type' => ['GABAergic neuron', 'hematopoietic stem cell'],
      'obs/cell_type_ontology_term_id#label_pairs' => [
        'CL:0000037 || hematopoietic stem cell',
        'CL:0008065 || GABAergic neuron'
      ]
    }
    resolver = Object.new
    resolver.define_singleton_method(:exists?) { |_id| true }
    resolver.define_singleton_method(:descendant_of?) { |_id, _root| true }

    term1 = Struct.new(:name).new('hematopoietic stem cell')
    term2 = Struct.new(:name).new('GABAergic neuron')
    lookup = {
      'CL:0000037' => term1,
      'CL:0008065' => term2
    }

    Scfair::OntologyLineageResolver.stub(:new, resolver) do
      CellOntologyTerm.stub(:active_original_by_identifier, ->(identifier) { lookup[identifier] }) do
        result = Scfair::OntologySemanticsValidator.new(field_values: field_values, format: 'h5ad').call

        refute result[:errors].any? { |entry| entry[:field].to_s.include?('label_pair') }
      end
    end
  end

  test 'ontology semantics skips obs label pair validation for fields in label_pairs' do
    field_values = {
      'obs/cell_type_ontology_term_id' => %w[CL:0000037 CL:0008065],
      'obs/cell_type' => ['GABAergic neuron', 'hematopoietic stem cell'],
      'obs/cell_type_ontology_term_id#label_pairs' => [
        'CL:0000037 || hematopoietic stem cell',
        'CL:0008065 || GABAergic neuron'
      ]
    }
    resolver = Object.new
    resolver.define_singleton_method(:exists?) { |_id| true }
    resolver.define_singleton_method(:descendant_of?) { |_id, _root| true }

    Scfair::OntologyLineageResolver.stub(:new, resolver) do
      result = Scfair::OntologySemanticsValidator.new(field_values: field_values, format: 'h5ad').call
      refute result[:valid_checks].any? { |check| check[:field].to_s.include?('label_pair') }
      refute result[:errors].any? { |entry| entry[:field].to_s.include?('label_pair') }
    end
  end

  test 'fails allowed_terms when term is obsolete in ontology DB' do
    obsolete_term = CellOntologyTerm.find_by(identifier: 'EFO:0009310', original: true)
    skip 'EFO:0009310 obsolete term not loaded; run load_ontologies' unless obsolete_term&.obsolete?
    skip 'active lookup still resolves obsolete term' if CellOntologyTerm.active_original_by_identifier('EFO:0009310')

    result = Scfair::OntologySemanticsValidator.new(
      field_values: { 'obs/assay_ontology_term_id' => ['EFO:0009310'] },
      format: 'h5ad'
    ).call
    allowed = result[:valid_checks].find { |check| check[:field] == 'ontology.semantics.assay_ontology_term_id.allowed_terms' }

    assert_equal 'failed', allowed[:status]
    assert result[:errors].any? { |entry| entry[:field] == 'ontology.semantics.assay_ontology_term_id.existence' }
    assert result[:errors].any? { |entry| entry[:message].include?('EFO:0009310') && entry[:message].include?('term not found in ontology DB') }
  end

  test 'passes existence when non-special ontology terms were checked successfully' do
    field_values = { 'obs/cell_type_ontology_term_id' => ['CL:0000001', 'unknown'] }
    resolver = Minitest::Mock.new
    resolver.expect :exists?, true, ['CL:0000001']
    resolver.expect :descendant_of?, true, ['CL:0000001', 'CL:0000000']

    Scfair::OntologyLineageResolver.stub(:new, resolver) do
      result = Scfair::OntologySemanticsValidator.new(field_values: field_values, format: 'h5ad').call
      existence = result[:valid_checks].find { |check| check[:field] == 'ontology.semantics.cell_type_ontology_term_id.existence' }

      assert_equal 'passed', existence[:status]
      assert_equal 'Ontology term existence checks passed', existence[:message]
    end

    resolver.verify
  end

  test 'passes allowed_terms for active replacement of obsolete assay term' do
    skip 'EFO:0009899 not loaded; run load_ontologies' unless CellOntologyTerm.active_original_by_identifier('EFO:0009899')

    result = Scfair::OntologySemanticsValidator.new(
      field_values: { 'obs/assay_ontology_term_id' => ['EFO:0009899'] },
      format: 'h5ad'
    ).call
    allowed = result[:valid_checks].find { |check| check[:field] == 'ontology.semantics.assay_ontology_term_id.allowed_terms' }

    assert_equal 'passed', allowed[:status]
    refute result[:errors].any? { |entry| entry[:field].to_s.include?('existence') }
  end

  test 'does not emit existence when only special values are present' do
    result = Scfair::OntologySemanticsValidator.new(
      field_values: { 'obs/cell_type_ontology_term_id' => %w[unknown na] },
      format: 'h5ad'
    ).call

    refute result[:valid_checks].any? { |check| check[:field] == 'ontology.semantics.cell_type_ontology_term_id.existence' }
    assert_empty result[:errors]
  end

  test 'ontology semantics does not validate obs label pairs from sorted unique lists' do
    field_values = {
      'obs/cell_type_ontology_term_id' => %w[CL:0000037 CL:0008065],
      'obs/cell_type' => ['GABAergic neuron', 'hematopoietic stem cell']
    }
    resolver = Object.new
    resolver.define_singleton_method(:exists?) { |_id| true }
    resolver.define_singleton_method(:descendant_of?) { |_id, _root| true }

    Scfair::OntologyLineageResolver.stub(:new, resolver) do
      result = Scfair::OntologySemanticsValidator.new(field_values: field_values, format: 'h5ad').call
      refute result[:errors].any? { |entry| entry[:message].to_s.include?('ID/label mismatch') }
    end
  end

  test 'sex allowed_terms rejects PATO terms outside valid_terms whitelist' do
    resolver = Minitest::Mock.new
    resolver.expect :exists?, true, ['PATO:0002301']

    Scfair::OntologyLineageResolver.stub(:new, resolver) do
      result = Scfair::OntologySemanticsValidator.new(
        field_values: { 'obs/sex_ontology_term_id' => ['PATO:0002301'] },
        format: 'h5ad'
      ).call

      allowed = result[:valid_checks].find { |check| check[:field] == 'ontology.semantics.sex_ontology_term_id.allowed_terms' }
      assert_equal 'failed', allowed[:status]
      assert result[:errors].any? { |entry| entry[:field] == 'ontology.semantics.sex_ontology_term_id.allowed_terms' }
    end

    resolver.verify
  end

  test 'sex allowed_terms passes for valid_terms and special values' do
    resolver = Minitest::Mock.new
    resolver.expect :exists?, true, ['PATO:0000384']

    Scfair::OntologyLineageResolver.stub(:new, resolver) do
      result = Scfair::OntologySemanticsValidator.new(
        field_values: { 'obs/sex_ontology_term_id' => ['PATO:0000384', 'unknown'] },
        format: 'h5ad'
      ).call

      allowed = result[:valid_checks].find { |check| check[:field] == 'ontology.semantics.sex_ontology_term_id.allowed_terms' }
      assert_equal 'passed', allowed[:status]
      assert_empty result[:errors]
    end

    resolver.verify
  end

  test 'sorted multi-value ordering checks each distinct entry independently' do
    field_values = {
      'obs/cell_type_ontology_term_id' => %w[CL:0002214 CL:0002211 CL:0000136 CL:0002320 CL:0002212]
    }
    resolver = Object.new
    resolver.define_singleton_method(:exists?) { |_id| true }
    resolver.define_singleton_method(:descendant_of?) { |_id, _root| true }

    Scfair::OntologyLineageResolver.stub(:new, resolver) do
      result = Scfair::OntologySemanticsValidator.new(field_values: field_values, format: 'h5ad').call

      refute result[:errors].any? { |entry| entry[:field].to_s.end_with?('.ordering') }
      ordering = result[:valid_checks].find { |check| check[:field] == 'ontology.semantics.cell_type_ontology_term_id.sorted_multi' }
      assert_equal 'passed', ordering[:status]
    end
  end

  test 'sorted multi-value ordering reports failing entry with expected order' do
    field_values = {
      'obs/cell_type_ontology_term_id' => ['CL:0000540 || CL:0000136', 'CL:0000001']
    }
    resolver = Object.new
    resolver.define_singleton_method(:exists?) { |_id| true }
    resolver.define_singleton_method(:descendant_of?) { |_id, _root| true }

    Scfair::OntologyLineageResolver.stub(:new, resolver) do
      result = Scfair::OntologySemanticsValidator.new(field_values: field_values, format: 'h5ad').call

      ordering_error = result[:errors].find { |entry| entry[:field] == 'ontology.semantics.cell_type_ontology_term_id.ordering' }
      assert ordering_error, 'expected ordering error'
      assert_includes ordering_error[:message], 'CL:0000540 || CL:0000136'
      assert_includes ordering_error[:message], 'CL:0000136 || CL:0000540'
      assert_includes ordering_error[:message], 'not sorted lexically'
    end
  end

  test 'sorted multi-value ordering reports duplicate terms in an entry' do
    field_values = {
      'obs/tissue_ontology_term_id' => ['UBERON:0002048 || UBERON:0002048']
    }
    resolver = Object.new
    resolver.define_singleton_method(:exists?) { |_id| true }
    resolver.define_singleton_method(:descendant_of?) { |_id, _root| true }

    Scfair::OntologyLineageResolver.stub(:new, resolver) do
      result = Scfair::OntologySemanticsValidator.new(field_values: field_values, format: 'h5ad').call

      ordering_error = result[:errors].find { |entry| entry[:field] == 'ontology.semantics.tissue_ontology_term_id.ordering' }
      assert ordering_error, 'expected ordering error'
      assert_includes ordering_error[:message], 'UBERON:0002048 || UBERON:0002048'
      assert_includes ordering_error[:message], 'duplicate term UBERON:0002048'
    end
  end

  # Resolver stub: every term exists; descendant_of? follows the listed [term, root] edges, and a
  # term is its own descendant (as OntologyLineageResolver).
  EdgeResolver = Struct.new(:edges) do
    def exists?(_term) = true
    def descendant_of?(term, root) = term == root || edges.include?([term, root])
  end

  # NCBI lineages for the organism_overrides clade keys (Drosophila melanogaster under Diptera 7147).
  TAXON_LINEAGES = { 7227 => [7227, 32351, 7215, 7214, 43746, 7147, 50557, 33208, 1] }.freeze
  TaxonLineageStub = Struct.new(:lineages) do
    def self_and_ancestors(tax_id) = lineages.fetch(tax_id.to_i, [tax_id.to_i])
  end

  def semantic_result(field_values, edges: [])
    NcbiTaxonomyLineageResolver.stub(:shared, TaxonLineageStub.new(TAXON_LINEAGES)) do
      Scfair::OntologyLineageResolver.stub(:new, EdgeResolver.new(edges)) do
        Scfair::OntologySemanticsValidator.new(field_values: field_values, format: 'h5ad').call
      end
    end
  end

  def field_errors(result, field_name)
    result[:errors].select { |entry| entry[:field].to_s.start_with?("ontology.semantics.#{field_name}.") }.map { |entry| entry[:message] }
  end

  test 'assay accepts spatial molecular profiling assays and rejects out-of-scope spatial assays' do
    xenium = semantic_result({ 'obs/assay_ontology_term_id' => ['EFO:0920126'] }, edges: [%w[EFO:0920126 EFO:0920105]])
    assert_empty field_errors(xenium, 'assay_ontology_term_id')

    out_of_scope = semantic_result(
      { 'obs/assay_ontology_term_id' => %w[EFO:0920109 EFO:0920114 EFO:0022858 EFO:0030029] },
      edges: [%w[EFO:0920109 EFO:0920105], %w[EFO:0920114 EFO:0920105], %w[EFO:0022858 EFO:0010961], %w[EFO:0022858 EFO:0002772],
              %w[EFO:0030029 EFO:0008994], %w[EFO:0008994 EFO:0002772]]
    )
    messages = field_errors(out_of_scope, 'assay_ontology_term_id')
    assert_includes messages, 'EFO:0920109: must not be under EFO:0920109'
    assert_includes messages, 'EFO:0920114: must not be under EFO:0920114'
    assert_includes messages, 'EFO:0022858: forbidden term for assay_ontology_term_id'
    assert_includes messages, 'EFO:0030029: must not be under EFO:0030029'
  end

  test 'cell type excludes WBbt:0006803 and its descendants for C. elegans only' do
    edges = [%w[WBbt:0006803 CL:0000000]]
    worm = semantic_result({ 'uns/organism_ontology_term_id' => ['NCBITaxon:6239'], 'obs/cell_type_ontology_term_id' => ['WBbt:0006803'] }, edges: edges)
    assert_includes field_errors(worm, 'cell_type_ontology_term_id'), 'WBbt:0006803: must not be under WBbt:0006803'

    no_organism = semantic_result({ 'obs/cell_type_ontology_term_id' => ['CL:0000540'] }, edges: [%w[CL:0000540 CL:0000000]])
    assert_empty field_errors(no_organism, 'cell_type_ontology_term_id')
  end

  test 'development stage accepts the taxon-specific roots in addition to UBERON:0000105' do
    human = semantic_result(
      { 'uns/organism_ontology_term_id' => ['NCBITaxon:9606'], 'obs/development_stage_ontology_term_id' => %w[HsapDv:0000095 UBERON:0000113] },
      edges: [%w[HsapDv:0000095 HsapDv:0000000], %w[UBERON:0000113 UBERON:0000105]]
    )
    assert_empty field_errors(human, 'development_stage_ontology_term_id')

    mouse = semantic_result(
      { 'uns/organism_ontology_term_id' => ['NCBITaxon:10090'], 'obs/development_stage_ontology_term_id' => ['MmusDv:0000110'] },
      edges: [%w[MmusDv:0000110 MmusDv:0000000]]
    )
    assert_empty field_errors(mouse, 'development_stage_ontology_term_id')

    # Without the human override, an HsapDv term outside UBERON:0000105 fails.
    other = semantic_result(
      { 'uns/organism_ontology_term_id' => ['NCBITaxon:10090'], 'obs/development_stage_ontology_term_id' => ['HsapDv:0000095'] },
      edges: [%w[HsapDv:0000095 HsapDv:0000000]]
    )
    assert_includes field_errors(other, 'development_stage_ontology_term_id').join, 'HsapDv:0000095: must be under'
  end

  test 'development stage applies the zebrafish, fly and worm roots and their exclusions' do
    fish = semantic_result(
      { 'uns/organism_ontology_term_id' => ['NCBITaxon:7955'], 'obs/development_stage_ontology_term_id' => %w[ZFS:0000000 ZFS:0000001] },
      edges: [%w[ZFS:0000001 ZFS:0100000], %w[ZFS:0000000 ZFS:0100000]]
    )
    assert_equal ['ZFS:0000000: forbidden term for development_stage_ontology_term_id'], field_errors(fish, 'development_stage_ontology_term_id')

    fly = semantic_result(
      { 'uns/organism_ontology_term_id' => ['NCBITaxon:7227'], 'obs/development_stage_ontology_term_id' => %w[FBdv:00005369 FBdv:00007012] },
      edges: [%w[FBdv:00005369 FBdv:00005259], %w[FBdv:00007012 UBERON:0000105]]
    )
    assert_equal ['FBdv:00007012: forbidden term for development_stage_ontology_term_id'], field_errors(fly, 'development_stage_ontology_term_id')

    worm = semantic_result(
      { 'uns/organism_ontology_term_id' => ['NCBITaxon:6239'], 'obs/development_stage_ontology_term_id' => %w[WBls:0000024 WBls:0000669] },
      edges: [%w[WBls:0000024 WBls:0000804]]
    )
    assert_empty field_errors(worm, 'development_stage_ontology_term_id')
  end

  test 'development stage excludes death stage' do
    result = semantic_result({ 'obs/development_stage_ontology_term_id' => ['UBERON:0000071'] }, edges: [%w[UBERON:0000071 UBERON:0000105]])

    assert_includes field_errors(result, 'development_stage_ontology_term_id'), 'UBERON:0000071: must not be under UBERON:0000071'
  end

  test 'tissue rejects cells and whole organisms of a given sex in the tissue branch' do
    result = semantic_result(
      { 'obs/tissue_type' => ['tissue'], 'obs/tissue_ontology_term_id' => %w[CL:0000540 UBERON:0002048 UBERON:0003100 WBbt:0007849] },
      edges: [%w[CL:0000540 CL:0000000], %w[CL:0000540 UBERON:0001062], %w[UBERON:0002048 UBERON:0001062],
              %w[UBERON:0003100 UBERON:0001062], %w[WBbt:0007849 UBERON:0001062]]
    )
    messages = field_errors(result, 'tissue_ontology_term_id')
    assert_includes messages, 'CL:0000540: must not be under CL:0000000'
    assert_includes messages, 'UBERON:0003100: forbidden term for tissue_ontology_term_id'
    assert_includes messages, 'WBbt:0007849: forbidden term for tissue_ontology_term_id'
    refute messages.any? { |message| message.start_with?('UBERON:0002048') }
  end

  test 'tissue may be "unknown" only when tissue_type is primary cell culture' do
    culture = semantic_result({ 'obs/tissue_type' => ['primary cell culture'], 'obs/tissue_ontology_term_id' => ['unknown'] })
    assert_empty field_errors(culture, 'tissue_ontology_term_id')

    culture_na = semantic_result({ 'obs/tissue_type' => ['primary cell culture'], 'obs/tissue_ontology_term_id' => ['na'] })
    assert_includes field_errors(culture_na, 'tissue_ontology_term_id').join, 'na: must be under CL:0000000'

    tissue = semantic_result({ 'obs/tissue_type' => ['tissue'], 'obs/tissue_ontology_term_id' => ['unknown'] })
    assert_includes field_errors(tissue, 'tissue_ontology_term_id').join, 'unknown: must be under UBERON:0001062'
  end

  test 'disease PATO:0000461 is valid only on its own' do
    edges = [%w[MONDO:0005015 MONDO:0000001]]
    alone = semantic_result({ 'obs/disease_ontology_term_id' => %w[PATO:0000461 MONDO:0005015] }, edges: edges)
    assert_empty field_errors(alone, 'disease_ontology_term_id')

    combined = semantic_result({ 'obs/disease_ontology_term_id' => ['MONDO:0005015 || PATO:0000461'] }, edges: edges)
    allowed = combined[:valid_checks].find { |check| check[:field] == 'ontology.semantics.disease_ontology_term_id.allowed_terms' }
    assert_equal 'failed', allowed[:status]
    assert_includes field_errors(combined, 'disease_ontology_term_id').join, 'PATO:0000461 must be the only term'
  end

  test 'pooled sex values must be sorted and unique' do
    ok = semantic_result({ 'obs/sex_ontology_term_id' => ['PATO:0000383 || PATO:0000384', 'na'] })
    assert_empty field_errors(ok, 'sex_ontology_term_id')

    bad = semantic_result({ 'obs/sex_ontology_term_id' => ['PATO:0000384 || PATO:0000383', 'PATO:0000383 || PATO:0000383'] })
    ordering = bad[:errors].find { |entry| entry[:field] == 'ontology.semantics.sex_ontology_term_id.ordering' }
    assert ordering, 'expected ordering error'
    assert_includes ordering[:message], 'not sorted lexically'
    assert_includes ordering[:message], 'duplicate term PATO:0000383'
  end
end
