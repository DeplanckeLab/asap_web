# frozen_string_literal: true

require 'minitest/mock'
require_relative 'test_base_without_fixtures'

class ScfairOntologySemanticsValidatorTest < TestBaseWithoutFixtures
  Check = Scfair::OntologyLineageResolver::Check

  # Resolver stub: every term exists and every descent holds.
  def always_descendant_resolver
    resolver = Object.new
    resolver.define_singleton_method(:exists?) { |_id| true }
    resolver.define_singleton_method(:check) { |_id, _root, include_self: false| Check.new(:yes, nil) }
    resolver
  end

  test 'emits semantic subchecks without aggregate field checks' do
    field_values = { 'obs/cell_type_ontology_term_id' => ['CL:0000001'] }
    resolver = Minitest::Mock.new
    resolver.expect :exists?, true, ['CL:0000001']
    resolver.expect :check, Check.new(:yes, nil), ['CL:0000001', 'CL:0000000'], include_self: false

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

  test 'label pairs compare with the stored term name stripped' do
    validator = Scfair::OntologySemanticsValidator.new(field_values: {}, format: 'h5ad')
    term = Struct.new(:name).new(' HeLa')

    CellOntologyTerm.stub(:active_original_by_identifier, ->(_identifier) { term }) do
      assert_nil validator.send(:validate_label_for_identifier, 'tissue_ontology_term_id', 'CVCL_0030', 'HeLa', [])
      error = validator.send(:validate_label_for_identifier, 'tissue_ontology_term_id', 'CVCL_0030', 'Hela', [])
      refute_nil error
      refute_includes error[:error][:message], ' HeLa'
    end
  end

  test 'skips banned and descendant subchecks when rules do not define them' do
    result = semantic_result({ 'obs/disease_ontology_term_id' => ['MONDO:0005015'] }, edges: [%w[MONDO:0005015 MONDO:0000001]])
    fields = result[:valid_checks].map { |check| check[:field] }

    assert_includes fields, 'ontology.semantics.disease_ontology_term_id.allowed_terms'
    assert_includes fields, 'ontology.semantics.disease_ontology_term_id.descendants'
    refute fields.any? { |field| field.end_with?('.banned_terms') && field.include?('disease_ontology_term_id') }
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
    resolver.expect :check, Check.new(:yes, nil), ['CL:0000084', 'CL:0000000'], include_self: false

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
    resolver = always_descendant_resolver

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
    resolver = always_descendant_resolver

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
    resolver.expect :check, Check.new(:yes, nil), ['CL:0000001', 'CL:0000000'], include_self: false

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
    resolver = always_descendant_resolver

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
    resolver = always_descendant_resolver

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
    resolver = always_descendant_resolver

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
    resolver = always_descendant_resolver

    Scfair::OntologyLineageResolver.stub(:new, resolver) do
      result = Scfair::OntologySemanticsValidator.new(field_values: field_values, format: 'h5ad').call

      ordering_error = result[:errors].find { |entry| entry[:field] == 'ontology.semantics.tissue_ontology_term_id.ordering' }
      assert ordering_error, 'expected ordering error'
      assert_includes ordering_error[:message], 'UBERON:0002048 || UBERON:0002048'
      assert_includes ordering_error[:message], 'duplicate term UBERON:0002048'
    end
  end

  # Resolver stub: every term exists; check follows the listed [term, root] edges ("unknown" ones are
  # not verifiable), and a root is its own descendant only with include_self (as OntologyLineageResolver).
  EdgeResolver = Struct.new(:edges, :unknown) do
    def exists?(_term) = true

    def check(term, root, include_self: false)
      status = if term == root then include_self ? :yes : :no
               elsif Array(unknown).include?([term, root]) then :unknown
               elsif edges.include?([term, root]) then :yes
               else :no
               end
      Scfair::OntologyLineageResolver::Check.new(status, status == :unknown ? "lineage of #{root} not available" : nil)
    end
  end

  # NCBI lineages for the organism_overrides clade keys (Drosophila melanogaster under Diptera 7147).
  TAXON_LINEAGES = {
    7227 => [7227, 32351, 7215, 7214, 43746, 7147, 50557, 33208, 1],                # Drosophila melanogaster
    6239 => [6239, 6237, 6243, 55885, 6236, 6231, 33208, 1],                        # Caenorhabditis elegans
    6279 => [6279, 6278, 6296, 6295, 6274, 6236, 6231, 33208, 1],                   # Brugia malayi (Nematoda)
    6183 => [6183, 6181, 31245, 6179, 6178, 6157, 33208, 1],                        # Schistosoma mansoni (Platyhelminthes)
    10116 => [10116, 10114, 9989, 40674, 7742, 33208, 1],                           # Rattus norvegicus
    8355 => [8355, 8353, 8352, 8342, 7742, 33208, 1]                                # Xenopus laevis
  }.freeze
  TaxonLineageStub = Struct.new(:lineages) do
    def self_and_ancestors(tax_id) = lineages.fetch(tax_id.to_i, [tax_id.to_i])
  end

  def semantic_result(field_values, edges: [], unknown: [])
    NcbiTaxonomyLineageResolver.stub(:shared, TaxonLineageStub.new(TAXON_LINEAGES)) do
      Scfair::OntologyLineageResolver.stub(:new, EdgeResolver.new(edges, unknown)) do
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
      edges: [%w[WBls:0000024 WBls:0000075], %w[WBls:0000669 WBls:0000075]]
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
    assert_includes messages, 'UBERON:0003100: must not be under UBERON:0003100'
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

  # Special values stand alone (schema clarification, release review B7): "unknown" and "na" are the whole value.
  test 'special values are never a term of a pooled value' do
    result = semantic_result({
                               'obs/sex_ontology_term_id' => ['PATO:0000383 || unknown', 'na || PATO:0000384'],
                               'obs/cell_type_ontology_term_id' => ['CL:0000540 || unknown'],
                               'obs/development_stage_ontology_term_id' => ['na || unknown'],
                               'obs/self_reported_ethnicity_ontology_term_id' => ['HANCESTRO:0005 || unknown'],
                               'obs/tissue_type' => ['tissue'],
                               'obs/tissue_ontology_term_id' => ['UBERON:0002048 || unknown']
                             }, edges: [%w[CL:0000540 CL:0000000], %w[UBERON:0002048 UBERON:0001062], %w[HANCESTRO:0005 HANCESTRO:0601]])
    %w[sex_ontology_term_id cell_type_ontology_term_id development_stage_ontology_term_id
       self_reported_ethnicity_ontology_term_id tissue_ontology_term_id].each do |field|
      assert(field_errors(result, field).any? { |message| message.include?('must be the only term of the value') },
             "#{field}: #{field_errors(result, field).inspect}")
    end
    assert_includes field_errors(result, 'sex_ontology_term_id').join,
                    'unknown must be the only term of the value, not combined with other terms ("PATO:0000383 || unknown")'
  end

  test 'pooled sexes of allowed terms pass for any organism; plants pool their PATO terms' do
    # Homo sapiens, C. elegans, Arabidopsis (Viridiplantae), Porifera and Ctenophora.
    %w[NCBITaxon:9606 NCBITaxon:6239 NCBITaxon:3702 NCBITaxon:6040 NCBITaxon:10197].each do |organism|
      result = semantic_result({ 'uns/organism_ontology_term_id' => [organism],
                                 'obs/sex_ontology_term_id' => ['PATO:0000384 || PATO:0001340', 'PATO:0000383 || PATO:0000384'] })
      assert_empty field_errors(result, 'sex_ontology_term_id'), organism
    end
  end

  # G3: "the most accurate descendant of X" excludes X itself (schema.md "Descendants and
  # cross-referenced terms": X itself is included only where the text says so).
  test 'validation roots are not valid values themselves' do
    cell = semantic_result({ 'obs/cell_type_ontology_term_id' => %w[CL:0000000 CL:0000540] }, edges: [%w[CL:0000540 CL:0000000]])
    assert_equal ['CL:0000000: must be a descendant of CL:0000000, not a root itself'], field_errors(cell, 'cell_type_ontology_term_id')

    tissue = semantic_result({ 'obs/tissue_type' => ['tissue'], 'obs/tissue_ontology_term_id' => ['UBERON:0001062'] })
    assert_includes field_errors(tissue, 'tissue_ontology_term_id'), 'UBERON:0001062: must be a descendant of UBERON:0001062, not a root itself'

    assay = semantic_result({ 'obs/assay_ontology_term_id' => ['EFO:0002772'] })
    assert_includes field_errors(assay, 'assay_ontology_term_id').join, 'EFO:0002772: must be a descendant of'

    ethnicity = semantic_result({ 'obs/self_reported_ethnicity_ontology_term_id' => ['HANCESTRO:0601'] })
    assert_includes field_errors(ethnicity, 'self_reported_ethnicity_ontology_term_id').join, 'HANCESTRO:0601: must be a descendant of'
  end

  test 'disease accepts MONDO:0021178 itself but not MONDO:0000001 itself' do
    injury = semantic_result({ 'obs/disease_ontology_term_id' => ['MONDO:0021178'] })
    assert_empty field_errors(injury, 'disease_ontology_term_id')

    disease = semantic_result({ 'obs/disease_ontology_term_id' => ['MONDO:0000001'] })
    assert_includes field_errors(disease, 'disease_ontology_term_id').join, 'MONDO:0000001: must be a descendant of'
  end

  test 'include_roots: true accepts a root itself' do
    rules = Scfair::Rules.semantic_rules_for('cell_type_ontology_term_id').merge(include_roots: true)
    Scfair::OntologySemanticRules.stub(:rules_for, ->(field, organism: nil) { field == 'cell_type_ontology_term_id' ? rules : Scfair::Rules.semantic_rules_for(field, organism: organism) }) do
      result = semantic_result({ 'obs/cell_type_ontology_term_id' => ['CL:0000000'] })
      assert_empty field_errors(result, 'cell_type_ontology_term_id')
    end
  end

  # D1 / O2: the taxon-specific stage roots are strict too. Round 3, decision 1: HsapDv:0000000 and the
  # other root equivalents (collected-metazoan: genus UBERON:0000105 in a taxon) are rejected even
  # though they descend from UBERON:0000105 through that genus.
  test 'development stage roots are not valid themselves, not even through another root' do
    human_root_only = semantic_result(
      { 'uns/organism_ontology_term_id' => ['NCBITaxon:9606'], 'obs/development_stage_ontology_term_id' => ['HsapDv:0000000'] }
    )
    assert_includes field_errors(human_root_only, 'development_stage_ontology_term_id').join, 'HsapDv:0000000: must be a descendant of'

    human_genus = semantic_result(
      { 'uns/organism_ontology_term_id' => ['NCBITaxon:9606'], 'obs/development_stage_ontology_term_id' => ['HsapDv:0000000'] },
      edges: [%w[HsapDv:0000000 UBERON:0000105]]
    )
    assert_equal ['HsapDv:0000000: forbidden term for development_stage_ontology_term_id'],
                 field_errors(human_genus, 'development_stage_ontology_term_id')

    %w[ZFS:0100000 FBdv:00005259 FBdv:00007011 FBdv:00007022 FBdv:00007023 WBls:0000075 WBls:0000075 UBERON:0000105]
      .zip(%w[NCBITaxon:7955 NCBITaxon:7227 NCBITaxon:7227 NCBITaxon:7227 NCBITaxon:7227 NCBITaxon:6239 NCBITaxon:6279 NCBITaxon:9606]).each do |root, organism|
      result = semantic_result({ 'uns/organism_ontology_term_id' => [organism], 'obs/development_stage_ontology_term_id' => [root] })
      assert_includes field_errors(result, 'development_stage_ontology_term_id').join, "#{root}: must be a descendant of", root
    end
  end

  # Round 3, decision 1: the 26 root equivalents of UBERON:0000105 are rejected exactly; their
  # descendants stay valid.
  test 'development stage rejects the root equivalents of UBERON:0000105 and accepts their descendants' do
    human = semantic_result(
      { 'uns/organism_ontology_term_id' => ['NCBITaxon:9606'], 'obs/development_stage_ontology_term_id' => %w[HsapDv:0000000 HsapDv:0000087] },
      edges: [%w[HsapDv:0000000 UBERON:0000105], %w[HsapDv:0000087 HsapDv:0000000], %w[HsapDv:0000087 UBERON:0000105]]
    )
    assert_equal ['HsapDv:0000000: forbidden term for development_stage_ontology_term_id'],
                 field_errors(human, 'development_stage_ontology_term_id')

    rat = semantic_result(
      { 'uns/organism_ontology_term_id' => ['NCBITaxon:10116'], 'obs/development_stage_ontology_term_id' => %w[RnorDv:0000000 RnorDv:0000003] },
      edges: [%w[RnorDv:0000000 UBERON:0000105], %w[RnorDv:0000003 RnorDv:0000000], %w[RnorDv:0000003 UBERON:0000105]]
    )
    assert_equal ['RnorDv:0000000: forbidden term for development_stage_ontology_term_id'],
                 field_errors(rat, 'development_stage_ontology_term_id')

    xenopus = semantic_result(
      { 'uns/organism_ontology_term_id' => ['NCBITaxon:8355'], 'obs/development_stage_ontology_term_id' => %w[XAO:0000437 XAO:1000000 XAO:1000020] },
      edges: [%w[XAO:1000000 UBERON:0000105], %w[XAO:0000437 XAO:1000000], %w[XAO:0000437 UBERON:0000105], %w[XAO:0000437 UBERON:0000071],
              %w[XAO:1000020 XAO:1000000], %w[XAO:1000020 UBERON:0000105]]
    )
    messages = field_errors(xenopus, 'development_stage_ontology_term_id')
    assert_includes messages, 'XAO:0000437: must not be under UBERON:0000071'
    assert_includes messages, 'XAO:1000000: forbidden term for development_stage_ontology_term_id'
    refute messages.any? { |message| message.start_with?('XAO:1000020') }
  end

  # Round 3, decision 3: the FBdv embryonic cycle roots (descendants only) for Diptera.
  test 'development stage accepts FBdv embryonic cycles for Diptera' do
    fly = semantic_result(
      { 'uns/organism_ontology_term_id' => ['NCBITaxon:7227'], 'obs/development_stage_ontology_term_id' => ['FBdv:00005292'] },
      edges: [%w[FBdv:00005292 FBdv:00007011]]
    )
    assert_empty field_errors(fly, 'development_stage_ontology_term_id')

    # Outside Diptera the FBdv roots do not apply.
    mouse = semantic_result(
      { 'uns/organism_ontology_term_id' => ['NCBITaxon:10090'], 'obs/development_stage_ontology_term_id' => ['FBdv:00005292'] },
      edges: [%w[FBdv:00005292 FBdv:00007011]]
    )
    assert_includes field_errors(mouse, 'development_stage_ontology_term_id').join, 'FBdv:00005292: must be under'
  end

  # Round 3, decision 4: WBls for Nematoda and Platyhelminthes, root WBls:0000075 (descendants only).
  test 'development stage accepts WBls stages for nematodes and flatworms only' do
    brugia = semantic_result(
      { 'uns/organism_ontology_term_id' => ['NCBITaxon:6279'], 'obs/development_stage_ontology_term_id' => ['WBls:0000081'] },
      edges: [%w[WBls:0000081 WBls:0000075]]
    )
    assert_empty field_errors(brugia, 'development_stage_ontology_term_id')

    schistosoma = semantic_result(
      { 'uns/organism_ontology_term_id' => ['NCBITaxon:6183'], 'obs/development_stage_ontology_term_id' => ['WBls:0000709'] },
      edges: [%w[WBls:0000709 WBls:0000075]]
    )
    assert_empty field_errors(schistosoma, 'development_stage_ontology_term_id')

    worm_root_equivalent = semantic_result(
      { 'uns/organism_ontology_term_id' => ['NCBITaxon:6239'], 'obs/development_stage_ontology_term_id' => ['WBls:0000002'] },
      edges: [%w[WBls:0000002 WBls:0000075], %w[WBls:0000002 UBERON:0000105]]
    )
    assert_equal ['WBls:0000002: forbidden term for development_stage_ontology_term_id'],
                 field_errors(worm_root_equivalent, 'development_stage_ontology_term_id')

    mouse = semantic_result(
      { 'uns/organism_ontology_term_id' => ['NCBITaxon:10090'], 'obs/development_stage_ontology_term_id' => ['WBls:0000709'] },
      edges: [%w[WBls:0000709 WBls:0000075]]
    )
    assert_includes field_errors(mouse, 'development_stage_ontology_term_id').join, 'WBls:0000709: must be under'
  end

  # O7: female/male/hermaphroditic organism and their is_a descendants (sexed whole organisms) are
  # rejected in the tissue branch; ovary, only part_of female organism, is a valid tissue.
  test 'tissue rejects sexed organisms and their is_a descendants, not their parts' do
    edges = [%w[FBbt:00007011 UBERON:0003100], %w[FBbt:00007011 UBERON:0001062], %w[UBERON:0010895 UBERON:0007197],
             %w[UBERON:0010895 UBERON:0001062], %w[UBERON:0000992 UBERON:0001062], %w[ZFA:0000242 UBERON:0003101],
             %w[ZFA:0000242 UBERON:0001062]]
    result = semantic_result(
      { 'uns/organism_ontology_term_id' => ['NCBITaxon:7227'], 'obs/tissue_type' => ['tissue'],
        'obs/tissue_ontology_term_id' => %w[FBbt:00007011 UBERON:0000992 UBERON:0010895 ZFA:0000242] },
      edges: edges
    )
    messages = field_errors(result, 'tissue_ontology_term_id')
    assert_includes messages, 'FBbt:00007011: must not be under UBERON:0003100'
    assert_includes messages, 'UBERON:0010895: must not be under UBERON:0007197'
    assert_includes messages, 'ZFA:0000242: must not be under UBERON:0003101'
    refute messages.any? { |message| message.start_with?('UBERON:0000992') }

    culture = semantic_result({ 'obs/tissue_type' => ['primary cell culture'], 'obs/tissue_ontology_term_id' => ['CL:0000540'] },
                              edges: [%w[CL:0000540 CL:0000000]])
    assert_empty field_errors(culture, 'tissue_ontology_term_id')
  end

  # Decision 8: a descent ASAP cannot compute is a warning "not verified", neither a pass nor an error.
  test 'an unverifiable descent is a not-verified warning' do
    result = semantic_result({ 'obs/cell_type_ontology_term_id' => ['CL:0000540'] }, unknown: [%w[CL:0000540 CL:0000000]])

    assert_empty field_errors(result, 'cell_type_ontology_term_id')
    descendants = result[:valid_checks].find { |check| check[:field] == 'ontology.semantics.cell_type_ontology_term_id.descendants' }
    assert_equal 'warning', descendants[:status]
    warning = result[:warnings].find { |entry| entry[:field] == 'ontology.semantics.cell_type_ontology_term_id.descendants' }
    assert_includes warning[:message], 'Not verified: descent from the validation roots of 1 term (CL:0000540)'
    assert_includes warning[:message], 'lineage of CL:0000000 not available'
  end

  test 'an unverifiable forbidden branch is a not-verified warning' do
    result = semantic_result({ 'obs/tissue_type' => ['tissue'], 'obs/tissue_ontology_term_id' => ['UBERON:0002048'] },
                             edges: [%w[UBERON:0002048 UBERON:0001062]], unknown: [%w[UBERON:0002048 HAO:0000013]])

    assert_empty field_errors(result, 'tissue_ontology_term_id')
    banned = result[:valid_checks].find { |check| check[:field] == 'ontology.semantics.tissue_ontology_term_id.banned_terms' }
    assert_equal 'warning', banned[:status]
    assert_includes banned[:message], 'HAO:0000013'
  end

  test 'a term of an ontology ASAP does not load is not verified instead of not found' do
    resolver = EdgeResolver.new([], [])
    resolver.define_singleton_method(:exists?) { |term| !term.start_with?('ZFS:') }
    resolver.define_singleton_method(:ontology_loaded_for?) { |_term| false }

    result = NcbiTaxonomyLineageResolver.stub(:shared, TaxonLineageStub.new(TAXON_LINEAGES)) do
      Scfair::OntologyLineageResolver.stub(:new, resolver) do
        Scfair::OntologySemanticsValidator.new(
          field_values: { 'uns/organism_ontology_term_id' => ['NCBITaxon:7955'], 'obs/development_stage_ontology_term_id' => ['ZFS:0000050'] },
          format: 'h5ad'
        ).call
      end
    end

    assert_empty field_errors(result, 'development_stage_ontology_term_id')
    existence = result[:valid_checks].find { |check| check[:field] == 'ontology.semantics.development_stage_ontology_term_id.existence' }
    assert_equal 'warning', existence[:status]
    assert_includes existence[:message], 'the ZFS ontology is not loaded in ASAP'
  end
end
