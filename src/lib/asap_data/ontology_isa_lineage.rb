# frozen_string_literal: true

require 'set'

module AsapData
  # The is_a lineage read by the scFAIR validator (cell_ontology_terms.isa_lineage).
  #
  # scFAIR schema.md, General Requirements, "Descendants and cross-referenced terms": a descendant of X
  # is any term in the transitive is_a closure below X, counting the genus of logical definitions
  # (intersection_of in OBO); other relations such as part_of are not followed. Cross-reference bridges
  # (xref, consider, replaced_by, def, relationship) are not followed either.
  #
  # The closure is computed inside one ontology file (one CellOntology): every row of the file, original
  # terms and the copies it imports, with links to identifiers of the same file only. The ontology that
  # ASAP loads from Uberon collected-metazoan therefore holds the collected-metazoan closure of every
  # merged term (CL, FBbt, ZFA, HsapDv, RnorDv, ...), and a standalone ontology (ZFS, HAO, PO, PECO, PSO,
  # EFO, MONDO, HANCESTRO, ...) its own closure. Scfair::OntologyLineageResolver picks the file.
  #
  # cell_ontology_terms.lineage (rake extract_ids_from_ontologies, OntologyLineageBridges) is a different,
  # wider lineage (part_of, cross-ontology bridges) kept for ASAP's gene sets and annotation types.
  module OntologyIsaLineage
    # Stored in cell_ontologies.isa_lineage_version once isa_lineage is computed for an ontology.
    FORMAT_VERSION = 1
    WRITE_BATCH_SIZE = 1_000

    module_function

    # Parents of one term stanza (a content_json hash): its is_a targets and the genus of its
    # intersection_of axioms. A genus is an intersection_of entry without a relation ("UBERON:0000105");
    # differentiae ("in_taxon NCBITaxon:9606", "RO:0002162 NCBITaxon:7227") are not parents.
    def parent_identifiers(h_cot)
      return [] unless h_cot.is_a?(Hash)

      is_a = Array(h_cot['is_a'])
      genus = Array(h_cot['intersection_of']).reject { |entry| entry.to_s.strip.include?(' ') }
      (is_a + genus).filter_map do |entry|
        identifier = OntologyLineageBridges.normalize_identifier(entry)
        identifier.presence
      end.uniq
    end

    # { identifier => [ancestor identifiers] } from { identifier => [parent identifiers] }. Only parents
    # that are keys are followed, so the closure stays inside the file. Cycles are tolerated; a term is
    # never its own ancestor.
    def ancestors_by_identifier(parents_by_identifier)
      parents = parents_by_identifier.transform_values do |list|
        Array(list).select { |parent| parents_by_identifier.key?(parent) }
      end
      memo = {}
      parents.each_key { |identifier| memo[identifier] = closure_of(identifier, parents, memo) }
      memo
    end

    def closure_of(identifier, parents, memo)
      seen = Set.new
      stack = parents[identifier].dup
      until stack.empty?
        parent = stack.pop
        next unless seen.add?(parent)

        if (known = memo[parent])
          seen.merge(known)
        else
          stack.concat(parents[parent])
        end
      end
      seen.delete(identifier)
      seen.to_a
    end

    # Ancestor row ids of each row of one ontology file, from [[id, identifier, content_json], ...].
    # Several rows with one identifier (should not happen) share the lineage of that identifier.
    def lineage_ids_by_row(rows)
      ids_by_identifier = Hash.new { |hash, key| hash[key] = [] }
      parents = {}
      rows.each do |id, identifier, content_json|
        next if identifier.blank?

        ids_by_identifier[identifier] << id
        h_cot = content_json.is_a?(Hash) ? content_json : Basic.safe_parse_json(content_json, {})
        parents[identifier] = (Array(parents[identifier]) | parent_identifiers(h_cot))
      end

      ancestors = ancestors_by_identifier(parents)
      rows.each_with_object({}) do |(id, identifier, _content), out|
        next if identifier.blank?

        out[id] = Array(ancestors[identifier]).flat_map { |ancestor| ids_by_identifier[ancestor] }.uniq.sort
      end
    end

    def columns_present?
      CellOntologyTerm.column_names.include?('isa_lineage') &&
        CellOntology.column_names.include?('isa_lineage_version') &&
        CellOntology.column_names.include?('obo_format_version')
    end

    # Computes and stores isa_lineage for every row of cell_ontology, then marks the ontology with
    # FORMAT_VERSION. Requires content_json parsed with intersection_of (obo_format_version current);
    # otherwise the ontology is left unmarked, so the validator reports its descents as not verified.
    # Returns a one-line status for the rake log.
    def compute_for_ontology!(cell_ontology)
      return 'skipped: run db:migrate (isa_lineage columns missing)' unless columns_present?

      if cell_ontology.obo_format_version.to_i != OntologyOboParsing::FORMAT_VERSION
        cell_ontology.update_columns(isa_lineage_version: nil)
        return 'skipped: content parsed before intersection_of was kept; run SKIP_DOWNLOAD=1 rake load_ontologies first'
      end

      rows = CellOntologyTerm.where(cell_ontology_id: cell_ontology.id).pluck(:id, :identifier, :content_json)
      lineages = lineage_ids_by_row(rows)
      write_lineages!(lineages)
      cell_ontology.update_columns(isa_lineage_version: FORMAT_VERSION)
      "is_a lineage computed for #{lineages.size} terms"
    end

    def write_lineages!(lineages_by_id)
      connection = CellOntologyTerm.connection
      table = connection.quote_table_name(CellOntologyTerm.table_name)
      lineages_by_id.each_slice(WRITE_BATCH_SIZE) do |batch|
        values = batch.map do |id, ancestor_ids|
          "(#{Integer(id)}, #{connection.quote(ancestor_ids.join(','))})"
        end
        connection.execute(<<~SQL.squish)
          UPDATE #{table} AS t SET isa_lineage = v.isa_lineage
          FROM (VALUES #{values.join(', ')}) AS v(id, isa_lineage)
          WHERE t.id = v.id
        SQL
      end
    end
  end
end
