# frozen_string_literal: true

require 'json'
require 'tempfile'
require 'test_helper'
require Rails.root.join('lib/reference_data_steps_std_methods_sync').to_s

# obo_format_version / isa_lineage_version describe the terms loaded in each database: copying them from
# dev made production's August terms (no intersection_of) pass for parsed by the current parser, so the
# deploy did not reload them and the is_a lineage lacked the collected-metazoan bridges (ZFA cell types
# not under CL:0000000).
class ReferenceDataCellOntologySyncTest < ActiveSupport::TestCase
  SYNC_ID = 9_900_101

  teardown do
    CellOntology.where(id: SYNC_ID).delete_all
  end

  test 'sync updates CellOntology configuration but keeps the target parse and lineage versions' do
    CellOntology.create!(id: SYNC_ID, name: 'Old name', tag: 'SYNCTEST', format: 'obo',
                         obo_format_version: nil, isa_lineage_version: nil)

    summary = run_sync(source_row('New name', obo_format_version: 1, isa_lineage_version: 1))

    record = CellOntology.find(SYNC_ID)
    assert_equal 1, summary[:cell_ontologies_updated]
    assert_equal 'New name', record.name
    assert_nil record.obo_format_version
    assert_nil record.isa_lineage_version
  end

  test 'sync creates CellOntology without the source parse and lineage versions' do
    summary = run_sync(source_row('Created', obo_format_version: 1, isa_lineage_version: 1))

    record = CellOntology.find(SYNC_ID)
    assert_equal 1, summary[:cell_ontologies_created]
    assert_nil record.obo_format_version
    assert_nil record.isa_lineage_version
  end

  test 'a row differing only in parse and lineage versions is unchanged' do
    CellOntology.create!(id: SYNC_ID, name: 'Same', tag: 'SYNCTEST', format: 'obo',
                         obo_format_version: nil, isa_lineage_version: nil)

    summary = run_sync(source_row('Same', obo_format_version: 1, isa_lineage_version: 1))

    assert_equal 1, summary[:cell_ontologies_unchanged]
    assert_equal 0, summary[:cell_ontologies_updated]
  end

  private

  def source_row(name, obo_format_version:, isa_lineage_version:)
    { 'id' => SYNC_ID, 'name' => name, 'tag' => 'SYNCTEST', 'format' => 'obo', 'obsolete' => false,
      'obo_format_version' => obo_format_version, 'isa_lineage_version' => isa_lineage_version }
  end

  # No max_version_id: rows are not matched by id for deletion, so the other ontologies stay.
  def run_sync(row)
    payload = { 'label' => 'test',
                'records' => { 'Step' => [], 'StdMethod' => [], 'DockerImage' => [], 'DockerBuild' => [],
                               'Version' => [], 'Speed' => [], 'CellOntology' => [row] } }
    snapshot = Tempfile.new(['cell_ontology_sync', '.json'])
    snapshot.write(JSON.generate(payload))
    snapshot.flush
    ReferenceDataStepsStdMethodsSync.new(snapshot_path: snapshot.path, dry_run: false).run
  ensure
    snapshot&.close!
  end
end
