# frozen_string_literal: true

require "set"

module AsapData
  # Maps gene identifiers to the loom rows (stable ids) they name, from
  # parsing/autocomplete_genes.json produced by get_autocomplete_genes (lines are
  # "Gene Accession {stable_id}", plus "original_genes" from schema 4) or from the
  # loom's /row_attrs.
  #
  # Accession and Gene are not unique per row: R make.unique copies "Flg", "Flg.1",
  # "Flg.2" share Flg's Accession and Gene, a symbol and its alias can both be rows,
  # and every gene missing from the DB has Accession "__unknown". So each key maps
  # to every row it names (an Array of stable ids, in loom order), and "__unknown"
  # or blank values are never keys.
  module DatasetStableLookup
    SEARCH_LINE_RE = /\A(.+) ([^ ]+) \{([^}]*)\}\z/.freeze
    UNKNOWN_ACCESSION = "__unknown"
    # Part of Rails.cache keys holding a lookup: bump when the lookup's shape changes.
    CACHE_VERSION = 2
    LOOM_ROW_ATTRS = %w[/row_attrs/_StableID /row_attrs/Accession /row_attrs/Gene /row_attrs/Original_Gene].freeze

    module_function

    # @return [Hash, nil] keys :by_accession, :by_symbol (key => Array of stable ids),
    #   :stable_ids (Set) or nil if unusable
    def from_autocomplete_json_file(path)
      path = path.to_s
      return nil if path.empty? || !File.file?(path)

      payload = JSON.parse(File.read(path))
      build_from_autocomplete_payload(payload)
    rescue JSON::ParserError, Errno::ENOENT, Errno::EACCES, TypeError
      nil
    end

    # Payloads before schema 4 have no "original_genes": they still index Gene and Accession.
    def build_from_autocomplete_payload(payload)
      search = payload["search"] || payload[:search]
      return nil unless search.is_a?(Array) && search.any?

      original_genes = payload["original_genes"] || payload[:original_genes]
      original_genes = {} unless original_genes.is_a?(Hash)

      rows = search.filter_map do |line|
        m = line.to_s.match(SEARCH_LINE_RE)
        next unless m

        stable_id = m[3].to_s.strip
        [m[1], m[2], stable_id, original_genes[stable_id]]
      end
      lookup = build_from_rows(rows)
      lookup[:stable_ids].empty? ? nil : lookup
    end

    # Reads the loom's row attrs in one pass (no autocomplete JSON yet). Original_Gene is
    # optional (older looms).
    def from_loom(loom_path)
      vectors = H5DataService.get_metadata_vectors(loom_path.to_s, LOOM_ROW_ATTRS)
      from_row_values(
        stable_values: vectors["/row_attrs/_StableID"] || [],
        accession_values: vectors["/row_attrs/Accession"] || [],
        gene_values: vectors["/row_attrs/Gene"] || [],
        original_gene_values: vectors["/row_attrs/Original_Gene"]
      )
    end

    def from_row_values(stable_values:, accession_values:, gene_values:, original_gene_values: nil)
      size = [Array(stable_values).length, Array(accession_values).length, Array(gene_values).length].min
      originals = Array(original_gene_values)
      originals = [] if originals.length < size
      rows = Array.new(size) do |idx|
        [gene_values[idx], accession_values[idx], stable_values[idx], originals[idx]]
      end
      build_from_rows(rows)
    end

    # rows: [gene, accession, stable_id, original_gene] per loom row.
    # @return [Hash] lookup (see from_autocomplete_json_file), empty when no row has a stable id
    def build_from_rows(rows)
      by_accession = {}
      by_symbol = {}
      stable_ids = Set.new

      rows.each do |gene, accession, stable_id, original|
        stable_id = stable_id.to_s.strip
        next if stable_id.empty? || stable_ids.include?(stable_id)

        stable_ids.add(stable_id)
        accession_key = accession_key(accession)
        (by_accession[accession_key] ||= []) << stable_id if accession_key

        gene_key = symbol_key(gene)
        original_key = symbol_key(original)
        # The file name is indexed when it adds something, as in the autocomplete payload.
        original_key = nil if original_key == gene_key || original_key == accession.to_s.strip.downcase
        [gene_key, original_key].compact.each { |key| (by_symbol[key] ||= []) << stable_id }
      end

      by_accession.each_value { |ids| sort_stable_ids!(ids) }
      by_symbol.each_value { |ids| sort_stable_ids!(ids) }
      { by_accession: by_accession, by_symbol: by_symbol, stable_ids: stable_ids }
    end

    # Rows a gene reference (gene set member, saved gene) names, in loom order:
    # its stable id when that row is in the dataset; else every row with its
    # Accession (case-insensitive, never "__unknown"); else every row whose Gene or
    # Original_Gene equals its symbol (case-insensitive). Empty when none.
    # @return [Array<String>] (a new Array; the lookup is not modified)
    def resolve_stable_ids(lookup, symbol:, ensembl_id:, stable_id: nil)
      return [] unless lookup

      stable_id = stable_id.to_s.strip
      return [stable_id] if !stable_id.empty? && lookup[:stable_ids].include?(stable_id)

      accession_key = accession_key(ensembl_id)
      ids = accession_key ? lookup[:by_accession][accession_key] : nil
      return ids.dup if ids && !ids.empty?

      symbol_key = symbol_key(symbol)
      ids = symbol_key ? lookup[:by_symbol][symbol_key] : nil
      ids && !ids.empty? ? ids.dup : []
    end

    # Same rule as resolve_stable_ids, without building the list (in-dataset counts).
    def member_in_dataset?(lookup, symbol:, ensembl_id:, stable_id: nil)
      return false unless lookup

      stable_id = stable_id.to_s.strip
      return true if !stable_id.empty? && lookup[:stable_ids].include?(stable_id)

      accession_key = accession_key(ensembl_id)
      return true if accession_key && lookup[:by_accession].key?(accession_key)

      symbol_key = symbol_key(symbol)
      !symbol_key.nil? && lookup[:by_symbol].key?(symbol_key)
    end

    # nil for blank and "__unknown" (shared by every gene missing from the DB).
    def accession_key(value)
      key = value.to_s.strip.downcase
      return nil if key.empty? || key == UNKNOWN_ACCESSION

      key
    end

    def unknown_accession?(value)
      value.to_s.strip.casecmp?(UNKNOWN_ACCESSION)
    end

    def symbol_key(value)
      key = value.to_s.strip.downcase
      key.empty? ? nil : key
    end

    # Stable ids are loom row numbers: numeric order is loom order.
    def sort_stable_ids!(ids)
      ids.sort_by! { |id| id.match?(/\A\d+\z/) ? [0, id.to_i, id] : [1, 0, id] }
    end
  end
end
