# frozen_string_literal: true

# Builds visualization gene autocomplete payloads from loom row attrs, enriched with
# gene DB alt_names / obsolete_alt_names for ranked client-side search.
#
# Accession and Gene are not unique per row (R make.unique copies "Flg", "Flg.1"
# share Flg's Gene and Accession; unknown genes all have Accession "__unknown"),
# so rows are keyed by _StableID and the file's own name (Original_Gene) is kept
# in "original_genes" to find and tell the copies apart.
class GeneAutocompleteBuilder
  # 4: adds "original_genes". Older caches are rebuilt by get_autocomplete_genes.
  SCHEMA_VERSION = 4
  BATCH_SIZE = 5_000

  class << self
    def usable_cached_payload?(payload)
      payload.is_a?(Hash) &&
        payload['schema_version'].to_i >= SCHEMA_VERSION &&
        payload['search'].is_a?(Array) &&
        payload['aliases'].is_a?(Hash) &&
        payload['feature_names'].is_a?(Hash) &&
        payload['original_genes'].is_a?(Hash)
    end

    def build(gene_values:, accession_values:, stable_values:, feature_name_values: nil, original_gene_values: nil, ensembl_release: nil, organism_id:, db_version:)
      size = [
        Array(gene_values).length,
        Array(accession_values).length,
        Array(stable_values).length
      ].min

      feature_names_list = Array(feature_name_values)
      has_feature_names = feature_names_list.length >= size
      original_genes_list = Array(original_gene_values)
      has_original_genes = original_genes_list.length >= size

      autocomplete_list = []
      h_indexes = {}
      accessions = []
      feature_names = {}
      original_genes = {}

      size.times do |i|
        gene = gene_values[i].to_s.strip
        accession = accession_values[i].to_s.strip
        stable = stable_values[i].to_s.strip
        next if gene.blank? || accession.blank? || stable.blank?

        h_indexes[stable] = i
        autocomplete_list << "#{gene} #{accession} {#{stable}}"
        accessions << accession

        if has_feature_names
          fname = feature_names_list[i].to_s.strip
          feature_names[stable] = fname if fname.present?
        end

        if has_original_genes
          # Only names that add something: equal to Gene or Accession they are searchable already.
          original = original_genes_list[i].to_s.strip
          if original.present? && !original.casecmp?(gene) && !original.casecmp?(accession)
            original_genes[stable] = original
          end
        end
      end

      {
        'schema_version' => SCHEMA_VERSION,
        'search' => autocomplete_list.sort,
        'h_indexes' => h_indexes,
        'aliases' => load_aliases(
          accessions: accessions,
          organism_id: organism_id,
          db_version: db_version
        ),
        'feature_names' => feature_names,
        'original_genes' => original_genes,
        'ensembl_release' => ensembl_release.to_i.positive? ? ensembl_release.to_i : nil
      }
    end

    def load_aliases(accessions:, organism_id:, db_version:)
      oid = organism_id.to_i
      db = db_version.to_s.strip
      ids = Array(accessions).map { |v| v.to_s.strip }.reject(&:blank?).uniq
      return {} if oid <= 0 || db.blank? || ids.empty?

      aliases = {}
      RemoteGene.with_remote(db) do
        ids.each_slice(BATCH_SIZE) do |slice|
          RemoteGene.where(organism_id: oid, ensembl_id: slice)
                    .pluck(:ensembl_id, :alt_names, :obsolete_alt_names)
                    .each do |ensembl_id, alt_names, obsolete_alt_names|
            key = ensembl_id.to_s.strip
            next if key.blank?

            aliases[key] = {
              'alt' => alias_tokens(alt_names),
              'obsolete' => alias_tokens(obsolete_alt_names)
            }
          end

          missing = slice.reject { |ensembl_id| aliases.key?(ensembl_id) }
          next if missing.empty?

          RemoteGene.where(organism_id: oid)
                    .where('LOWER(ensembl_id) IN (?)', missing.map(&:downcase))
                    .pluck(:ensembl_id, :alt_names, :obsolete_alt_names)
                    .each do |ensembl_id, alt_names, obsolete_alt_names|
            key = ensembl_id.to_s.strip
            next if key.blank? || aliases.key?(key)

            aliases[key] = {
              'alt' => alias_tokens(alt_names),
              'obsolete' => alias_tokens(obsolete_alt_names)
            }
          end
        end
      end
      aliases
    end

    def alias_tokens(raw)
      return [] if raw.nil?

      if raw.is_a?(Array)
        return raw.flat_map { |item| alias_tokens(item) }.uniq
      end

      s = raw.to_s.strip
      return [] if s.blank?

      if s.start_with?('[') && s.end_with?(']')
        begin
          loaded = JSON.parse(s)
          return alias_tokens(loaded) if loaded.is_a?(Array)
        rescue JSON::ParserError
          # fall through to CSV splitting
        end
      end

      s = s[1..-2] if s.start_with?('{') && s.end_with?('}')

      s.split(/[,;|]/).map { |token| token.strip.gsub(/\A["']|["']\z/, '') }.reject(&:blank?).uniq
    end
  end
end
