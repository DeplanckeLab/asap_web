# frozen_string_literal: true

require "test_helper"
require "minitest/mock"
require "tmpdir"

# H5DataService reads it when loaded; every call is stubbed here.
ENV["ASAP_RUN_CONTAINER"] ||= "asap_run_test"

# Cross-project import of a metadata column: the identifiers must be ones ParseMetadata finds in the
# target loom (CellID, Accession, Gene). _StableID is a row index of one loom, and an import keyed by it
# wrote nothing.
class MetadataImportMatrixFromAnnotBuilderTest < ActiveSupport::TestCase
  FakeProject = Struct.new(:user_id, :key)
  FakeAnnot = Struct.new(:name, :dim, :project, :filepath)

  # Flg and its copies hold one value; Sox2 and its alias disagree; two genes are not in the DB;
  # one row has no identifier at all.
  GENE_VECTORS = {
    "/row_attrs/_StableID" => %w[10 11 12 13 14 15 16 17],
    "/row_attrs/Accession" => %w[ENSMUSG00000102439 ENSMUSG00000102439 ENSMUSG00000102439
                                 ENSMUSG00000074637 ENSMUSG00000074637 __unknown __unknown __unknown],
    "/row_attrs/Gene" => ["Flg", "Flg", "Flg", "Sox2", "Sox2", "MyNovel", "Other", ""],
    "/row_attrs/score" => %w[1.5 1.5 1.5 2 3 4.5 5.5 6.5]
  }.freeze

  CELL_VECTORS = {
    "/col_attrs/_StableID" => %w[0 1 2],
    "/col_attrs/CellID" => %w[AAAC-1 AAAG-1 AACT-1],
    "/col_attrs/cluster" => %w[A B A]
  }.freeze

  def build(name, vectors)
    Dir.mktmpdir do |dir|
      project = FakeProject.new(1, "src123")
      FileUtils.mkdir_p(File.join(dir, "1", "src123", "parsing"))
      FileUtils.touch(File.join(dir, "1", "src123", "parsing", "output.loom"))
      annot = FakeAnnot.new(name, 1, project, "parsing/output.loom")
      reader = ->(_path, meta_path, **_kw) { vectors[meta_path] }
      with_env("USER_DATA_DIR" => dir) do
        H5DataService.stub(:get_metadata_vector, reader) do
          MetadataImportMatrixFromAnnotBuilder.call(annot: annot)
        end
      end
    end
  end

  def with_env(values)
    saved = values.keys.to_h { |k| [k, ENV[k]] }
    values.each { |k, v| ENV[k] = v }
    yield
  ensure
    saved.each { |k, v| ENV[k] = v }
  end

  test "cells are keyed by CellID, not by _StableID" do
    built = build("/col_attrs/cluster", CELL_VECTORS)
    assert built[:ok], built[:error]
    assert_equal "1", built[:metadata_type_id]
    assert_equal ["Cell names\tcluster", "AAAC-1\tA", "AAAG-1\tB", "AACT-1\tA"], built[:raw_content].split("\n")
    assert_empty built[:warnings]
  end

  test "genes are keyed by Accession, or Gene for unknown genes, once per key" do
    built = build("/row_attrs/score", GENE_VECTORS)
    assert built[:ok], built[:error]
    assert_equal "2", built[:metadata_type_id]
    # Flg's three rows agree: one line, which ParseMetadata gives to every Flg row of the target.
    # Sox2's two rows disagree: left out. Unknown genes go by name; "__unknown" is never sent.
    assert_equal [
      "Gene symbols/EnsemblIDs\tscore",
      "ENSMUSG00000102439\t1.5",
      "MyNovel\t4.5",
      "Other\t5.5"
    ], built[:raw_content].split("\n")
    refute_includes built[:raw_content], "__unknown"

    assert_equal 2, built[:warnings].size
    assert_match(/\A1 gene\(s\) are not imported and stay empty: .*ENSMUSG00000074637 \(2 rows\)\./, built[:warnings][0])
    assert_equal "1 row(s) of the source project have neither an Ensembl ID nor a gene name and are not imported.",
                 built[:warnings][1]
  end

  test "an older loom without Accession is keyed by Gene" do
    vectors = GENE_VECTORS.except("/row_attrs/Accession")
    built = build("/row_attrs/score", vectors)
    assert built[:ok], built[:error]
    # Flg's rows agree; Sox2's disagree
    assert_equal ["Gene symbols/EnsemblIDs\tscore", "Flg\t1.5", "MyNovel\t4.5", "Other\t5.5"],
                 built[:raw_content].split("\n")
  end
end
