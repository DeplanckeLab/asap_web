# frozen_string_literal: true

module AsapData
  # Helpers for parsing OBO term stanzas into content_json hashes.
  module OntologyOboParsing
    module_function

    # Version of the content_json layout written by rake load_ontologies, stored in
    # cell_ontologies.obo_format_version after an ontology file is parsed.
    # 1: intersection_of lines are kept (content_json['intersection_of']), so the genus of logical
    #    definitions is available to AsapData::OntologyIsaLineage.
    FORMAT_VERSION = 1

    IDENTIFIER_FIELDS = %w[
      xref is_a alt_id equivalent_to consider replaced_by part_of disjoint_from intersection_of
    ].freeze

    # The value of an `intersection_of:` line without its ` ! label` comment and qualifiers, or nil for
    # another line: "UBERON:0000105" (genus), "in_taxon NCBITaxon:9606" (differentia).
    def intersection_of_entry(line)
      m = line.to_s.match(/\Aintersection_of: (.+?)( !.*)?\z/)
      return nil unless m

      value = normalize_multi_value('intersection_of', m[1])
      value.empty? ? nil : value
    end

    # Strip trailing OBO qualifiers such as ` ! label` remnants and `{sssom:...}`.
    def normalize_multi_value(field, raw)
      value = raw.to_s.gsub(/ \!$/, '').strip
      return value if value.empty?

      if IDENTIFIER_FIELDS.include?(field)
        value = value.sub(/\s*\{.*\}\s*$/, '').strip
      end
      value
    end
  end
end
