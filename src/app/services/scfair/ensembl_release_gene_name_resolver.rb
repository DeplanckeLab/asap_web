# frozen_string_literal: true

require 'set'
require 'open3'

module Scfair
  # Resolves Ensembl display gene names for a specific release from local Ensembl dumps.
  # Mirrors update_genes.rake: gene_name when display_xref is assigned, otherwise stable_id.
  # Also keeps each gene's type (gene.biotype) and Ensembl sequence name (seq_region.name), and reads the
  # sequence names and lengths of the release's assembly (seq_region of the default coord_system versions).
  class EnsemblReleaseGeneNameResolver
    GENE_BIOTYPE_COLUMN = 1
    GENE_SEQ_REGION_COLUMN = 3
    GENE_STABLE_ID_COLUMN = 12
    DISPLAY_XREF_COLUMN = 7
    DEFAULT_VERSION_ATTRIB = 'default_version'

    def initialize
      @names_by_cache_key = {}
      @annotations_by_cache_key = {}
      @sequence_lengths_by_cache_key = {}
      @loaded_keys = Set.new
    end

    def available?
      AsapData::EnsemblAssembliesLoader.all_ensembl_base_dirs.any?
    rescue StandardError
      false
    end

    def preload!(db_type:, ensembl_db_name:, release:, ensembl_ids:)
      release = release.to_i
      return if release <= 0

      ids = Array(ensembl_ids).map { |id| normalize_id(id) }.compact.uniq
      return if ids.empty?

      key = cache_key(db_type, ensembl_db_name, release)
      return if @loaded_keys.include?(key)

      target_ids = ids.to_set
      if db_type.to_s == AsapData::EnsemblCovidLoader::SUBDOMAIN
        gtf_path = AsapData::EnsemblCovidLoader.cached_gtf_path(release: release)
        if gtf_path
          @names_by_cache_key[key] = AsapData::EnsemblCovidLoader.gene_names_from_gtf(gtf_path, target_ids)
          @annotations_by_cache_key[key] = covid_gene_annotations(gtf_path, target_ids)
          @loaded_keys << key
        end
        return
      end

      gene_path, xref_path = table_paths(db_type:, ensembl_db_name:, release:)
      return unless gene_path && xref_path

      xref_names = load_xref_names(xref_path)
      names = {}
      annotations = {}
      File.foreach(gene_path) do |line|
        line = line.force_encoding('iso-8859-1').encode('utf-8')
        parts = line.chomp.split("\t")
        next if parts.size <= GENE_STABLE_ID_COLUMN

        stable_id = normalize_id(parts[GENE_STABLE_ID_COLUMN])
        next if stable_id.blank? || !target_ids.include?(stable_id)

        display_xref_id = parts[DISPLAY_XREF_COLUMN].to_s
        names[stable_id] = gene_name_from_display_xref(display_xref_id, xref_names, stable_id)
        annotations[stable_id] = { biotype: parts[GENE_BIOTYPE_COLUMN].to_s, seq_region_id: parts[GENE_SEQ_REGION_COLUMN].to_s }
      end

      seq_region_names = load_seq_region_names(db_type:, ensembl_db_name:, release:,
                                               ids: annotations.values.map { |a| a[:seq_region_id] }.to_set)
      annotations.each_value do |annotation|
        seq_region_id = annotation.delete(:seq_region_id)
        annotation[:chromosome] = seq_region_names&.[](seq_region_id)
      end

      @names_by_cache_key[key] = names
      @annotations_by_cache_key[key] = annotations
      @loaded_keys << key
    rescue StandardError => e
      Rails.logger.warn("[EnsemblReleaseGeneNameResolver] preload failed: #{e.class}: #{e.message}")
      nil
    end

    def gene_name_for(ensembl_id, db_type:, ensembl_db_name:, release:)
      stable_id = normalize_id(ensembl_id)
      return nil if stable_id.blank?

      key = cache_key(db_type, ensembl_db_name, release)
      @names_by_cache_key.dig(key, stable_id)
    end

    # { biotype:, chromosome: } of a preloaded gene at this release (chromosome nil when seq_region is not
    # in the local dump), or nil when the gene or the release's annotation is not available.
    def gene_annotation_for(ensembl_id, db_type:, ensembl_db_name:, release:)
      stable_id = normalize_id(ensembl_id)
      return nil if stable_id.blank?

      key = cache_key(db_type, ensembl_db_name, release)
      @annotations_by_cache_key.dig(key, stable_id)
    end

    # { sequence name => length } of the release's assembly: seq_region rows of the coord_system versions marked
    # default_version (all rows when coord_system.txt is not in the dump). The local dumps do not hold the
    # toplevel attribute, so contig and patch names are also listed. nil when seq_region.txt is not available.
    def sequence_lengths(db_type:, ensembl_db_name:, release:)
      release = release.to_i
      return nil if release <= 0

      key = cache_key(db_type, ensembl_db_name, release)
      return @sequence_lengths_by_cache_key[key] if @sequence_lengths_by_cache_key.key?(key)

      @sequence_lengths_by_cache_key[key] = read_sequence_lengths(db_type:, ensembl_db_name:, release:)
    rescue StandardError => e
      Rails.logger.warn("[EnsemblReleaseGeneNameResolver] sequence lengths failed: #{e.class}: #{e.message}")
      nil
    end

    private

    def cache_key(db_type, ensembl_db_name, release)
      [db_type.to_s, ensembl_db_name.to_s, release.to_i].join(':')
    end

    def normalize_id(value)
      id = value.to_s.strip
      return nil if id.blank? || id == '\\N'

      id.sub(/\.\d+\z/, '')
    end

    def gene_name_from_display_xref(display_xref_id, xref_names, stable_id)
      name = xref_names[display_xref_id].to_s.strip
      return stable_id if name.blank? || name == '\\N'

      name.gsub(/\s+\(\s*\d+\s+of\s+\w+\s*\)/, '').strip.presence || stable_id
    end

    def load_xref_names(xref_path)
      names = {}
      File.foreach(xref_path) do |line|
        line = line.force_encoding('iso-8859-1').encode('utf-8')
        parts = line.chomp.split("\t")
        next if parts.size < 4

        names[parts[0]] = parts[3]
      end
      names
    end

    def covid_gene_annotations(gtf_path, target_ids)
      AsapData::EnsemblCovidLoader.parse_genes_from_gtf(gtf_path).each_with_object({}) do |(ensembl_id, gene), out|
        stable_id = normalize_id(ensembl_id)
        next unless target_ids.include?(stable_id)

        out[stable_id] = { biotype: gene[:biotype].to_s, chromosome: gene[:chr].to_s.presence }
      end
    end

    def load_seq_region_names(db_type:, ensembl_db_name:, release:, ids:)
      path = organism_table_path(db_type:, ensembl_db_name:, release:, table_name: 'seq_region.txt')
      return nil unless path

      names = {}
      File.foreach(path) do |line|
        parts = line.force_encoding('iso-8859-1').encode('utf-8').chomp.split("\t")
        names[parts[0]] = parts[1] if ids.include?(parts[0])
      end
      names
    end

    def read_sequence_lengths(db_type:, ensembl_db_name:, release:)
      seq_region_path = organism_table_path(db_type:, ensembl_db_name:, release:, table_name: 'seq_region.txt')
      return nil unless seq_region_path

      coord_system_path = organism_table_path(db_type:, ensembl_db_name:, release:, table_name: 'coord_system.txt')
      default_coord_systems = coord_system_path && default_coord_system_ids(coord_system_path)
      lengths = {}
      File.foreach(seq_region_path) do |line|
        parts = line.force_encoding('iso-8859-1').encode('utf-8').chomp.split("\t")
        next if parts.size < 4
        next if default_coord_systems && !default_coord_systems.include?(parts[2])

        length = parts[3].to_i
        lengths[parts[1]] = [lengths[parts[1]].to_i, length].max
      end
      lengths
    end

    # coord_system columns: coord_system_id, species_id, name, version, rank, attrib
    def default_coord_system_ids(path)
      ids = Set.new
      File.foreach(path) do |line|
        parts = line.force_encoding('iso-8859-1').encode('utf-8').chomp.split("\t")
        ids << parts[0] if parts[5].to_s.split(',').include?(DEFAULT_VERSION_ATTRIB)
      end
      ids.presence
    end

    def organism_table_path(db_type:, ensembl_db_name:, release:, table_name:)
      release_dir = resolve_release_dir(db_type, release)
      return nil unless release_dir

      path = ensure_table_file(release_dir + ensembl_db_name.to_s, release_dir, ensembl_db_name, table_name)
      path&.file? ? path : nil
    end

    def table_paths(db_type:, ensembl_db_name:, release:)
      release_dir = resolve_release_dir(db_type, release)
      return [nil, nil] unless release_dir

      organism_dir = release_dir + ensembl_db_name.to_s
      gene_path = ensure_table_file(organism_dir, release_dir, ensembl_db_name, 'gene.txt')
      xref_path = ensure_table_file(organism_dir, release_dir, ensembl_db_name, 'xref.txt')
      return [nil, nil] unless gene_path&.file? && xref_path&.file?

      [gene_path, xref_path]
    end

    def resolve_release_dir(db_type, release)
      AsapData::EnsemblAssembliesLoader.resolve_release_dir(
        AsapData::EnsemblAssembliesLoader.all_ensembl_base_dirs,
        db_type.to_sym,
        release.to_i
      )
    end

    def ensure_table_file(organism_dir, release_dir, ensembl_db_name, table_name)
      path = organism_dir + table_name
      return path if path.file? && path.size?.positive?

      gz_path = organism_dir + "#{table_name}.gz"
      if gz_path.file?
        gunzip_file(gz_path)
        return path if path.file? && path.size?.positive?
      end

      archive_path = release_dir + "#{ensembl_db_name}.tgz"
      return nil unless archive_path.file?

      extracted = extract_table_from_archive(archive_path, organism_dir, table_name)
      return extracted if extracted&.file?

      extracted_gz = extract_table_from_archive(archive_path, organism_dir, "#{table_name}.gz")
      return nil unless extracted_gz&.file?

      gunzip_file(extracted_gz)
      path.file? ? path : nil
    end

    def extract_table_from_archive(archive_path, organism_dir, table_name)
      require 'tmpdir'
      Dir.mktmpdir('scfair_ensembl_') do |tmpdir|
        _stdout, stderr, status = Open3.capture3(
          'tar', '-xzf', archive_path.to_s, '-C', tmpdir, '--wildcards', "*/#{table_name}"
        )
        unless status.success?
          Rails.logger.debug(
            "[EnsemblReleaseGeneNameResolver] #{table_name} not in archive #{archive_path}: #{stderr.strip}"
          )
          return nil
        end

        extracted = Dir.glob(File.join(tmpdir, '**', table_name)).first
        return nil unless extracted

        FileUtils.mkdir_p(organism_dir) unless organism_dir.directory?
        destination = organism_dir + table_name
        FileUtils.cp(extracted, destination)
        destination
      end
    end

    def gunzip_file(gz_path)
      destination = gz_path.sub_ext('')
      return destination if destination.file? && destination.size?.positive?

      system('gunzip', '-f', gz_path.to_s)
      destination.file? ? destination : nil
    end
  end
end
