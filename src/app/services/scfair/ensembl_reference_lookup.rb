# frozen_string_literal: true

module Scfair
  # Resolves organism, assembly, and gene annotation data from the ASAP reference DB.
  class EnsemblReferenceLookup
    SPIKE_IN_TAXON = 'NCBITaxon:32630'
    # SARS-CoV-2 genes come from Ensembl COVID-19 (ASM985889v3), loaded in ASAP as release 101 of the viruses
    # division (rake asap_data:load_ensembl_covid). uns ensembl_release is the release of the organism annotation.
    COVID_ANNOTATION_RELEASE = AsapData::EnsemblCovidLoader::RELEASE

    def self.covid_taxon
      Rules.feature_reference_policy[:covid_taxon]
    end

    # Why sequence names and lengths cannot be checked: reported as a warning ("not verified"), not a silent pass.
    def self.sequence_list_missing_message(organism_term, release, assembly)
      "ASAP holds no Ensembl genome sequence list for #{organism_term.presence || 'organism not set'}, " \
        "ensembl_release #{release.presence || 'not set'}, ensembl_assembly #{assembly.presence || 'not set'} " \
        '(rake asap_data:load_genome_sequences)'
    end

    def initialize(remote_db: nil, release_gene_names: nil)
      @remote_db = remote_db.presence || default_remote_db
      @release_gene_names = release_gene_names || EnsemblReleaseGeneNameResolver.new
    end

    def remote_available?
      return @remote_available unless @remote_available.nil?

      @remote_available = begin
        db = @remote_db.to_s
        db.present? && RemoteOrganism.remote_versions.include?(db)
      rescue StandardError
        false
      end
    end

    def remote_organism_for_tax_id(tax_id)
      return nil unless remote_available?

      RemoteOrganism.with_remote(@remote_db) do
        prefer_reference_organism(RemoteOrganism.where(tax_id: tax_id.to_i).to_a)
      end
    rescue StandardError
      nil
    end

    def assemblies_for_tax_id(tax_id)
      db = assemblies_remote_db
      return [] unless assemblies_remote_available?

      RemoteAssembly.with_remote(db) do
        organism = prefer_reference_organism(RemoteOrganism.where(tax_id: tax_id.to_i).to_a)
        return [] unless organism

        RemoteAssembly.where(organism_id: organism.id).order(:name).to_a
      end
    rescue StandardError
      []
    end

    def assembly_matches_name?(assemblies, reported_name)
      normalized = normalize_assembly_name(reported_name)
      return false if normalized.blank?

      assemblies.any? do |assembly|
        candidate = normalize_assembly_name(assembly.name)
        candidate == normalized ||
          candidate.start_with?(normalized) ||
          normalized.start_with?(candidate)
      end
    end

    def assembly_supports_release?(assembly, release)
      release = release.to_i
      return false unless release.positive?

      first = assembly.first_ensembl_release.to_i
      latest = assembly.latest_ensembl_release.to_i
      return false if first.positive? && release < first
      return false if latest.positive? && release > latest

      true
    end

    def release_supported_by_organism?(tax_id, release)
      assemblies_for_tax_id(tax_id).any? { |assembly| assembly_supports_release?(assembly, release) }
    end

    def matching_assemblies(assemblies, reported_name, release: nil)
      normalized = normalize_assembly_name(reported_name)
      assemblies.select do |assembly|
        candidate = normalize_assembly_name(assembly.name)
        name_match = candidate == normalized ||
                     candidate.start_with?(normalized) ||
                     normalized.start_with?(candidate)
        next false unless name_match
        next true if release.blank?

        assembly_supports_release?(assembly, release)
      end
    end

    def gene_status_at_release(organism_id:, release:, symbol: nil, ensembl_id: nil)
      return :unavailable unless remote_available?

      gene = lookup_gene(organism_id:, symbol:, ensembl_id:)
      return :not_found if gene.nil?

      status_for_release_window(
        first_ensembl_release: gene.first_ensembl_release,
        latest_ensembl_release: gene.latest_ensembl_release,
        release: release
      )
    rescue StandardError
      :unavailable
    end

    # Batch variant of gene_status_at_release for var-index checks.
    # Returns { normalized_ensembl_id => :ok|:not_found|:too_new|:deprecated|:unavailable }
    def gene_statuses_at_release(organism_id:, release:, ensembl_ids:)
      normalized_ids = Array(ensembl_ids).map { |value| normalize_ensembl_id(value) }.compact
      return {} if normalized_ids.empty?
      return normalized_ids.index_with { :unavailable } unless remote_available?

      windows = RemoteGene.find_release_windows_by_organism_and_ensembls(
        organism_id,
        normalized_ids,
        version: @remote_db
      )

      normalized_ids.index_with do |ensembl_id|
        window = windows[ensembl_id.downcase]
        next :not_found unless window

        status_for_release_window(
          first_ensembl_release: window[:first_ensembl_release],
          latest_ensembl_release: window[:latest_ensembl_release],
          release: release
        )
      end
    rescue StandardError
      normalized_ids.index_with { :unavailable }
    end

    def normalize_ensembl_id(value)
      id = value.to_s.strip
      return nil if id.blank?

      id.sub(/\.\d+\z/, '')
    end

    def spike_in_feature_name?(value)
      value.to_s.match?(/ERCC|spike-in control/i)
    end

    def spike_in_feature_name_format_valid?(value)
      value.to_s.match?(/\AERCC-\d+ \(spike-in control\)\z/i)
    end

    def known_gene_reference_taxon?(reference)
      FeatureReferenceTaxonPolicy.allowed_gene_reference?(reference)
    end

    def gene_for_reference_and_index(feature_reference, index_id)
      return nil unless remote_available?

      tax_id = extract_tax_id(feature_reference)
      return nil unless tax_id

      organism = remote_organism_for_tax_id(tax_id)
      return nil unless organism

      lookup_gene(organism_id: organism.id, symbol: nil, ensembl_id: normalize_ensembl_id(index_id))
    rescue StandardError
      nil
    end

    def preload_release_gene_names(feature_reference:, release:, ensembl_ids:)
      return unless remote_available?
      return unless @release_gene_names.available?

      tax_id = extract_tax_id(feature_reference)
      return unless tax_id

      organism = remote_organism_for_tax_id(tax_id)
      return unless organism

      db_type = ensembl_subdomain_for_organism(organism)
      return unless db_type

      @release_gene_names.preload!(
        db_type: db_type,
        ensembl_db_name: organism.ensembl_db_name,
        release: release,
        ensembl_ids: ensembl_ids
      )
    rescue StandardError
      nil
    end

    # Gene type and Ensembl sequence name of a gene in the annotation of a release, from the local Ensembl dumps
    # loaded by preload_release_gene_names: { biotype:, chromosome: }, or nil when not available.
    def gene_annotation_at_release(feature_reference:, ensembl_id:, release:)
      source = release_dump_source(feature_reference)
      return nil unless source && release.present?

      @release_gene_names.gene_annotation_for(normalize_ensembl_id(ensembl_id), **source, release: release)
    rescue StandardError
      nil
    end

    # Sequence names and lengths of the Ensembl genome FASTA the schema names for an organism, release and assembly
    # (dna.primary_assembly if Ensembl provides one for the species, otherwise dna.toplevel), as an
    # AsapData::EnsemblGenomeSequences::List (assembly, fasta, lengths). nil when ASAP holds no list for them: no
    # integer release, organism not in ASAP, list not loaded (rake asap_data:load_genome_sequences), or a declared
    # assembly that is not the assembly of the list (matched as assembly names are: "GRCh38.p14" is GRCh38).
    def genome_sequences_at_release(organism_term:, release:, assembly: nil)
      release = parse_release_value(release)
      source = release && release_dump_source(organism_term)
      return nil unless source

      list = @release_gene_names.genome_sequences(**source, release: release)
      return same_assembly_genome_sequences(organism_term, source, release, assembly) unless list
      return nil if assembly.present? && !assembly_name_compatible?(list.assembly, assembly)

      list
    rescue StandardError
      nil
    end

    # No list for the declared release: the list of another release of the same assembly, since the sequence names and
    # lengths belong to the assembly (lists are loaded once per assembly, at its latest release). The assembly is the
    # declared ensembl_assembly, else the one ASAP records for that release. nil when no loaded list has it.
    def same_assembly_genome_sequences(organism_term, source, release, assembly)
      tax_id = extract_tax_id(organism_term)
      assemblies = tax_id ? assemblies_for_tax_id(tax_id) : []
      wanted = assembly.presence || assemblies.find { |a| assembly_supports_release?(a, release) }&.name
      return nil if wanted.blank?

      base = assembly_base_name(wanted)
      releases = assemblies.select { |a| assembly_base_name(a.name) == base }
                           .map { |a| a.latest_ensembl_release.to_i }.select(&:positive?).uniq.sort.reverse
      releases.each do |candidate|
        next if candidate == release

        list = @release_gene_names.genome_sequences(**source, release: candidate)
        return list if list && assembly_name_compatible?(list.assembly, wanted)
      end
      nil
    end

    # "GRCh38.p14" and "GRCh38" are one assembly: patches add scaffolds, not to the primary assembly.
    def assembly_base_name(name)
      normalize_assembly_name(name.to_s.strip.sub(/\.p\d+\z/i, ''))
    end

    # { sequence name => length } of that genome FASTA, or nil (see genome_sequences_at_release).
    def sequence_lengths_at_release(organism_term:, release:, assembly: nil)
      genome_sequences_at_release(organism_term:, release:, assembly:)&.lengths
    end

    def assembly_name_compatible?(candidate_name, reported_name)
      candidate = normalize_assembly_name(candidate_name)
      reported = normalize_assembly_name(reported_name)
      return false if candidate.blank? || reported.blank?

      candidate == reported || candidate.start_with?(reported) || reported.start_with?(candidate)
    end

    def expected_feature_name(feature_reference:, index_id:, biotype:, release: nil)
      index = index_id.to_s.strip
      return nil if index.blank?

      case biotype.to_s
      when 'spike-in'
        spike_in_feature_name_for_index(index)
      when 'gene'
        normalized_index = normalize_ensembl_id(index)
        release_name = release_gene_name(
          feature_reference: feature_reference,
          ensembl_id: normalized_index,
          release: release
        )
        return release_name if release_name.present?
        # schema.md feature_name: "If a gene_name attribute is not assigned, then this MUST default to the var.index
        # feature identifier." Once the gene tables of the release have been read for it, they decide; ASAP's
        # current gene name stands in only when ASAP does not hold those tables.
        return normalized_index if release_tables_read?(feature_reference: feature_reference, ensembl_id: normalized_index,
                                                        release: release)
        # Neither the release's gene tables nor ASAP's current genes hold this gene (no gene database, or an Ensembl
        # species ASAP does not hold): there is no name to compare with, nil (not verified), never the index.
        return nil unless remote_available?

        gene = gene_for_reference_and_index(feature_reference, index)
        return nil unless gene

        gene.name.presence || normalized_index
      end
    end

    def spike_in_feature_name_for_index(index_id)
      "#{index_id} (spike-in control)"
    end

    def allowed_feature_reference?(reference, biotype:)
      FeatureReferenceTaxonPolicy.allowed?(reference, biotype:)
    end

    def feature_reference_policy
      Rules.feature_reference_policy
    end

    def extract_tax_id(term_id)
      match = term_id.to_s.match(/\ANCBITaxon:(\d+)\z/)
      return nil unless match

      match[1].to_i
    end

    def latest_release_for_assembly(feature_reference:, assembly_name: nil)
      resolve_release_for_gene_reference(
        feature_reference: feature_reference,
        ensembl_assembly: assembly_name
      )
    end

    def resolve_release_for_gene_reference(feature_reference:, ensembl_release: nil, ensembl_assembly: nil)
      release = parse_release_value(ensembl_release)
      return release if release

      tax_id = extract_tax_id(feature_reference)
      return nil unless tax_id

      if ensembl_assembly.present?
        return latest_release_for_assembly_name(tax_id, ensembl_assembly)
      end

      latest_local_release_for_organism(tax_id) || latest_release_from_assemblies(tax_id)
    rescue StandardError
      nil
    end

    def assembly_for_gene_reference(feature_reference:, ensembl_release: nil, ensembl_assembly: nil)
      return ensembl_assembly.to_s.strip.presence if ensembl_assembly.present?

      release = resolve_release_for_gene_reference(
        feature_reference: feature_reference,
        ensembl_release: ensembl_release,
        ensembl_assembly: ensembl_assembly
      )
      return nil unless release

      tax_id = extract_tax_id(feature_reference)
      return nil unless tax_id

      assembly_name_at_release(tax_id, release)
    rescue StandardError
      nil
    end

    # Assembly name for an organism at a given Ensembl release (latest assemblies DB).
    def assembly_name_at_release_for_organism(tax_id, release)
      release = parse_release_value(release)
      return nil unless release

      assemblies = assemblies_for_tax_id(tax_id)
      matched = assemblies.select { |assembly| assembly_supports_release?(assembly, release) }
      return nil if matched.empty?

      matched.max_by { |assembly| assembly.latest_ensembl_release.to_i }&.name
    rescue StandardError
      nil
    end

    # INSDC accession for Ensembl genome-browser URLs (e.g. GCA_002204515.1 for AaegL5).
    def insdc_accession_for_assembly(tax_id, assembly_name, release: nil)
      assemblies = assemblies_for_tax_id(tax_id)
      matched = matching_assemblies(assemblies, assembly_name, release: release)
      return nil if matched.empty?

      record = matched.find { |assembly| assembly.insdc_accession.to_s.strip.present? } || matched.first
      accession = record.insdc_accession.to_s.strip.presence
      return accession if accession.present?

      name = record.name.to_s.strip
      return name if name.match?(/\AGCA[_\d]/i)

      nil
    rescue StandardError
      nil
    end

    def genome_browser_assembly(tax_id:, assembly_name:, release: nil)
      insdc_accession_for_assembly(tax_id, assembly_name, release: release)
    rescue StandardError
      nil
    end

    def release_gene_name(feature_reference:, ensembl_id:, release:)
      return nil if release.blank?

      source = release_dump_source(feature_reference)
      return nil unless source

      @release_gene_names.gene_name_for(ensembl_id, **source, release: release)
    rescue StandardError
      nil
    end

    def release_tables_read?(feature_reference:, ensembl_id:, release:)
      return false if release.blank?

      source = release_dump_source(feature_reference)
      return false unless source

      @release_gene_names.release_tables_read_for?(ensembl_id, **source, release: release)
    rescue StandardError
      false
    end

    # Ensembl division and database name of the local dumps for a feature_reference, memoized: the per-feature
    # lookups (gene names, types, sequence names) would otherwise query the organism once per feature.
    def release_dump_source(feature_reference)
      @release_dump_sources ||= {}
      key = feature_reference.to_s
      return @release_dump_sources[key] if @release_dump_sources.key?(key)

      @release_dump_sources[key] = begin
        tax_id = extract_tax_id(feature_reference)
        organism = tax_id && remote_available? && @release_gene_names.available? ? remote_organism_for_tax_id(tax_id) : nil
        db_type = organism && ensembl_subdomain_for_organism(organism)
        db_type ? { db_type: db_type, ensembl_db_name: organism.ensembl_db_name } : nil
      end
    end

    def ensembl_subdomain_for_organism(organism)
      subdomain_id = organism.ensembl_subdomain_id.to_i
      return nil unless subdomain_id.positive?

      RemoteOrganism.with_remote(@remote_db) do
        row = RemoteOrganism.connection.select_one(<<~SQL.squish)
          SELECT name FROM ensembl_subdomains WHERE id = #{subdomain_id} LIMIT 1
        SQL
        row&.[]('name')&.to_sym
      end
    rescue StandardError
      nil
    end

    def assemblies_for_tax_id_any_version(tax_id)
      assemblies_for_tax_id(tax_id)
    end

    def assemblies_remote_db
      Asap2RemoteRecord.latest_remote_db
    end

    def assemblies_remote_available?
      db = assemblies_remote_db
      db.present? && RemoteOrganism.remote_versions.include?(db)
    end

    private

    def default_remote_db
      # Prefer the newest asap_data shard. Older shards freeze latest_ensembl_release
      # (e.g. asap_data_v4 stops around 97), which falsely fails
      # var.cross_field.index.release for modern uns/ensembl_release values.
      # Assemblies already use latest_remote_db for the same reason.
      Asap2RemoteRecord.latest_remote_db.presence ||
        RemoteOrganism.send(:default_remote_db)
    rescue StandardError
      nil
    end

    # Prefer the reference Ensembl species DB (e.g. mus_musculus) over strain DBs that share the same NCBI tax_id
    # (e.g. mus_musculus_balbcj): the same choice as the organisms table (Organism.pick_reference).
    def prefer_reference_organism(organisms)
      Organism.pick_reference(organisms)
    end

    def status_for_release_window(first_ensembl_release:, latest_ensembl_release:, release:)
      release_i = release.to_i
      first = first_ensembl_release.to_i
      return :too_new if first.positive? && release_i < first

      latest = latest_ensembl_release.to_i
      return :deprecated if latest.positive? && release_i > latest

      :ok
    end

    def lookup_gene(organism_id:, symbol: nil, ensembl_id: nil)
      if ensembl_id.present?
        return RemoteGene.find_by_organism_and_ensembl(organism_id, ensembl_id, version: @remote_db)
      end

      return nil if symbol.blank?

      RemoteGene.find_by_organism_and_symbol(organism_id, symbol, version: @remote_db)
    end

    def normalize_assembly_name(value)
      value.to_s.strip.downcase.gsub(/[^a-z0-9]+/, '')
    end

    def parse_release_value(value)
      raw = value.to_s.strip
      return nil if raw.blank? || !raw.match?(/\A\d+\z/)

      release = raw.to_i
      release.positive? ? release : nil
    end

    def latest_release_for_assembly_name(tax_id, assembly_name)
      assemblies = assemblies_for_tax_id_any_version(tax_id)
      matched = matching_assemblies(assemblies, assembly_name)
      return nil if matched.empty?

      matched.map { |a| a.latest_ensembl_release.to_i }.select(&:positive?).max
    end

    def latest_release_from_assemblies(tax_id)
      assemblies = assemblies_for_tax_id_any_version(tax_id)
      return nil if assemblies.empty?

      assemblies.map { |a| a.latest_ensembl_release.to_i }.select(&:positive?).max
    end

    def assembly_name_at_release(tax_id, release)
      assemblies = assemblies_for_tax_id_any_version(tax_id)
      matched = assemblies.select { |assembly| assembly_supports_release?(assembly, release) }
      return nil if matched.empty?

      matched.max_by { |assembly| assembly.latest_ensembl_release.to_i }&.name
    end

    def latest_local_release_for_organism(tax_id)
      return nil unless @release_gene_names.available?

      organism = remote_organism_for_tax_id(tax_id)
      return nil unless organism

      db_type = ensembl_subdomain_for_organism(organism)
      return nil unless db_type

      base_dirs = AsapData::EnsemblAssembliesLoader.all_ensembl_base_dirs
      releases = AsapData::EnsemblAssembliesLoader.available_release_numbers(base_dirs, db_type)
      organism_releases = releases.select do |rel|
        release_dir = AsapData::EnsemblAssembliesLoader.resolve_release_dir(base_dirs, db_type, rel)
        release_dir &&
          AsapData::EnsemblAssembliesLoader.organism_present_in_release?(release_dir, organism.ensembl_db_name)
      end
      organism_releases.last
    end
  end
end
