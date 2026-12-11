class Organism < ApplicationRecord
  has_many :projects
  belongs_to :ensembl_subdomain, optional: true
  
  validates :name, presence: true
  
  def display_name
    short_name.presence || name
  end

  # Several rows can share an NCBI tax_id: the Ensembl strain and breed databases of a species (mus_musculus and
  # mus_musculus_balbcj, sus_scrofa and sus_scrofa_bamei, canis_lupus_familiaris and canis_lupus_familiarisbasenji),
  # a database Ensembl renamed (canis_familiaris, then canis_lupus_familiaris), and rows marked obsolete when their
  # database left the latest Ensembl release (update_genes). The row that stands for the tax_id is, in this order:
  # 1. not obsolete;
  # 2. in the most recent Ensembl release (latest_ensembl_release; a row without one comes last), so a renamed
  #    database gives its current row even when the old row was never marked obsolete;
  # 3. with an Ensembl database name;
  # 4. the species database before its strain or breed databases, whose names are the species name plus a suffix:
  #    fewer "_"-separated parts, then the shorter name, then the name;
  # 5. the lowest id.
  # Works on any record with these attributes (Organism, or RemoteOrganism, whose table has no obsolete column).
  def self.reference_sort_key(organism)
    db_name = organism.ensembl_db_name.to_s.strip
    [
      organism.try(:obsolete) ? 1 : 0,
      -organism.latest_ensembl_release.to_i,
      db_name.empty? ? 1 : 0,
      db_name.split('_').size,
      db_name.length,
      db_name,
      organism.id.to_i
    ]
  end

  # The reference row among organisms sharing a tax_id (see reference_sort_key), or nil.
  def self.pick_reference(organisms)
    Array(organisms).compact.min_by { |organism| reference_sort_key(organism) }
  end

  # The reference organisms row for an NCBI tax_id, or nil when none has it.
  def self.reference_for_tax_id(tax_id)
    id = tax_id.to_i
    return nil unless id.positive?

    pick_reference(where(tax_id: id).to_a)
  end

  def self.selector_label(name, short_name = nil)
    org_name = name.to_s.strip
    return org_name if short_name.blank?

    short = short_name.to_s.strip
    return org_name if short == org_name
    return short if short.start_with?(org_name)

    "#{org_name} (#{short})"
  end
end
