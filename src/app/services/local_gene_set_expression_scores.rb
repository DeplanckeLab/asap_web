# frozen_string_literal: true

require 'open3'
require 'set'
require 'tempfile'

# Score of a gene set of the project (local collection or manual set): the mean expression of its rows in each cell.
# ASAP.jar computes it while reading the dataset (ModuleScore -m mean): at 1 million cells, the rows themselves are
# too large to pass through Ruby.
class LocalGeneSetExpressionScores
  LOCAL_COLLECTION_PREFIX = 'local_collection'
  MANUAL_COLLECTION_ID = 'manual_local'

  def initialize(project)
    @project = project
  end

  # run_command: called with the java command line, returns its stdout and raises when it fails
  # (GeneSetItemModuleScore passes the runner that records the pid, so that the request can be canceled).
  def call(item_id_raw:, loom_path:, dataset_path:, run_command: nil)
    row_indexes = row_indexes_for(item_id_raw, loom_path)
    dataset = dataset_path.to_s.strip
    dataset = "/#{dataset}" unless dataset.start_with?('/')
    run_command ||= method(:capture_command)

    stdout = Tempfile.create(['gene_set_rows', '.txt']) do |file|
      file.write(row_indexes.join(','))
      file.flush
      run_command.call([
        'java', '-jar', File.join(ENV.fetch('LOCAL_ASAP_RUN_DIR'), 'ASAP.jar'),
        '-T', 'ModuleScore', '-m', 'mean',
        '-loom', loom_path.to_s,
        '-indexes_file', file.path,
        '-dataset', dataset
      ])
    end

    parsed = Basic.safe_parse_json(stdout, {})
    raise ArgumentError, "Gene set score failed: #{parsed['displayed_error']}" if parsed['displayed_error'].present?

    scores = parsed['scores']
    raise ArgumentError, 'Failed to compute expression values for gene set' unless scores.is_a?(Array) && scores.any?

    scores
  end

  private

  # Loom rows (0-based, sorted) of every member of the gene set
  def row_indexes_for(item_id_raw, loom_path)
    item = find_local_or_manual_gene_set_item(item_id_raw)
    raise ArgumentError, 'Gene set item not found' unless item

    # Every row of every member: make.unique copies ("Flg", "Flg.1") share an Accession and all
    # enter the score; a row named by two members counts once.
    dataset_lookup = dataset_stable_lookup(loom_path)
    stable_ids = Array(item[:genes]).flat_map do |gene|
      next [] unless gene.is_a?(Hash)

      AsapData::DatasetStableLookup.resolve_stable_ids(
        dataset_lookup,
        symbol: gene[:symbol],
        ensembl_id: gene[:ensembl_id],
        stable_id: gene[:stable_id]
      )
    end.uniq
    raise ArgumentError, 'No genes from this gene set are present in the dataset' if stable_ids.empty?

    stable_id_vector = H5DataService.get_metadata_vector(loom_path.to_s, '/row_attrs/_StableID')
    raise ArgumentError, 'Failed to read gene stable IDs from loom' unless stable_id_vector.is_a?(Array) && stable_id_vector.any?

    wanted = {}
    stable_ids.each { |sid| wanted[sid.to_s] = true }
    row_indexes = []
    stable_id_vector.each_with_index do |value, idx|
      key = value.to_s.strip
      row_indexes << idx if wanted[key]
    end
    raise ArgumentError, 'No matching gene rows found in the loom for this gene set' if row_indexes.empty?

    row_indexes
  end

  def capture_command(cmd)
    stdout, stderr, status = Open3.capture3(*cmd)
    return stdout if status.success?

    message = Basic.safe_parse_json(stdout, {})['displayed_error'].presence || stderr.to_s.strip[0..500]
    raise ArgumentError, "Gene set score failed: #{message.presence || "exit status #{status.exitstatus}"}"
  end

  def find_local_or_manual_gene_set_item(item_id_raw)
    local_collection_id = parse_local_collection_id_from_item_id(item_id_raw)
    if local_collection_id
      local_collection = GeneSetCollection.find_by(id: local_collection_id, project_id: @project.id)
      return nil unless local_collection

      payload = load_collection_payload(local_collection.file_key, local_collection.name)
      return Array(payload['items']).map { |item| normalize_item(item) }.compact.find do |item|
        item[:id].to_s == item_id_raw
      end
    end

    return find_manual_item(item_id_raw) if item_id_raw.start_with?("#{MANUAL_COLLECTION_ID}:")

    nil
  end

  def parse_local_collection_id_from_item_id(item_id)
    match = item_id.to_s.strip.match(/\A#{Regexp.escape(LOCAL_COLLECTION_PREFIX)}:(\d+):/)
    match ? match[1].to_i : nil
  end

  def find_manual_item(item_id)
    payload = load_payload_file(collections_dir + 'manual_gene_sets.json', 'Manual Gene Sets')
    Array(payload['items']).each do |raw_item|
      normalized = normalize_item(raw_item)
      next unless normalized
      return normalized if normalized[:id].to_s == item_id.to_s
    end
    nil
  end

  def load_collection_payload(file_key, collection_label)
    path = collections_dir + "#{file_key}.json"
    load_payload_file(path, collection_label)
  end

  def load_payload_file(path, collection_label)
    return { 'collection' => collection_label.to_s, 'items' => [] } unless File.exist?(path)

    parsed = Basic.safe_parse_json(File.read(path), {})
    parsed = {} unless parsed.is_a?(Hash)
    parsed['collection'] = collection_label.to_s
    parsed['items'] = Array(parsed['items'])
    parsed
  end

  def collections_dir
    @project.data_dir + 'gene_set_collections'
  end

  def normalize_item(raw_item)
    return nil unless raw_item.is_a?(Hash)

    item_id = raw_item['id'].to_s.strip
    item_identifier = raw_item['identifier'].to_s.strip
    item_name = raw_item['name'].to_s.strip
    return nil if item_id.blank? && item_identifier.blank?

    item_id = "#{MANUAL_COLLECTION_ID}:#{item_identifier}" if item_id.blank?
    genes = Array(raw_item['genes']).filter_map do |gene|
      next unless gene.is_a?(Hash)

      symbol = gene['symbol'].to_s.strip
      ensembl_id = gene['ensembl_id'].to_s.strip
      stable_id = gene['stable_id'].to_s.strip
      next if symbol.blank? && ensembl_id.blank? && stable_id.blank?

      {
        symbol: symbol,
        ensembl_id: ensembl_id,
        stable_id: stable_id,
        gene_id: gene['gene_id'].to_i > 0 ? gene['gene_id'].to_i : nil
      }
    end
    {
      id: item_id,
      identifier: item_identifier,
      name: item_name,
      genes: genes
    }
  end

  def dataset_stable_lookup(loom_path)
    autocomplete_file = loom_path.dirname + 'autocomplete_genes.json'
    parsed = AsapData::DatasetStableLookup.from_autocomplete_json_file(autocomplete_file.to_s)
    return parsed.merge(source: :autocomplete_json) if parsed

    AsapData::DatasetStableLookup.from_loom(loom_path).merge(source: :extract_metadata)
  end
end
