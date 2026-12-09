# frozen_string_literal: true

# Builds matrix-style TSV {raw_content} for {MetadataImportPrepareStaging} from a source {Annot}
# (same shape as user paste / file matrix import: header row + id/value rows).
#
# The identifiers are the ones ParseMetadata (ASAP.jar, "-col first") looks up in the target loom:
# /col_attrs/CellID for cells, /row_attrs/Accession or /row_attrs/Gene for genes. _StableID is a row
# index within one loom, so it cannot pair rows of two projects (ParseMetadata does not match it
# either: an import keyed by it wrote nothing).
#
# A gene is keyed by its Accession, or by its Gene when the Accession is "__unknown" or blank.
# Accession is not unique (the R make.unique copies Flg, Flg.1 share Flg's Ensembl ID), and
# ParseMetadata gives a key's value to every target row holding that key. So the rows sharing a key
# are sent once when they hold the same value, and left out with a warning when they differ.
class MetadataImportMatrixFromAnnotBuilder
  CELL_ID_PATH = "/col_attrs/CellID"
  GENE_ACCESSION_PATH = "/row_attrs/Accession"
  GENE_NAME_PATH = "/row_attrs/Gene"
  UNKNOWN_ACCESSION = "__unknown"
  MAX_LISTED_CONFLICTS = 5

  class << self
    def call(annot:)
      new(annot: annot).call
    end
  end

  def initialize(annot:)
    @annot = annot
  end

  def call
    name = @annot.name.to_s
    unless name.start_with?("/col_attrs/") || name.start_with?("/row_attrs/")
      return error("Only column or row metadata paths can be imported from another project.")
    end

    if @annot.dim.to_i == 3
      return error("This metadata shape is not supported for cross-project import.")
    end

    project = @annot.project
    user_data_dir = ENV.fetch("USER_DATA_DIR")
    loom_path = Pathname.new(user_data_dir) + project.user_id.to_s + project.key + @annot.filepath.to_s
    unless File.exist?(loom_path)
      return error("Loom file for the source metadata was not found on the server.")
    end

    metadata_type_id = name.start_with?("/col_attrs/") ? "1" : "2"
    identifiers = metadata_type_id == "1" ? cell_ids(loom_path.to_s) : gene_keys(loom_path.to_s)
    unless identifiers.is_a?(Array) && identifiers.any?
      return error(
        metadata_type_id == "1" ? "Could not read the cell names (CellID) of the source loom file." :
                                  "Could not read the gene identifiers (Accession, Gene) of the source loom file."
      )
    end

    values = H5DataService.get_metadata_vector(loom_path.to_s, name)
    unless values.is_a?(Array)
      return error("Could not read metadata values from the source loom file.")
    end

    if values.first.is_a?(Array)
      return error("This metadata cannot be imported as a single column from another project.")
    end

    if values.length != identifiers.length
      return error(
        "Identifier and value counts do not match (#{identifiers.length} vs #{values.length})."
      )
    end

    base = name.sub(%r{\A/col_attrs/}, "").sub(%r{\A/row_attrs/}, "").split("/").last.to_s
    if base.blank?
      return error("Could not determine metadata column name from the source path.")
    end

    rows, warnings = metadata_type_id == "1" ? cell_rows(identifiers, values) : gene_rows(identifiers, values)

    id_header = metadata_type_id == "1" ? "Cell names" : "Gene symbols/EnsemblIDs"
    lines = ["#{id_header}\t#{base}"]
    rows.each { |id, value| lines << "#{id}\t#{value}" }

    if lines.size < 2
      return error(["No data rows could be built for import.", *warnings].join(" "))
    end

    { ok: true, raw_content: lines.join("\n"), metadata_type_id: metadata_type_id, warnings: warnings }
  end

  private

  def error(message)
    { ok: false, error: message, status: :unprocessable_entity }
  end

  def cell_ids(loom_path)
    ids = H5DataService.get_metadata_vector(loom_path, CELL_ID_PATH)
    ids.is_a?(Array) ? ids : nil
  end

  # One key per loom row: Accession, else Gene for "__unknown" / blank, else nil.
  def gene_keys(loom_path)
    accessions = vector_or_nil(loom_path, GENE_ACCESSION_PATH)
    genes = vector_or_nil(loom_path, GENE_NAME_PATH)
    return nil if accessions.nil? && genes.nil?
    return nil if accessions && genes && accessions.length != genes.length

    Array.new((accessions || genes).length) do |idx|
      accession = accessions ? accessions[idx].to_s.strip : ""
      next accession if accession.present? && accession != UNKNOWN_ACCESSION

      gene = genes ? genes[idx].to_s.strip : ""
      gene.presence
    end
  end

  def vector_or_nil(loom_path, path)
    v = H5DataService.get_metadata_vector(loom_path, path)
    v.is_a?(Array) && v.any? ? v : nil
  end

  def cell_rows(ids, values)
    rows = []
    ids.each_with_index do |id, idx|
      id_s = id.to_s.strip
      next if id_s.empty?

      rows << [id_s, format_cell_value(values[idx])]
    end
    [rows, []]
  end

  # Rows sharing a key are one gene for ParseMetadata: send the key once if they agree.
  def gene_rows(keys, values)
    values_by_key = {}
    unkeyed = 0
    keys.each_with_index do |key, idx|
      if key.nil?
        unkeyed += 1
        next
      end

      (values_by_key[key] ||= []) << format_cell_value(values[idx])
    end

    rows = []
    conflicts = []
    values_by_key.each do |key, key_values|
      if key_values.uniq.size == 1
        rows << [key, key_values.first]
      else
        conflicts << [key, key_values.size]
      end
    end

    warnings = []
    if conflicts.any?
      listed = conflicts.first(MAX_LISTED_CONFLICTS).map { |key, n| "#{key} (#{n} rows)" }.join(", ")
      listed += ", and #{conflicts.size - MAX_LISTED_CONFLICTS} more" if conflicts.size > MAX_LISTED_CONFLICTS
      warnings << "#{conflicts.size} gene(s) are not imported and stay empty: several rows of the source " \
                  "project share the gene's Ensembl ID (or its name, for genes not in Ensembl) but hold " \
                  "different values, and the import matches genes by that ID or name: #{listed}."
    end
    if unkeyed.positive?
      warnings << "#{unkeyed} row(s) of the source project have neither an Ensembl ID nor a gene name and are not imported."
    end
    [rows, warnings]
  end

  def format_cell_value(v)
    return "" if v.nil?

    s = v.is_a?(Float) && !v.finite? ? "" : v.to_s
    s.gsub(/\t/, " ").gsub(/\r|\n/, " ")
  end
end
