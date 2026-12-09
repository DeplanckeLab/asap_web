# frozen_string_literal: true

require "test_helper"

# H5DataService reads it when loaded.
ENV["ASAP_RUN_CONTAINER"] ||= "asap_run_test"

# A legacy genes.id in a cla becomes the stable ids of every loom row of its gene. Accession is not
# unique: the R make.unique copies Flg, Flg.1, Flg.2 share Flg's Ensembl ID, so the old lookup (first
# stable id per Ensembl ID) kept one copy.
class ClaLegacyGeneIdMigratorTest < ActiveSupport::TestCase
  FakeProject = Struct.new(:id, :key)
  FakeCla = Struct.new(:id, :project_id, :annot, :up_gene_ids, :sorted_up_gene_ids,
                       :down_gene_ids, :sorted_down_gene_ids)

  DB_NAME = "asap_data_v7"
  SEARCH = [
    "Flg ENSMUSG00000102439 {12}",
    "Flg ENSMUSG00000102439 {13}",
    "Flg ENSMUSG00000102439 {100}",
    "MyGeneA __unknown {20}",
    "MyGeneB __unknown {21}",
    "Trp53 ENSMUSG00000059552 {30}",
    "Trp53 ENSMUSG00000059552 {31}"
  ].sort.freeze
  ORIGINAL_GENES = { "13" => "Flg.1", "100" => "Flg.2", "31" => "p53" }.freeze
  # asap_data genes rows by legacy id
  GENES = {
    "500001" => { id: 500_001, ensembl_id: "ENSMUSG00000102439", name: "Flg" },
    "500002" => { id: 500_002, ensembl_id: "ENSMUSG00000000999", name: "p53" }, # ID absent: by name
    "500003" => { id: 500_003, ensembl_id: "", name: "MyGeneB" },
    "500004" => { id: 500_004, ensembl_id: "ENSMUSG00000000998", name: "Absent" }
  }.freeze

  def migrator_for(project)
    lookup = AsapData::DatasetStableLookup.build_from_autocomplete_payload(
      "search" => SEARCH, "original_genes" => ORIGINAL_GENES
    )
    caches = {
      project: { project.id => project },
      db_name: { project.id => DB_NAME },
      gene_by_id: GENES.to_h { |gid, row| [[DB_NAME, gid], row] },
      autocomplete_by_project_annot: { [project.id, nil, ""] => { lookups: [lookup], paths: [] } }
    }
    ClaLegacyGeneIdMigrator.new(caches: caches)
  end

  def run_cla(**fields)
    project = FakeProject.new(7, "abc123")
    cla = FakeCla.new(1, project.id, nil, fields[:up], fields[:sorted_up], fields[:down], fields[:sorted_down])
    migrator_for(project).call(cla, dry_run: true)
  end

  test "an Ensembl ID becomes every row of the gene" do
    result = run_cla(up: "500001,500002", sorted_up: "500002,500001")
    assert_equal :would_update, result.action
    assert_equal({ from: "500001,500002", to: "12,13,100,31" }, result.field_changes[:up_gene_ids])
    assert_equal({ from: "500002,500001", to: "12,13,31,100" }, result.field_changes[:sorted_up_gene_ids])
    assert_equal({ ensembl_id: 2, gene_name: 2 }, result.resolved_via.to_h) # once per field
  end

  test "a gene missing from the DB resolves by name, never through __unknown" do
    result = run_cla(down: "500003")
    assert_equal :would_update, result.action
    assert_equal "21", result.field_changes[:down_gene_ids][:to]
  end

  test "rows already listed are not repeated, unresolved genes leave the cla unchanged" do
    result = run_cla(up: "12,500001")
    assert_equal "12,13,100", result.field_changes[:up_gene_ids][:to]

    result = run_cla(up: "500001,500004")
    assert_equal :unresolved, result.action
    assert_equal ["500004"], result.unresolved.map { |u| u[:gene_id] }
  end
end
