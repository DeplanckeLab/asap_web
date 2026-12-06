# frozen_string_literal: true

# scFAIR schema 7.1.0 Appendix B (B.1 Taxon-neutral core and clade-specific ontologies) added
# ontologies for more invertebrate clades and for plants. Registers them so `rake load_ontologies`
# (then `rake extract_ids_from_ontologies` for lineages) can import their terms, links them to the
# matching annotation types, and widens FBbt from D. melanogaster to Diptera (like FBdv).
#
# tax_ids are NCBI clade nodes (CellOntology#applies_to_tax_id?: organism = node or descendant).
# TO (Plant Trait Ontology) is not registered: the schema documents it but does not validate it.
class AddScfairCladeSpecificCellOntologies < ActiveRecord::Migration[7.2]
  ONTOLOGIES = [
    { tag: 'XAO', name: 'Xenopus Anatomy Ontology', tax_ids: '8353',
      types: %w[cell_type tissue developmental_stage] },
    { tag: 'CEPH', name: 'Cephalopod Ontology', tax_ids: '6605',
      types: %w[cell_type tissue] },
    { tag: 'CTENO', name: 'Ctenophore Ontology', tax_ids: '10197',
      types: %w[cell_type tissue developmental_stage] },
    { tag: 'PORO', name: 'Porifera Ontology', tax_ids: '6040',
      types: %w[cell_type tissue] },
    { tag: 'HAO', name: 'Hymenoptera Anatomy Ontology', tax_ids: '7399',
      types: %w[tissue] },
    { tag: 'PO', name: 'Plant Ontology', tax_ids: '33090',
      types: %w[cell_type tissue developmental_stage] },
    { tag: 'PSO', name: 'Plant Stress Ontology', tax_ids: '33090',
      types: %w[disease] },
    { tag: 'PECO', name: 'Plant Experimental Conditions Ontology', tax_ids: '33090',
      types: [] }
  ].freeze

  DIPTERA = '7147'
  D_MELANOGASTER = '7227'

  def up
    ONTOLOGIES.each do |cfg|
      slug = cfg[:tag].downcase
      co = CellOntology.find_or_initialize_by(tag: cfg[:tag])
      co.assign_attributes(
        name: cfg[:name],
        format: 'obo',
        tax_ids: cfg[:tax_ids],
        file_url: "http://purl.obolibrary.org/obo/#{slug}.obo",
        url: "https://obofoundry.org/ontology/#{slug}.html",
        obsolete: false
      )
      co.save!

      cfg[:types].each { |type_name| link_type(type_name, co.id) }
    end

    execute("UPDATE cell_ontologies SET tax_ids = '#{DIPTERA}' WHERE tag = 'FBbt'")
  end

  def down
    execute("UPDATE cell_ontologies SET tax_ids = '#{D_MELANOGASTER}' WHERE tag = 'FBbt'")

    ONTOLOGIES.each do |cfg|
      co = CellOntology.find_by(tag: cfg[:tag])
      next unless co

      cfg[:types].each { |type_name| unlink_type(type_name, co.id) }
      execute("DELETE FROM cell_ontology_terms WHERE cell_ontology_id = #{co.id.to_i}")
      co.destroy!
    end
  end

  private

  def link_type(type_name, cell_ontology_id)
    ott = OntologyTermType.find_by(name: type_name)
    return unless ott

    ids = id_list(ott)
    return if ids.include?(cell_ontology_id)

    ott.update!(cell_ontology_ids: (ids + [cell_ontology_id]).join(','))
  end

  def unlink_type(type_name, cell_ontology_id)
    ott = OntologyTermType.find_by(name: type_name)
    return unless ott

    ott.update!(cell_ontology_ids: (id_list(ott) - [cell_ontology_id]).join(','))
  end

  def id_list(ott)
    ott.cell_ontology_ids.to_s.split(',').map(&:strip).reject(&:blank?).map(&:to_i)
  end
end
