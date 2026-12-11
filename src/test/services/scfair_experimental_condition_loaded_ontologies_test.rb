# frozen_string_literal: true

require_relative 'test_base_without_fixtures'
require 'rake'
require 'tmpdir'

# EFO and PECO condition terms against the releases loaded in ASAP (user decision of 11 Dec 2026, "Error for all
# three"): as for CHEBI, a term missing from its loaded ontology is an error (unknown, obsolete naming its
# replacement, secondary naming its primary entry); it is "not verified" only when the ontology is not loaded at all
# (maintainer decision 8). The ontologies are small slices loaded with rake load_ontologies: real IDs, names and is_a
# links (EFO, PECO release 2025-12-02, checked in OLS on 11 Dec 2026), the chains cut at the top. Constructed for the
# tests: EFO:9999998 and PECO:9999998 (obsolete, replaced_by), and EFO:9999997 (an alt_id of EFO:0002757).
class ScfairExperimentalConditionLoadedOntologiesTest < TestBaseWithoutFixtures
  COLUMNS = %w[experimental_condition_ontology_term_id experimental_condition perturbation_types].freeze
  KEY = Scfair::ObsCombinations::KEY
  RESTORED = %w[name format file_url obsolete latest_version obo_format_version isa_lineage_version].freeze
  ONTOLOGIES = {
    'EFO' => ['Experimental Factor Ontology', 'http://www.ebi.ac.uk/efo/efo.obo'],
    'PECO' => ['Plant Experimental Conditions Ontology', 'http://purl.obolibrary.org/obo/peco.obo']
  }.freeze

  EFO_OBO = <<~OBO
    format-version: 1.2
    date: 15:11:2026 10:00
    ontology: efo

    [Term]
    id: EFO:0000001
    name: experimental factor

    [Term]
    id: EFO:0000355
    name: clinical treatment protocol

    [Term]
    id: EFO:0002755
    name: diet
    is_a: EFO:0000355 ! clinical treatment protocol

    [Term]
    id: EFO:0002756
    name: fasting

    [Term]
    id: EFO:0002757
    name: high fat diet
    alt_id: EFO:9999997
    is_a: EFO:0002755 ! diet

    [Term]
    id: EFO:0001702
    name: temperature

    [Term]
    id: EFO:9999998
    name: obsolete constructed diet
    is_obsolete: true
    replaced_by: EFO:0002757
  OBO

  PECO_OBO = <<~OBO
    format-version: 1.2
    data-version: peco/releases/2025-12-02
    ontology: peco

    [Term]
    id: PECO:0007359
    name: plant experimental condition

    [Term]
    id: PECO:0001001
    name: plant exposure
    is_a: PECO:0007359 ! plant experimental condition

    [Term]
    id: PECO:0007191
    name: abiotic plant exposure
    is_a: PECO:0001001 ! plant exposure

    [Term]
    id: PECO:0007189
    name: chemical exposure
    is_a: PECO:0007191 ! abiotic plant exposure

    [Term]
    id: PECO:0007167
    name: pesticide exposure
    is_a: PECO:0007189 ! chemical exposure

    [Term]
    id: PECO:0007183
    name: herbicide exposure
    is_a: PECO:0007167 ! pesticide exposure

    [Term]
    id: PECO:9999998
    name: obsolete constructed exposure
    is_obsolete: true
    replaced_by: PECO:0007183
  OBO

  # The test database may hold EFO and PECO rows copied from development (bin/setup-test-db copies cell_ontologies,
  # not their terms): they are used and restored. Their terms are the slices', deleted in teardown.
  setup do
    rows = ONTOLOGIES.keys.index_with { |tag| CellOntology.where(tag: tag).to_a }
    rows.each do |tag, found|
      skip "several #{tag} ontologies in the test database" if found.size > 1
      skip "#{tag} terms are loaded in the test database" if found.any? && CellOntologyTerm.where(cell_ontology_id: found.first.id).exists?
    end

    # Only now: teardown deletes the terms of these rows.
    @ontologies = {}
    @restore = {}
    rows.each do |tag, found|
      name, file_url = ONTOLOGIES[tag]
      @restore[tag] = found.first&.attributes&.slice(*RESTORED)
      ontology = found.first || CellOntology.create!(tag: tag, name: name, format: 'obo', file_url: file_url)
      ontology.update_columns(format: 'obo', obsolete: false, latest_version: nil, obo_format_version: nil,
                              isa_lineage_version: nil)
      @ontologies[tag] = ontology
    end
  end

  teardown do
    (@ontologies || {}).each do |tag, ontology|
      CellOntologyTerm.where(cell_ontology_id: ontology.id).delete_all
      @restore[tag] ? ontology.update_columns(@restore[tag]) : ontology.destroy!
    end
  end

  def load!(tag, text)
    ontology = @ontologies.fetch(tag)
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, 'ontologies'))
      File.write(File.join(dir, 'ontologies', "#{ontology.id}.obo"), text)
      run_rake('load_ontologies', 'DATA_DIR' => dir, 'SKIP_DOWNLOAD' => '1', 'ONTOLOGY_TAG' => tag)
    end
    AsapData::OntologyIsaLineage.compute_for_ontology!(ontology.reload)
  end

  def run_rake(name, env)
    Rails.application.load_tasks unless Rake::Task.task_defined?(name)
    saved = env.keys.index_with { |key| ENV[key] }
    env.each { |key, value| ENV[key] = value }
    task = Rake::Task[name]
    task.reenable
    capture_io { task.invoke }.first
  ensure
    saved&.each { |key, value| ENV[key] = value }
  end

  # rows: [id, label, perturbation_types, n_cells] per combination of the extract.
  def validate(rows, organism: 'NCBITaxon:10090')
    values = {
      Scfair::Rules.metadata_column_list_key('obs') => COLUMNS,
      'uns/organism_ontology_term_id' => [organism],
      'obs/experimental_condition_ontology_term_id' => rows.map(&:first).uniq,
      'obs/experimental_condition' => rows.map { |row| row[1] }.uniq,
      'obs/perturbation_types' => rows.map { |row| row[2] }.uniq,
      KEY => { 'experimental_condition' => { 'columns' => COLUMNS, 'rows' => rows } }
    }
    Scfair::ExperimentalConditionValidator.new(field_values: values, format: 'h5ad').call
  end

  def check(result, name)
    result[:valid_checks].find { |entry| entry[:field] == "obs.experimental_condition.#{name}" }
  end

  test 'EFO terms missing from the loaded EFO are errors: unknown, obsolete, secondary' do
    load!('EFO', EFO_OBO)
    assert_equal 7, CellOntologyTerm.where(cell_ontology_id: @ontologies['EFO'].id).count

    ok = validate([['EFO:0002757', 'high fat diet', 'diet', 2], ['EFO:0001702', 'temperature', 'temperature', 1],
                   ['EFO:0002756', 'fasting', 'diet', 1]])
    assert_equal 'passed', check(ok, 'terms')[:status], ok[:errors].inspect
    assert_equal 'passed', check(ok, 'label_values')[:status], ok[:errors].inspect

    missing = validate([['EFO:9999999', 'x', 'diet', 1], ['EFO:9999998', 'x', 'diet', 1],
                        ['EFO:9999997', 'x', 'diet', 1], ['EFO:0000001', 'experimental factor', 'no perturbations', 1]])
    terms = check(missing, 'terms')
    assert_equal 'failed', terms[:status]
    assert_includes terms[:message], 'EFO:9999999 is not an EFO term (EFO release 2026-11-15 loaded in ASAP)'
    assert_includes terms[:message], 'EFO:9999998 is an obsolete EFO term (replaced by EFO:0002757)'
    assert_includes terms[:message], 'EFO:9999997 is a secondary EFO ID, merged into EFO:0002757 (use EFO:0002757)'
    assert_includes terms[:message], 'EFO:0000001: EFO terms must be diet'
    refute_match(/not verified/, terms[:message])
    assert_equal 'passed', check(missing, 'label_values')[:status], 'names of terms the terms check rejects are not compared'
    assert_equal 'passed', check(missing, 'perturbation_type_derivation')[:status], 'the term is reported once'
  end

  test 'PECO terms missing from the loaded PECO are errors: unknown, obsolete' do
    load!('PECO', PECO_OBO)
    plant = 'NCBITaxon:33090'

    ok = validate([['PECO:0007183', 'herbicide exposure', 'chemical', 2], ['na', 'na', 'no perturbations', 1]], organism: plant)
    assert_equal 'passed', check(ok, 'plant_condition_terms')[:status], ok[:errors].inspect
    assert_equal 'passed', check(ok, 'label_values')[:status], ok[:errors].inspect

    missing = validate([['PECO:9999999', 'x', 'chemical', 1], ['PECO:9999998', 'x', 'chemical', 1],
                        ['PECO:0007359', 'plant experimental condition', 'chemical', 1]], organism: plant)
    plant_check = check(missing, 'plant_condition_terms')
    assert_equal 'failed', plant_check[:status]
    assert_includes plant_check[:message], 'PECO:9999999 is not a PECO term (PECO release 2025-12-02 loaded in ASAP)'
    assert_includes plant_check[:message], 'PECO:9999998 is an obsolete PECO term (replaced by PECO:0007183)'
    assert_includes plant_check[:message], 'PECO:0007359: must be under PECO:0001001'
    assert_equal 'passed', check(missing, 'label_values')[:status], 'names of terms the plant check rejects are not compared'
  end

  # Code deployed before the EFO or PECO data load: their terms stay "not verified" (maintainer decision 8).
  test 'with EFO and PECO not loaded, their terms are not verified' do
    result = validate([['EFO:9999999', 'x', 'diet', 1], ['PECO:9999999', 'y', 'chemical', 1]], organism: 'NCBITaxon:33090')
    terms = check(result, 'terms')
    assert_equal 'warning', terms[:status], result[:errors].inspect
    assert_includes terms[:message], 'EFO not loaded in ASAP, EFO terms other than the diet and temperature terms named ' \
                                     'by the schema not checked: EFO:9999999'
    plant_check = check(result, 'plant_condition_terms')
    assert_equal 'warning', plant_check[:status]
    assert_includes plant_check[:message], 'not verified (PECO not loaded in ASAP, existence and descent from ' \
                                           'PECO:0001001 not checked): PECO:9999999'
    assert_equal 'warning', check(result, 'label_values')[:status]
    assert_empty result[:errors]
  end
end
