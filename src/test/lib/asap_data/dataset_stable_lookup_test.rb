# frozen_string_literal: true

require "test_helper"
require "minitest/mock"

# H5DataService reads it when loaded; every call is stubbed here.
ENV["ASAP_RUN_CONTAINER"] ||= "asap_run_test"

# Rows of a loom where Accession is not unique: R make.unique copies of Flg, three genes
# missing from the DB ("__unknown"), and a symbol plus its alias both mapped to Trp53.
module DatasetStableLookupFixture
  ROWS = [
    # gene, accession, stable_id, original_gene
    %w[Flg ENSMUSG00000102439 12 Flg],
    %w[Flg ENSMUSG00000102439 13 Flg.1],
    %w[Flg ENSMUSG00000102439 100 Flg.2],
    %w[MyGeneA __unknown 20 MyGeneA],
    %w[MyGeneB __unknown 21 MyGeneB],
    %w[MyGeneC __unknown 22 MyGeneC],
    %w[Trp53 ENSMUSG00000059552 30 Trp53],
    %w[Trp53 ENSMUSG00000059552 31 p53]
  ].freeze

  # Same rows as get_autocomplete_genes writes them (schema 4).
  def self.autocomplete_payload(with_original_genes: true)
    payload = {
      "schema_version" => 4,
      "search" => ROWS.map { |gene, accession, stable, _| "#{gene} #{accession} {#{stable}}" }.sort,
      "aliases" => {},
      "feature_names" => {}
    }
    if with_original_genes
      payload["original_genes"] = { "13" => "Flg.1", "100" => "Flg.2", "31" => "p53" }
    else
      payload["schema_version"] = 3
    end
    payload
  end

  def self.loom_vectors
    {
      "/row_attrs/Gene" => ROWS.map { |row| row[0] },
      "/row_attrs/Accession" => ROWS.map { |row| row[1] },
      "/row_attrs/_StableID" => ROWS.map { |row| row[2] },
      "/row_attrs/Original_Gene" => ROWS.map { |row| row[3] }
    }
  end
end

class DatasetStableLookupTest < ActiveSupport::TestCase
  Lookup = AsapData::DatasetStableLookup

  def lookup
    @lookup ||= Lookup.build_from_autocomplete_payload(DatasetStableLookupFixture.autocomplete_payload)
  end

  test "maps a shared Accession to every row, in loom order" do
    assert_equal %w[12 13 100], lookup[:by_accession]["ensmusg00000102439"]
    assert_equal %w[30 31], lookup[:by_accession]["ensmusg00000059552"]
    assert_equal 8, lookup[:stable_ids].size
  end

  test "never uses __unknown or blank as a key" do
    refute lookup[:by_accession].key?("__unknown")
    refute lookup[:by_accession].key?("")
    refute lookup[:by_symbol].key?("")
  end

  test "indexes Gene and Original_Gene as symbols" do
    assert_equal %w[12 13 100], lookup[:by_symbol]["flg"]
    assert_equal %w[13], lookup[:by_symbol]["flg.1"]
    assert_equal %w[31], lookup[:by_symbol]["p53"]
    assert_equal %w[30 31], lookup[:by_symbol]["trp53"]
    assert_equal %w[21], lookup[:by_symbol]["mygeneb"]
  end

  test "reads a schema 3 payload without original_genes" do
    legacy = Lookup.build_from_autocomplete_payload(
      DatasetStableLookupFixture.autocomplete_payload(with_original_genes: false)
    )
    assert_equal %w[12 13 100], legacy[:by_accession]["ensmusg00000102439"]
    assert_equal %w[12 13 100], legacy[:by_symbol]["flg"]
    refute legacy[:by_symbol].key?("flg.1")
  end

  test "loom rows give the same lookup as the autocomplete payload" do
    from_loom = H5DataService.stub(:get_metadata_vectors, DatasetStableLookupFixture.loom_vectors) do
      Lookup.from_loom("/nonexistent/parsing/output.loom")
    end
    assert_equal lookup[:by_accession], from_loom[:by_accession]
    assert_equal lookup[:by_symbol], from_loom[:by_symbol]
    assert_equal lookup[:stable_ids], from_loom[:stable_ids]
  end

  test "loom without Original_Gene still indexes Gene and Accession" do
    vectors = DatasetStableLookupFixture.loom_vectors.except("/row_attrs/Original_Gene")
    from_loom = H5DataService.stub(:get_metadata_vectors, vectors) do
      Lookup.from_loom("/nonexistent/parsing/output.loom")
    end
    assert_equal %w[12 13 100], from_loom[:by_symbol]["flg"]
    refute from_loom[:by_symbol].key?("flg.1")
  end

  test "an empty loom gives an empty lookup, not nil" do
    empty = H5DataService.stub(:get_metadata_vectors, {}) do
      Lookup.from_loom("/nonexistent/parsing/output.loom")
    end
    assert_equal({}, empty[:by_accession])
    assert_equal 0, empty[:stable_ids].size
    assert_nil Lookup.build_from_autocomplete_payload("search" => [])
  end

  test "resolves a stored stable id first, when the dataset has it" do
    assert_equal %w[13], Lookup.resolve_stable_ids(lookup, symbol: "Flg", ensembl_id: "ENSMUSG00000102439", stable_id: "13")
    # Not in this dataset: falls back to the Accession.
    assert_equal %w[12 13 100],
                 Lookup.resolve_stable_ids(lookup, symbol: "Flg", ensembl_id: "ENSMUSG00000102439", stable_id: "9999")
  end

  test "resolves an Accession to every row, case-insensitively, before the symbol" do
    assert_equal %w[12 13 100], Lookup.resolve_stable_ids(lookup, symbol: "Flg.1", ensembl_id: "ensmusg00000102439")
  end

  test "falls back to the symbol when the Accession is __unknown, blank or absent from the dataset" do
    assert_equal %w[21], Lookup.resolve_stable_ids(lookup, symbol: "MyGeneB", ensembl_id: "__unknown")
    assert_equal %w[13], Lookup.resolve_stable_ids(lookup, symbol: "FLG.1", ensembl_id: "")
    assert_equal %w[31], Lookup.resolve_stable_ids(lookup, symbol: "p53", ensembl_id: "ENSMUSG99999999999")
    assert_equal [], Lookup.resolve_stable_ids(lookup, symbol: "NotHere", ensembl_id: "__unknown")
    assert_equal [], Lookup.resolve_stable_ids(lookup, symbol: "", ensembl_id: "")
  end

  test "returns a copy the caller can change" do
    ids = Lookup.resolve_stable_ids(lookup, symbol: "", ensembl_id: "ENSMUSG00000102439")
    ids << "x"
    assert_equal %w[12 13 100], lookup[:by_accession]["ensmusg00000102439"]
  end

  test "a __unknown member is not in the dataset just because the dataset has unknown genes" do
    refute Lookup.member_in_dataset?(lookup, symbol: "NotHere", ensembl_id: "__unknown")
    assert Lookup.member_in_dataset?(lookup, symbol: "MyGeneA", ensembl_id: "__unknown")
    assert Lookup.member_in_dataset?(lookup, symbol: "", ensembl_id: "ENSMUSG00000059552")
    assert Lookup.member_in_dataset?(lookup, symbol: "", ensembl_id: "", stable_id: "22")
    refute Lookup.member_in_dataset?(lookup, symbol: "", ensembl_id: "", stable_id: "9999")
  end
end
