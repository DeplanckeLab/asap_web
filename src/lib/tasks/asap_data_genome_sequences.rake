# frozen_string_literal: true

namespace :asap_data do
  desc "Load the sequence names and lengths of the Ensembl genome FASTA (dna.primary_assembly, else dna.toplevel) " \
       "per organism and release, for the scFAIR ATAC, fragments and perturb checks (AsapData::EnsemblGenomeSequences). " \
       "ENV: ASAP2_REMOTE_DB, ENSEMBL_DATA_DIR, ENSEMBL_DB_TYPES (default vertebrates,metazoa,plants), ENSEMBL_DB_NAME " \
       "(comma list), ORGANISM_ID, ENSEMBL_RELEASES (comma list), ENSEMBL_RELEASE_FROM (default: first release with " \
       "dna_index, 89 / Ensembl Genomes 36), ENSEMBL_RELEASE_TO (default: the organism's latest release), " \
       "ALLOW_FASTA_DOWNLOAD (stream the FASTA of releases without dna_index), FORCE (reload stored lists), " \
       "ENSEMBL_LATEST_ONLY (only each organism's latest release), ENSEMBL_PER_ASSEMBLY (the latest release of each " \
       "assembly of the organism: one list per assembly)"
  task load_genome_sequences: :environment do
    dev_null = Logger.new("/dev/null")
    Rails.logger = dev_null
    ActiveRecord::Base.logger = dev_null

    loader = AsapData::EnsemblGenomeSequences
    assemblies = AsapData::EnsemblAssembliesLoader
    remote_db = ENV["ASAP2_REMOTE_DB"].presence || "asap_data_v8"
    base_dirs = assemblies.all_ensembl_base_dirs
    base_dir = if base_dirs.any?
                 assemblies.writable_ensembl_base_dir(base_dirs)
               else
                 Pathname.new(ENV["ENSEMBL_DATA_DIR"].presence || assemblies::DEFAULT_ENSEMBL_DATA_DIR)
               end
    db_types = ENV["ENSEMBL_DB_TYPES"].present? ? assemblies.parse_db_types : loader::DEFAULT_DB_TYPES
    releases = ENV["ENSEMBL_RELEASES"].to_s.split(",").map(&:strip).reject(&:blank?).map { |value| Integer(value) }
    flag = ->(name) { ENV.fetch(name, "false").to_s.strip.downcase == "true" }

    puts "Load Ensembl genome sequence lists"
    puts "  remote db: #{remote_db}"
    puts "  target: #{base_dir + loader::DIR_NAME}"
    puts "  divisions: #{db_types.join(', ')}"
    puts "  releases: #{if releases.any? then releases.join(', ') elsif flag.call('ENSEMBL_PER_ASSEMBLY') then 'latest of each assembly' elsif flag.call('ENSEMBL_LATEST_ONLY') then 'latest of each organism' else "#{ENV['ENSEMBL_RELEASE_FROM'].presence || 'first with dna_index'}..#{ENV['ENSEMBL_RELEASE_TO'].presence || 'organism latest'}" end}"
    puts "  allow FASTA download: #{flag.call('ALLOW_FASTA_DOWNLOAD')}"
    puts

    start = Time.now
    organisms = assemblies.filter_organisms(assemblies.load_organisms(remote_db))
    # One list per assembly: its latest release ("GRCh38.p13" and "GRCh38.p14" are one assembly).
    releases_by_organism = if flag.call("ENSEMBL_PER_ASSEMBLY")
                             RemoteAssembly.with_remote(remote_db) do
                               RemoteAssembly.where(organism_id: organisms.map { |o| o[:id] })
                                             .pluck(:organism_id, :name, :latest_ensembl_release)
                                             .group_by { |id, name, _| [id, name.to_s.sub(/\.p\d+\z/i, "")] }
                                             .each_with_object(Hash.new { |h, k| h[k] = [] }) do |((id, _), rows), out|
                                               out[id] << rows.map { |r| r[2].to_i }.max
                                             end
                             end
                           end
    stats = loader.populate!(
      organisms: organisms,
      base_dir: base_dir,
      releases: releases.presence,
      release_from: assemblies.parse_release_bound("ENSEMBL_RELEASE_FROM"),
      release_to: assemblies.parse_release_bound("ENSEMBL_RELEASE_TO"),
      db_types: db_types,
      force: flag.call("FORCE"),
      allow_fasta: flag.call("ALLOW_FASTA_DOWNLOAD"),
      latest_only: flag.call("ENSEMBL_LATEST_ONLY"),
      releases_by_organism: releases_by_organism
    )

    puts
    puts "Done in #{(Time.now - start).round(1)}s for #{organisms.size} organisms"
    stats.sort.each { |status, count| puts "  #{status}: #{count}" }
  end
end
