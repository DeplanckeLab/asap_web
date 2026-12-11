desc '####################### extract ids from ontologies'
task extract_ids_from_ontologies: :environment do
  require 'ostruct'
  puts 'Executing...'

  now = Time.now

  data_dir_value = if defined?(APP_CONFIG) && APP_CONFIG.respond_to?(:[])
                     APP_CONFIG[:data_dir]
                   end
  data_dir_value = ENV['DATA_DIR'] if data_dir_value.blank?
  data_dir_value = '/data/asap/' if data_dir_value.blank?
  data_dir = Pathname.new(data_dir_value)
  ontology_dir = data_dir + 'ontologies'
  latest_asap_data_version = 5
  remote_db_version = ENV['ASAP2_REMOTE_DB'].presence
  if remote_db_version.blank?
    configured_versions = if defined?(Asap2RemoteRecord::REMOTE_DB_NAMES)
                            Asap2RemoteRecord::REMOTE_DB_NAMES.map(&:to_s)
                          else
                            []
                          end
    newest_configured = configured_versions
                          .map { |name| [name, name[/\Aasap_data_v(\d+)\z/, 1]&.to_i] }
                          .select { |(_name, ver)| ver.present? }
                          .max_by { |(_name, ver)| ver }
    remote_db_version = newest_configured&.first || "asap_data_v#{latest_asap_data_version}"
  end
  puts "Using remote gene DB: #{remote_db_version}"

  def normalize_ontology_identifier(raw)
    AsapData::OntologyLineageBridges.normalize_identifier(raw)
  end

  def add_lineage(tmp, cur_id, h_parents)
    if tmp && cur_id && h_parents && h_parents[cur_id] && !h_parents[cur_id].empty?
      h_parents[cur_id].each do |k|
        unless tmp.include?(k)
          tmp.push(k)
          tmp = add_lineage(tmp, k, h_parents)
        end
      end
    end
    tmp
  end

  def record_child!(h_children, parent_id, child_id)
    return if parent_id.blank? || child_id.blank?

    h_children[parent_id] ||= []
    h_children[parent_id].push(child_id) unless h_children[parent_id].include?(child_id)
  end

  ## get all terms by id
  h_co = {}
  CellOntology.all.map { |co| h_co[co.id] = co }
  h_terms = {}
  h_terms2 = {}
  h_parents_by_id = {}
  CellOntologyTerm.all.to_a.select { |cot|
    co = h_co[cot.cell_ontology_id]
    cot.identifier && cot.identifier.match(/^#{co.tag}/)
  }.each do |cot|
    h_terms[cot.identifier] = cot
    h_terms2[cot.id] = cot
  end
  known_identifiers = h_terms.keys.to_set

  h_children = {}
  h_node_gene_ids = {}
  h_node_term_ids = {}

  CellOntology.all.each do |co|
    if ENV['ONTOLOGY_TAG'].present? && co.tag != ENV['ONTOLOGY_TAG']
      puts "=> Skipping #{co.name} (ONTOLOGY_TAG=#{ENV['ONTOLOGY_TAG']})"
      next
    end

    puts "=> Treating #{co.name}"

    ## get genes
    puts ' - get genes...'
    h_genes = {}
    organism_ids = co.organisms.map(&:id)
    organism_ids_i = organism_ids.map(&:to_i).uniq
    if organism_ids_i.any?
      RemoteGene.with_remote(remote_db_version) do
        RemoteGene.where(organism_id: organism_ids_i).pluck(:id, :ensembl_id).each do |id, ensembl_id|
          e = ensembl_id.to_s
          next if e.blank?

          h_genes[e] = OpenStruct.new(id: id.to_i, ensembl_id: e)
        end
      end
    end

    cots = co.cell_ontology_terms
    next unless cots

    puts ' - update parents and related gene and term ids...'

    # In batches: .each would keep every row of the ontology loaded on co until the end of the task (ChEBI: about
    # 220,000 rows, on top of the copies already held in h_terms).
    co.cell_ontology_terms.find_each do |cot|
      h_cot = Basic.safe_parse_json(cot.content_json, {})
      # A term can be stored several times: once in its own ontology (original) and as copies in
      # other files. Copies in multi-species merges (Uberon collected-metazoan) carry most
      # cross-ontology links (e.g. CTENO:0000024 is_a UBERON:0000069, CL:0000000 xref XAO:0003012):
      # attach their links to the canonical (original) term, whose lineage the validators read.
      # Copies imported by other files (e.g. EFO's PO terms) stay attached to the copy (unused).
      canonical = h_terms[cot.identifier]
      node_id = if canonical && (canonical.id == cot.id || AsapData::OntologyLineageBridges.merged_product_tag?(co.tag))
                  canonical.id
                else
                  cot.id
                end
      tmp_list = []
      h_cot.each_key do |k|
        if h_cot[k].is_a?(Array)
          tmp_list += h_cot[k]
        elsif h_cot[k].is_a?(Hash)
          h_cot[k].each_key do |k2|
            tmp_list += h_cot[k][k2] if h_cot[k][k2]
          end
        end
      end
      tmp_list.uniq!

      is_a_terms = Array(h_cot['is_a']).map { |e| normalize_ontology_identifier(e) }
      part_of_terms = AsapData::OntologyLineageBridges.part_of_parent_identifiers(h_cot)
      bridge_terms = AsapData::OntologyLineageBridges.outbound_bridge_terms(
        cot.identifier,
        h_cot,
        known_identifiers,
        has_native_parent: is_a_terms.any? || part_of_terms.any?
      )
      reverse_targets = AsapData::OntologyLineageBridges.reverse_bridge_parent_for(
        cot.identifier,
        h_cot,
        known_identifiers
      )

      parent_ids = []
      parent_ids |= is_a_terms.map { |e| h_terms[e]&.id }.compact
      parent_ids |= part_of_terms.map { |e| h_terms[e]&.id }.compact
      parent_ids |= bridge_terms.map { |e| h_terms[e]&.id }.compact
      parent_ids -= [node_id]
      parent_ids.select! do |parent_id|
        AsapData::OntologyLineageBridges.lineage_link_allowed?(cot.identifier, h_terms2[parent_id]&.identifier)
      end

      h_parents_by_id[node_id] ||= []
      h_parents_by_id[node_id] |= parent_ids

      is_a_terms.each do |e|
        next unless h_terms[e] && h_terms[cot.identifier]

        record_child!(h_children, h_terms[e].id, h_terms[cot.identifier].id)
      end
      part_of_terms.each do |e|
        next unless h_terms[e] && h_terms[cot.identifier]

        record_child!(h_children, h_terms[e].id, h_terms[cot.identifier].id)
      end
      bridge_terms.each do |e|
        next unless h_terms[e] && h_terms[cot.identifier]

        record_child!(h_children, h_terms[e].id, h_terms[cot.identifier].id)
      end

      # Collected Uberon xrefs point at species terms: make this term a parent of those targets.
      reverse_targets.each do |target_identifier|
        target = h_terms[target_identifier]
        next unless target
        next if target.id == node_id
        next unless AsapData::OntologyLineageBridges.lineage_link_allowed?(target_identifier, cot.identifier)

        h_parents_by_id[target.id] ||= []
        h_parents_by_id[target.id] |= [node_id]
        record_child!(h_children, node_id, target.id)
      end

      h_node_gene_ids[cot.id] = tmp_list.map { |e| h_genes[e] ? h_genes[e].id : nil }.compact
      h_node_term_ids[cot.id] = tmp_list.map { |e| h_terms[e] ? h_terms[e].id : nil }.compact
    end
  end

  puts ' - write parents, lineages, and related gene ids...'
  # Written in batches of 1,000 rows (one update! per row took about 6 minutes and 1.4 GB for the
  # 220,000 terms of ChEBI). As with update!, a row whose values are unchanged is not written, and a written row
  # gets a new updated_at.
  lineage_columns = %w[node_gene_ids node_term_ids parent_term_ids lineage]
  lineage_writes = []
  flush_lineage_writes = lambda do
    next if lineage_writes.empty?

    connection = CellOntologyTerm.connection
    rows = lineage_writes.map { |id, values| "(#{Integer(id)}, #{values.map { |v| connection.quote(v) }.join(', ')})" }
    connection.execute(<<~SQL.squish)
      UPDATE cell_ontology_terms AS t
      SET #{lineage_columns.map { |c| "#{c} = v.#{c}" }.join(', ')}, updated_at = #{connection.quote(Time.current)}
      FROM (VALUES #{rows.join(', ')}) AS v(id, #{lineage_columns.join(', ')})
      WHERE t.id = v.id
    SQL
    lineage_writes.clear
  end

  related_gene_ids = {}
  h_parents_by_id.each_key do |k|
    parent_ids = Array(h_parents_by_id[k]).uniq
    h_parents_by_id[k] = parent_ids
    lineage = add_lineage([], k, h_parents_by_id)

    lineage.each do |ancestor_id|
      related_gene_ids[ancestor_id] ||= []
      related_gene_ids[ancestor_id] += Array(h_node_gene_ids[ancestor_id])
    end

    next unless h_terms2[k]

    values = [Array(h_node_gene_ids[k]).join(','), Array(h_node_term_ids[k]).join(','), parent_ids.join(','),
              lineage.join(',')]
    next if lineage_columns.zip(values).all? { |column, value| h_terms2[k].public_send(column) == value }

    lineage_writes << [k, values]
    flush_lineage_writes.call if lineage_writes.size >= 1_000
  end
  flush_lineage_writes.call

  related_gene_ids.each_key do |k|
    next unless h_terms2[k]

    h_terms2[k].update!(related_gene_ids: related_gene_ids[k].uniq.join(','))
  end

  h_children.each_key do |e|
    next unless h_terms2[e]

    h_terms2[e].update!(children_term_ids: Array(h_children[e]).join(','))
  end

  # The lineage written above (lineage, parent_term_ids, children_term_ids, related_gene_ids) also follows
  # part_of and cross-ontology bridges; ASAP's gene sets and annotation types read it. The scFAIR
  # validator reads isa_lineage instead: is_a plus intersection_of genus, within each ontology file
  # (scFAIR schema.md "Descendants and cross-referenced terms"; AsapData::OntologyIsaLineage).
  puts ' - write is_a lineages (scFAIR descendants)...'
  CellOntology.all.each do |co|
    next if ENV['ONTOLOGY_TAG'].present? && co.tag != ENV['ONTOLOGY_TAG']

    puts "   #{co.tag}: #{AsapData::OntologyIsaLineage.compute_for_ontology!(co)}"
  end

  puts "extract_ids_from_ontologies finished in #{(Time.now - now).round(1)}s"
end
