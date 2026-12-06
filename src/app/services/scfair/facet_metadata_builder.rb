# frozen_string_literal: true

module Scfair
  # Builds the compact facet block stored in standalone_compliance_checks.metadata_json
  # and returned by GET /api/compliance/checks?include=metadata.
  #
  #   {
  #     "version" => 1, "format" => "h5ad", "n_obs" => 12345, "n_vars" => 30000,
  #     "facets" => {
  #       "cell_type" => [{ "id" => "CL:0000236", "label" => "B cell", "n_cells" => 812 }, ...],
  #       "organism"  => [{ "id" => "NCBITaxon:9606", "label" => "Homo sapiens", "n_cells" => 12345 }],
  #       ...
  #     }
  #   }
  #
  # Facets are named after the label column (cell_type, tissue, assay, disease, sex,
  # development_stage, self_reported_ethnicity, organism, experimental_condition, ...) or the
  # plain column name (tissue_type, donor_id, is_primary_data, ...) and sorted by n_cells desc.
  # Values are never capped.
  #
  # Sources: paired_fields (what validation uses) plus facet_pairs (facet-only: rows with an
  # ID but no label, organism per cell in older files). Entries without a label carry
  # "label" => nil so catalogs can resolve it from their ontology tables.
  # organism comes from uns (current schema); the per-cell obs pair is the fallback.
  # Plain columns (PLAIN_OBS_FACETS) have no ontology ID: read from obs.columns with "id" => nil.
  class FacetMetadataBuilder
    VERSION = 1
    # Plain categorical obs columns (no ontology ID) exposed as facets, from the parser's
    # obs.columns value_counts (COUNTED_OBS_FIELDS in scfair_loom_h5ad_extract_parser.py).
    PLAIN_OBS_FACETS = %w[
      tissue_type suspension_type donor_id is_primary_data perturbation_types
      strain_or_genetic_background genetic_perturbation_id genetic_perturbation_strategy in_tissue
    ].freeze

    def self.call(extract)
      new(extract).call
    end

    def initialize(extract)
      @extract = (extract || {}).deep_stringify_keys
    end

    def call
      matrix = @extract.dig('file_inventory', 'matrix') || {}
      n_obs = integer_or_nil(matrix['n_obs'])
      {
        'version' => VERSION,
        'format' => @extract['format'],
        'n_obs' => n_obs,
        'n_vars' => integer_or_nil(matrix['n_vars']),
        'facets' => facets(n_obs)
      }
    end

    private

    def facets(n_obs)
      out = {}
      layer_blocks('obs').each do |id_field, block|
        name = facet_name(id_field, block)
        values = facet_values(block)
        out[name] = values if name.present? && values.any?
      end

      # Dataset-level uns pairs (organism): every cell carries the value. Runs after obs so
      # uns wins over a legacy per-cell obs pair when a file has both.
      layer_blocks('uns').each do |id_field, block|
        name = facet_name(id_field, block)
        values = facet_values(block, default_n_cells: n_obs)
        out[name] = values if name.present? && values.any?
      end

      PLAIN_OBS_FACETS.each do |name|
        next if out.key?(name)

        values = plain_obs_facet_values(@extract.dig('obs', 'columns', name), n_obs)
        out[name] = values if values.any?
      end
      out
    end

    # Uses value_counts when the parser emitted them; older extracts only have the capped
    # distinct_values, so counts are unknown unless there is a single value (then n_obs).
    def plain_obs_facet_values(block, n_obs)
      return [] unless block.is_a?(Hash)

      counts = Array(block['value_counts']).filter_map do |entry|
        next unless entry.is_a?(Hash)

        { 'id' => nil, 'label' => entry['value'], 'n_cells' => integer_or_nil(entry['n_cells']) }
      end
      if counts.empty?
        distinct = Array(block['distinct_values'])
        counts = distinct.map do |value|
          { 'id' => nil, 'label' => value, 'n_cells' => distinct.size == 1 ? n_obs : nil }
        end
      end
      facet_values({ 'pairs' => counts })
    end

    # paired_fields and facet_pairs blocks for one layer, pairs concatenated per ID field.
    def layer_blocks(layer)
      merged = {}
      [@extract.dig('paired_fields', layer), @extract.dig('facet_pairs', layer)].each do |blocks|
        (blocks || {}).each do |id_field, block|
          next unless block.is_a?(Hash)

          entry = merged[id_field] ||= { 'label_field' => block['label_field'], 'pairs' => [] }
          entry['label_field'] ||= block['label_field']
          entry['pairs'] += Array(block['pairs'])
        end
      end
      merged
    end

    def facet_name(id_field, block)
      block.is_a?(Hash) && block['label_field'].present? ? block['label_field'].to_s : id_field.to_s.sub(/_ontology_term_id\z/, '')
    end

    def facet_values(block, default_n_cells: nil)
      return [] unless block.is_a?(Hash)

      merged = {}
      Array(block['pairs']).each do |pair|
        next unless pair.is_a?(Hash)

        id = pair['id'].to_s.strip
        label = pair['label'].to_s.strip
        next if id.blank? && label.blank?

        n = integer_or_nil(pair['n_cells']) || default_n_cells
        key = [id, label]
        entry = merged[key] ||= { 'id' => id.presence, 'label' => label.presence, 'n_cells' => nil }
        entry['n_cells'] = (entry['n_cells'] || 0) + n if n
      end
      merged.values.sort_by { |e| [-(e['n_cells'] || 0), e['label'].to_s, e['id'].to_s] }
    end

    def integer_or_nil(value)
      return nil if value.nil? || value.to_s.strip.empty?

      Integer(value)
    rescue ArgumentError, TypeError
      nil
    end
  end
end
