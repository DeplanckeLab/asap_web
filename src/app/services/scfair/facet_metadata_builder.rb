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
  # development_stage, self_reported_ethnicity, organism) and sorted by n_cells desc.
  # Values are never capped.
  class FacetMetadataBuilder
    VERSION = 1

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
      (@extract.dig('paired_fields', 'obs') || {}).each do |id_field, block|
        name = facet_name(id_field, block)
        values = facet_values(block)
        out[name] = values if name.present? && values.any?
      end

      # Dataset-level uns pairs (organism): every cell carries the value.
      (@extract.dig('paired_fields', 'uns') || {}).each do |id_field, block|
        name = facet_name(id_field, block)
        values = facet_values(block, default_n_cells: n_obs)
        out[name] = values if name.present? && values.any?
      end
      out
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
