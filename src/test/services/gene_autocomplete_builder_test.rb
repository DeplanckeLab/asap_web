# frozen_string_literal: true

require "test_helper"

class GeneAutocompleteBuilderTest < ActiveSupport::TestCase
  test "builds search lines and empty aliases without organism or db" do
    payload = GeneAutocompleteBuilder.build(
      gene_values: %w[TP53 GAPDH],
      accession_values: %w[ENSG00000141510 ENSG00000111640],
      stable_values: %w[1 2],
      feature_name_values: %w[TP53 GAPDH],
      ensembl_release: 101,
      organism_id: nil,
      db_version: nil
    )

    assert_equal GeneAutocompleteBuilder::SCHEMA_VERSION, payload["schema_version"]
    assert_equal 2, payload["search"].length
    assert_includes payload["search"], "TP53 ENSG00000141510 {1}"
    assert_equal({}, payload["aliases"])
    assert_equal({ "1" => "TP53", "2" => "GAPDH" }, payload["feature_names"])
    assert_equal({}, payload["original_genes"])
    assert_equal 101, payload["ensembl_release"]
    assert GeneAutocompleteBuilder.usable_cached_payload?(payload)
  end

  test "keeps one search line per row for copies and unknown genes, with their file names" do
    payload = GeneAutocompleteBuilder.build(
      gene_values: %w[Flg Flg Flg MyGeneA MyGeneB Trp53 Trp53],
      accession_values: %w[ENSMUSG00000102439 ENSMUSG00000102439 ENSMUSG00000102439 __unknown __unknown
                           ENSMUSG00000059552 ENSMUSG00000059552],
      stable_values: %w[12 13 14 20 21 30 31],
      original_gene_values: %w[Flg Flg.1 Flg.2 MyGeneA MyGeneB ENSMUSG00000059552 p53],
      organism_id: nil,
      db_version: nil
    )

    assert_equal 7, payload["search"].length
    assert_includes payload["search"], "Flg ENSMUSG00000102439 {13}"
    assert_includes payload["search"], "MyGeneB __unknown {21}"
    # Names equal to Gene or Accession are searchable already and are not repeated.
    assert_equal({ "13" => "Flg.1", "14" => "Flg.2", "31" => "p53" }, payload["original_genes"])
  end

  test "builds without Original_Gene (older looms)" do
    payload = GeneAutocompleteBuilder.build(
      gene_values: %w[Flg Flg],
      accession_values: %w[ENSMUSG00000102439 ENSMUSG00000102439],
      stable_values: %w[12 13],
      original_gene_values: nil,
      organism_id: nil,
      db_version: nil
    )

    assert_equal({}, payload["original_genes"])
    assert GeneAutocompleteBuilder.usable_cached_payload?(payload)
  end

  test "alias_tokens splits csv json and pg array shapes" do
    assert_equal %w[A B], GeneAutocompleteBuilder.alias_tokens("A, B")
    assert_equal %w[A B], GeneAutocompleteBuilder.alias_tokens('["A","B"]')
    assert_equal %w[A B], GeneAutocompleteBuilder.alias_tokens("{A,B}")
  end

  test "usable_cached_payload rejects legacy caches" do
    refute GeneAutocompleteBuilder.usable_cached_payload?("search" => ["TP53 ENSG1 {1}"], "h_indexes" => {})
    refute GeneAutocompleteBuilder.usable_cached_payload?(
      "schema_version" => 2,
      "search" => ["TP53 ENSG1 {1}"],
      "aliases" => {},
      "feature_names" => {}
    )
    # Schema 3 has no original_genes: rebuilt so copies ("Flg.1") become searchable.
    refute GeneAutocompleteBuilder.usable_cached_payload?(
      "schema_version" => 3,
      "search" => ["TP53 ENSG1 {1}"],
      "aliases" => {},
      "feature_names" => {}
    )
  end
end
