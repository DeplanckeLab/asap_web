# frozen_string_literal: true

require_relative 'test_base_without_fixtures'
require 'rake'
require 'tmpdir'

# ChEBI loaded in ASAP as an ontology (cell_ontologies tag CHEBI, chebi_lite.obo): rake load_ontologies parses it,
# AsapData::OntologyIsaLineage computes its is_a lineage, and ExperimentalConditionValidator checks CHEBI terms
# against it (schema.md experimental_condition_ontology_term_id and experimental_condition). The fixture is a slice
# of release 258 (test/fixtures/files/chebi_lite_sample.obo, see its header).
class ScfairExperimentalConditionChebiTest < TestBaseWithoutFixtures
  FIXTURE = Rails.root.join('test/fixtures/files/chebi_lite_sample.obo')
  COLUMNS = %w[experimental_condition_ontology_term_id experimental_condition perturbation_types].freeze
  KEY = Scfair::ObsCombinations::KEY
  RESTORED = %w[name format file_url obsolete latest_version obo_format_version isa_lineage_version].freeze

  # The test database may hold a CHEBI row copied from development (bin/setup-test-db copies cell_ontologies, not
  # their terms): it is used and restored. Its terms are the fixture's, deleted in teardown.
  setup do
    rows = CellOntology.where(tag: 'CHEBI').to_a
    skip 'several CHEBI ontologies in the test database' if rows.size > 1
    skip 'ChEBI terms are loaded in the test database' if rows.any? && CellOntologyTerm.where(cell_ontology_id: rows.first.id).exists?

    # Only now: teardown deletes the terms of @chebi.
    @restore = rows.first&.attributes&.slice(*RESTORED)
    @chebi = rows.first || CellOntology.create!(tag: 'CHEBI', name: 'Chemical Entities of Biological Interest',
                                                format: 'obo', file_url: 'http://purl.obolibrary.org/obo/chebi/chebi_lite.obo')
    @chebi.update_columns(format: 'obo', obsolete: false, latest_version: nil, obo_format_version: nil,
                          isa_lineage_version: nil)
  end

  teardown do
    next unless @chebi

    CellOntologyTerm.where(cell_ontology_id: @chebi.id).delete_all
    @restore ? @chebi.update_columns(@restore) : @chebi.destroy!
  end

  # Runs rake load_ontologies on the fixture (or on text) and returns its output.
  def load_fixture!(lineage: true, text: File.read(FIXTURE))
    out = Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, 'ontologies'))
      File.write(File.join(dir, 'ontologies', "#{@chebi.id}.obo"), text)
      run_rake('load_ontologies', 'DATA_DIR' => dir, 'SKIP_DOWNLOAD' => '1', 'ONTOLOGY_TAG' => 'CHEBI')
    end
    AsapData::OntologyIsaLineage.compute_for_ontology!(@chebi.reload) if lineage
    out
  end

  def with_env(values)
    saved = values.keys.index_with { |key| ENV[key] }
    values.each { |key, value| ENV[key] = value }
    yield
  ensure
    saved.each { |key, value| ENV[key] = value }
  end

  def term(identifier)
    CellOntologyTerm.find_by!(cell_ontology_id: @chebi.id, identifier: identifier)
  end

  # rows: [id, label, perturbation_types, n_cells] per combination of the extract.
  def validate(rows)
    values = {
      Scfair::Rules.metadata_column_list_key('obs') => COLUMNS,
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

  test 'load_ontologies parses chebi_lite: names, definitions, alt_id, is_a, relationships, obsolete, release' do
    assert_includes load_fixture!(lineage: false), 'CHEBI: inserted=42 updated=0 unchanged=0'

    assert_equal 42, CellOntologyTerm.where(cell_ontology_id: @chebi.id).count, '42 [Term] stanzas, the [Typedef] skipped'
    assert CellOntologyTerm.where(cell_ontology_id: @chebi.id).all?(&:original)
    refute CellOntologyTerm.exists?(cell_ontology_id: @chebi.id, identifier: 'RO:0000087')

    tamoxifen = term('CHEBI:41774')
    assert_equal 'tamoxifen', tamoxifen.name
    assert_equal 'CHEBI:41767,CHEBI:9396', tamoxifen.alt_identifiers
    refute tamoxifen.obsolete
    assert_nil tamoxifen.tax_id
    content = tamoxifen.parsed_content_json
    assert_equal %w[CHEBI:26776 CHEBI:50996], content['is_a']
    assert_includes content['relationship']['RO:0000087'], 'CHEBI:35610', 'has role antineoplastic agent, kept as a relationship'

    assert_equal 'A 2-carbon sulfoxide in which the sulfur atom has two methyl substituents.', term('CHEBI:28262').description
    assert term('CHEBI:27189').obsolete
    assert_nil term('CHEBI:27189').name
    assert_equal 'CHEBI:13668', term('CHEBI:13218').alt_identifiers
    assert_equal ['CHEBI:28262'], term('CHEBI:999999901').parsed_content_json['replaced_by']

    @chebi.reload
    assert_equal '2026-12-04', @chebi.latest_version, 'from the header "date: 04:12:2026 12:27"'
    assert_equal AsapData::OntologyOboParsing::FORMAT_VERSION, @chebi.obo_format_version

    # A reload compares the stored terms (only the compared columns are read) and updates the changed ones.
    assert_includes load_fixture!(lineage: false), 'CHEBI: inserted=0 updated=0 unchanged=42'
    renamed = File.read(FIXTURE).sub("name: tamoxifen\n", "name: tamoxifen (renamed)\n")
    assert_includes load_fixture!(lineage: false, text: renamed), 'CHEBI: inserted=0 updated=1 unchanged=41'
    assert_equal 'tamoxifen (renamed)', term('CHEBI:41774').name
  end

  def run_rake(name, env)
    Rails.application.load_tasks unless Rake::Task.task_defined?(name)
    with_env(env) do
      task = Rake::Task[name]
      task.reenable
      capture_io { task.invoke }.first
    end
  end

  test 'is_a lineage: chemical entity is an ancestor of chemicals, not of roles, particles or has_role targets' do
    load_fixture!(lineage: false)
    assert_includes run_rake('extract_ids_from_ontologies', 'ONTOLOGY_TAG' => 'CHEBI'), 'CHEBI: is_a lineage computed for 42 terms'
    assert_equal AsapData::OntologyIsaLineage::FORMAT_VERSION, @chebi.reload.isa_lineage_version
    # The wider lineage of ASAP's gene sets, written in batches: has_role (a relationship) is not followed either.
    dmso = term('CHEBI:28262')
    assert_includes dmso.lineage.split(','), term('CHEBI:24431').id.to_s
    assert_equal dmso.lineage.split(',').sort, dmso.isa_lineage.split(',').sort
    assert_equal [term('CHEBI:22063').id, term('CHEBI:134179').id].sort, dmso.parent_term_ids.split(',').map(&:to_i).sort
    refute_includes term('CHEBI:41774').lineage.split(','), term('CHEBI:35610').id.to_s
    # Unchanged rows are not written again.
    stamp = dmso.updated_at
    run_rake('extract_ids_from_ontologies', 'ONTOLOGY_TAG' => 'CHEBI')
    assert_equal stamp, dmso.reload.updated_at

    resolver = Scfair::OntologyLineageResolver.new

    assert_equal :yes, resolver.descent('CHEBI:28262', 'CHEBI:24431')
    assert_equal :yes, resolver.descent('CHEBI:41774', 'CHEBI:24431')
    assert_equal :no, resolver.descent('CHEBI:35610', 'CHEBI:24431'), 'antineoplastic agent is a role'
    assert_equal :yes, resolver.descent('CHEBI:35610', 'CHEBI:50906')
    assert_equal :no, resolver.descent('CHEBI:10545', 'CHEBI:24431'), 'electron is a subatomic particle'
    assert_equal :no, resolver.descent('CHEBI:41774', 'CHEBI:50906'), 'has role is not is_a'
    assert_equal :no, resolver.descent('CHEBI:24431', 'CHEBI:24431'), 'strict'
    # Release 258: 21 is_a ancestors of tamoxifen, all in the fixture.
    assert_equal 21, term('CHEBI:41774').isa_lineage.split(',').size
  end

  test 'CHEBI terms must be active ChEBI chemical entities: unknown, obsolete, secondary, outside CHEBI:24431' do
    load_fixture!

    ok = validate([['CHEBI:28262 || CHEBI:41774', 'dimethyl sulfoxide || tamoxifen', 'chemical', 3],
                   ['na', 'na', 'no perturbations', 2]])
    assert_equal 'passed', check(ok, 'terms')[:status], ok[:errors].inspect
    assert_equal 'passed', check(ok, 'label_values')[:status], ok[:errors].inspect

    missing = validate([['CHEBI:99999999', 'x', 'chemical', 1], ['CHEBI:27189', 'x', 'chemical', 1],
                        ['CHEBI:999999901', 'x', 'chemical', 1], ['CHEBI:41767', 'x', 'chemical', 1]])
    message = check(missing, 'terms')[:message]
    assert_equal 'failed', check(missing, 'terms')[:status]
    assert_includes message, 'CHEBI:99999999 is not a ChEBI term (ChEBI release 2026-12-04 loaded in ASAP)'
    assert_includes message, 'CHEBI:27189 is an obsolete ChEBI term'
    assert_includes message, 'CHEBI:999999901 is an obsolete ChEBI term (replaced by CHEBI:28262)'
    assert_includes message, 'CHEBI:41767 is a secondary ChEBI ID, merged into CHEBI:41774 (use CHEBI:41774)'
    assert_equal 'passed', check(missing, 'label_values')[:status], 'names of terms the terms check rejects are not compared'

    outside = validate([['CHEBI:13218', 'x', 'chemical', 1], ['CHEBI:35610', 'x', 'chemical', 1],
                        ['CHEBI:10545', 'x', 'chemical', 1], ['CHEBI:25367', 'x', 'chemical', 1]])
    message = check(outside, 'terms')[:message]
    assert_equal 'failed', check(outside, 'terms')[:status]
    assert_includes message, 'CHEBI:13218 is not a descendant of CHEBI:24431 (chemical entity)'
    assert_includes message, 'CHEBI:35610 is under CHEBI:50906, which MUST NOT be used'
    assert_includes message, 'CHEBI:10545 is under CHEBI:36342, which MUST NOT be used'
    assert_includes message, 'CHEBI:25367 is a CHEBI term that MUST NOT be used'
  end

  test 'experimental_condition holds the ChEBI name of each CHEBI term' do
    load_fixture!

    result = validate([['CHEBI:28262 || CHEBI:41774', 'DMSO || tamoxifen', 'chemical', 3],
                       ['CHEBI:41774', 'Tamoxifen', 'chemical', 2]])
    message = check(result, 'label_values')[:message]
    assert_equal 'failed', check(result, 'label_values')[:status]
    assert_includes message, 'CHEBI:28262: expected "dimethyl sulfoxide", got "DMSO"'
    assert_includes message, 'CHEBI:41774: expected "tamoxifen", got "Tamoxifen"'
  end

  test 'ChEBI loaded without its is_a lineage: descent from CHEBI:24431 not verified' do
    load_fixture!(lineage: false)

    result = validate([['CHEBI:28262', 'dimethyl sulfoxide', 'chemical', 3]])
    terms = check(result, 'terms')
    assert_equal 'warning', terms[:status], result[:errors].inspect
    assert_includes terms[:message], 'ChEBI is_a lineage not computed in ASAP (rake extract_ids_from_ontologies), ' \
                                     'descent from CHEBI:24431 not checked: CHEBI:28262'
    assert_equal 'passed', check(result, 'label_values')[:status]

    missing = validate([['CHEBI:99999999', 'x', 'chemical', 1]])
    assert_equal 'failed', check(missing, 'terms')[:status], 'existence is checked without the lineage'
  end

  # Code deployed before the ChEBI data load: CHEBI terms stay "not verified" (maintainer decision 8), valid
  # datasets do not fail; the excluded terms are still rejected.
  test 'without ChEBI terms in ASAP, CHEBI terms are checked for format and excluded terms only' do
    result = validate([['CHEBI:16412', 'lipopolysaccharide', 'chemical', 3], ['CHEBI:99999999', 'x', 'chemical', 1]])
    terms = check(result, 'terms')
    assert_equal 'warning', terms[:status], result[:errors].inspect
    assert_includes terms[:message], 'ChEBI not loaded in ASAP, CHEBI terms checked for format and excluded terms only: ' \
                                     'CHEBI:16412, CHEBI:99999999'
    labels = check(result, 'label_values')
    assert_equal 'warning', labels[:status]
    assert_includes labels[:message], 'ontology not loaded in ASAP'
    assert_empty result[:errors]

    excluded = validate([['CHEBI:24431', 'chemical entity', 'chemical', 1]])
    assert_includes check(excluded, 'terms')[:message], 'CHEBI:24431 is a CHEBI term that MUST NOT be used'
  end
end
