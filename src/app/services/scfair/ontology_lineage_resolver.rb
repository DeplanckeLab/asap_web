# frozen_string_literal: true

module Scfair
  # Ontology term lookups and descent checks for the scFAIR validator.
  #
  # schema.md General Requirements, "Descendants and cross-referenced terms": a descendant of X is any
  # term in the transitive is_a closure below X, counting the genus of logical definitions
  # (intersection_of); part_of and other relations are not followed. The closure is computed in
  # collected-metazoan for the ontologies merged into it (rules.yaml ontology_lineage.merged_prefixes,
  # loaded by ASAP as the merged_product_tag ontology), and in the ontology itself otherwise (standalone
  # ontologies such as ZFS, HAO, PO, PECO, PSO, and EFO, MONDO, PATO, HANCESTRO/AfPO, CHEBI). "X itself is
  # included only where the text says so": descent and descendant_of? are strict unless include_self: true.
  #
  # The closure comes from cell_ontology_terms.isa_lineage (rake extract_ids_from_ontologies): the ids of
  # the is_a / genus ancestors of a row within its own ontology file. A check is :unknown when ASAP lacks
  # the data: the root's ontology is not loaded, or its isa_lineage has not been computed with the current
  # format (cell_ontologies.isa_lineage_version, e.g. on a database not yet reloaded). descendant_of? then
  # falls back to cell_ontology_terms.lineage, the older lineage that also follows part_of and
  # cross-reference bridges (the behaviour before the is_a lineage); OntologySemanticsValidator reports
  # :unknown as "not verified" instead.
  class OntologyLineageResolver
    Check = Struct.new(:status, :reason)

    def self.isa_lineage_columns?
      CellOntologyTerm.column_names.include?('isa_lineage') &&
        CellOntology.column_names.include?('isa_lineage_version')
    rescue StandardError
      false
    end

    def initialize
      @terms_by_identifier = {}
      @merged_copies = {}
      @ontologies_by_tag = {}
      @ontology_has_terms = {}
      @rows = {}
      @checks = {}
    end

    def register(identifier)
      return if identifier.blank? || @terms_by_identifier.key?(identifier)
      @terms_by_identifier[identifier] = CellOntologyTerm.active_original_by_identifier(identifier)
    end

    # True for an active original term, or, for a prefix merged into collected-metazoan whose own
    # ontology ASAP does not load (e.g. RnorDv:, GgalDv:), for the non-obsolete copy in the merged product.
    def exists?(identifier)
      register(identifier)
      return true if @terms_by_identifier[identifier].present?

      merged_copy(identifier).present?
    end

    # False when ASAP holds no ontology file that can contain identifier: neither its own ontology
    # (cell_ontologies.tag = prefix, with terms) nor, for a merged prefix, the merged product.
    def ontology_loaded_for?(identifier)
      prefix = Rules.ontology_term_prefix(identifier)
      return false if prefix.blank?
      return true if ontology_with_terms?(ontology_for_tag(prefix))

      merged_prefix?(prefix) && ontology_with_terms?(merged_product)
    end

    # :yes, :no or :unknown (see the class comment). include_self: true counts the root itself.
    def descent(identifier, root_identifier, include_self: false)
      check(identifier, root_identifier, include_self: include_self).status
    end

    # Check struct (status, reason); reason explains an :unknown status.
    def check(identifier, root_identifier, include_self: false)
      identifier = identifier.to_s.strip
      root_identifier = root_identifier.to_s.strip
      return Check.new(:no, nil) if identifier.empty? || root_identifier.empty?
      return Check.new(include_self ? :yes : :no, nil) if identifier == root_identifier

      @checks[[identifier, root_identifier]] ||= compute_check(identifier, root_identifier)
    end

    # Boolean descent. Strict by default (the schema's "descendant of X" excludes X); include_self: true
    # for "X or one of its descendants". When the is_a lineage cannot answer (:unknown), the older lineage
    # (cell_ontology_terms.lineage) decides, as before the is_a lineage existed.
    def descendant_of?(identifier, root_identifier, include_self: false)
      case descent(identifier, root_identifier, include_self: include_self)
      when :yes then true
      when :no then false
      else legacy_descendant_of?(identifier, root_identifier)
      end
    end

    # Rows already read by the caller (the fix form autocomplete reads up to 1000 candidates), so that
    # checking them does not query each term again. Each entry: [row id, identifier, cell_ontology_id,
    # isa_lineage, lineage] of an active original row (original: true, not obsolete, active ontology).
    PreloadedRow = Struct.new(:id, :identifier, :isa_lineage, :lineage)

    def preload_rows(entries)
      Array(entries).each do |row_id, identifier, cell_ontology_id, isa_lineage, lineage|
        identifier = identifier.to_s
        next if identifier.empty?

        row = PreloadedRow.new(row_id, identifier, isa_lineage, lineage)
        @rows[[cell_ontology_id, identifier]] ||= row
        @terms_by_identifier[identifier] ||= row
      end
      self
    end

    private

    def compute_check(identifier, root_identifier)
      primary = context_for(root_identifier)
      first = check_in(primary, identifier, root_identifier)
      return first if %i[yes no].include?(first.status)

      # A term missing from collected-metazoan (e.g. a CL term newer than ASAP's Uberon release) is
      # looked up in its own ontology file when that file also holds the root.
      own = ontology_for_tag(Rules.ontology_term_prefix(identifier))
      if own && primary && own.id != primary.id
        second = check_in(own, identifier, root_identifier)
        return second if second.status == :yes
      end
      return Check.new(:no, nil) if first.status == :missing_term

      first
    end

    # :yes / :no, :missing_term (identifier absent from that ontology file), or :unknown with a reason.
    def check_in(ontology, identifier, root_identifier)
      root_prefix = Rules.ontology_term_prefix(root_identifier)
      unless ontology_with_terms?(ontology)
        return Check.new(:unknown, "the #{ontology&.tag || root_prefix} ontology holding #{root_identifier} is not loaded in ASAP")
      end
      unless lineage_ready?(ontology)
        return Check.new(:unknown, "the is_a lineage of #{ontology.tag} is not computed in ASAP (rake extract_ids_from_ontologies)")
      end

      root_row = row_in(ontology, root_identifier)
      return Check.new(:unknown, "#{root_identifier} is not in the #{ontology.tag} ontology loaded in ASAP") unless root_row

      term_row = row_in(ontology, identifier)
      return Check.new(:missing_term, nil) unless term_row

      lineage = term_row.isa_lineage
      return Check.new(:unknown, "the is_a lineage of #{identifier} is not computed in ASAP") if lineage.nil?

      Check.new(lineage.split(',').include?(root_row.id.to_s) ? :yes : :no, nil)
    end

    def legacy_descendant_of?(identifier, root_identifier)
      register(identifier)
      register(root_identifier)
      term = @terms_by_identifier[identifier]
      root = @terms_by_identifier[root_identifier]
      return false if term.nil? || root.nil?
      return true if term.id == root.id

      term.lineage.to_s.split(',').include?(root.id.to_s)
    end

    # The ontology file in which descendants of root_identifier are computed.
    def context_for(root_identifier)
      prefix = Rules.ontology_term_prefix(root_identifier)
      return nil if prefix.blank?
      return merged_product if merged_prefix?(prefix)

      ontology_for_tag(prefix)
    end

    def merged_prefix?(prefix)
      Rules.ontology_lineage_merged_prefixes.include?(prefix.to_s)
    end

    def merged_product
      tag = Rules.ontology_lineage_merged_product_tag
      tag.present? ? ontology_for_tag(tag) : nil
    end

    def merged_copy(identifier)
      return @merged_copies[identifier] if @merged_copies.key?(identifier)

      @merged_copies[identifier] = find_merged_copy(identifier)
    end

    def find_merged_copy(identifier)
      return nil unless merged_prefix?(Rules.ontology_term_prefix(identifier))
      return nil if CellOntologyTerm.where(identifier: identifier.to_s, original: true).exists?

      product = merged_product
      return nil unless product

      CellOntologyTerm.where(cell_ontology_id: product.id, identifier: identifier.to_s, obsolete: false).first
    end

    def ontology_for_tag(tag)
      return nil if tag.blank?
      return @ontologies_by_tag[tag] if @ontologies_by_tag.key?(tag)

      active = CellOntology.where(obsolete: false)
      @ontologies_by_tag[tag] = active.find_by(tag: tag) || active.where('LOWER(tag) = ?', tag.downcase).first
    end

    def ontology_with_terms?(ontology)
      return false unless ontology
      return @ontology_has_terms[ontology.id] if @ontology_has_terms.key?(ontology.id)

      @ontology_has_terms[ontology.id] = CellOntologyTerm.where(cell_ontology_id: ontology.id).exists?
    end

    def lineage_ready?(ontology)
      self.class.isa_lineage_columns? &&
        ontology.isa_lineage_version.to_i == AsapData::OntologyIsaLineage::FORMAT_VERSION
    end

    # The row of identifier inside the ontology file (its original, or the copy that file imports).
    def row_in(ontology, identifier)
      key = [ontology.id, identifier]
      return @rows[key] if @rows.key?(key)

      @rows[key] = CellOntologyTerm.where(cell_ontology_id: ontology.id, identifier: identifier)
                                   .order(original: :desc, id: :asc)
                                   .select(:id, :identifier, :isa_lineage)
                                   .first
    end
  end
end
