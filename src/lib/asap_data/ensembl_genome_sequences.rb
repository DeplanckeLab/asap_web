# frozen_string_literal: true

require "fileutils"
require "open3"
require "pathname"
require "set"
require "shellwords"

module AsapData
  # Sequence names and lengths of the Ensembl genome FASTA the scFAIR schema names for an organism and release
  # (schema_atac.md "Chromosome names and lengths", schema_perturb.md "Reference genome for derived and intended
  # features"): the dna.primary_assembly FASTA if Ensembl provides one for the species, otherwise the dna.toplevel
  # FASTA. Used for the ATAC var index (CHROM, END), the fragments file and perturb derived_genomic_regions.
  #
  # Source, the cheapest exact one on the Ensembl FTP: the samtools index (.fai) Ensembl publishes for the toplevel
  # FASTA in fasta/<species>/dna_index/ (Ensembl 89+, Ensembl Genomes 36+), i.e. the names and lengths of that FASTA.
  # Ensembl provides a primary_assembly FASTA when the species has haplotype or patch sequences, which it also
  # publishes on their own as dna.alt: primary_assembly = toplevel minus alt, so the names in the alt FASTA headers
  # are removed (checked against the primary_assembly FASTA of Homo sapiens and Danio rerio, release 115: same names
  # and lengths). When a primary_assembly FASTA exists without an alt FASTA (Mus musculus), it holds the toplevel
  # sequences: its byte size is compared with the toplevel FASTA's. Releases without dna_index can be read from the
  # FASTA itself (allow_fasta: stream it and count the bases of each sequence; about 1 GB for a mammal).
  #
  # Stored next to ASAP's other Ensembl reference data, in a tree of its own (the <division>/<release>/<species>
  # dump folders tell ASAP which releases it holds gene tables for):
  #   <ENSEMBL_DATA_DIR>/genome_sequences/<division>/<release>/<ensembl_db_name>.tsv
  # "#key<TAB>value" header lines (assembly, fasta, source, division, release), then "name<TAB>length" per sequence.
  module EnsemblGenomeSequences
    module_function

    DIR_NAME = "genome_sequences"
    DEFAULT_DB_TYPES = %i[vertebrates metazoa plants].freeze
    # First releases with fasta/<species>/dna_index/ (Ensembl FTP, checked 2026-12-10)
    FIRST_INDEX_RELEASE = 89
    FIRST_INDEX_RELEASE_GENOMES = 36

    List = Struct.new(:assembly, :fasta, :source, :division, :release, :lengths, :path, keyword_init: true)

    class FetchError < StandardError; end

    # ---- lookup -------------------------------------------------------------------------------------------

    def relative_path(division:, release:, ensembl_db_name:)
      Pathname.new(DIR_NAME) + division.to_s + release.to_i.to_s + "#{ensembl_db_name}.tsv"
    end

    def path_in(base_dir, division:, release:, ensembl_db_name:)
      Pathname.new(base_dir.to_s) + relative_path(division:, release:, ensembl_db_name:)
    end

    # The stored list of an organism (Ensembl division and database name) at a release, or nil.
    def find(division:, release:, ensembl_db_name:, base_dirs: nil)
      return nil if release.to_i <= 0 || ensembl_db_name.to_s.strip.empty?

      base_dirs ||= EnsemblAssembliesLoader.all_ensembl_base_dirs
      base_dirs.each do |base_dir|
        path = path_in(base_dir, division:, release:, ensembl_db_name:)
        return read(path) if path.file? && path.size.positive?
      end
      nil
    end

    def read(path)
      header = {}
      lengths = {}
      File.foreach(path.to_s) do |line|
        line = line.chomp
        next if line.empty?

        key, value = line.split("\t", 2)
        if key.start_with?("#")
          header[key.delete_prefix("#")] = value.to_s
        else
          lengths[key] = value.to_i
        end
      end
      List.new(assembly: header["assembly"], fasta: header["fasta"], source: header["source"],
               division: header["division"], release: header["release"].to_i, lengths: lengths.freeze,
               path: path.to_s)
    end

    def write!(path, list)
      FileUtils.mkdir_p(path.dirname)
      tmp = path.sub_ext(".tsv.tmp#{Process.pid}")
      File.open(tmp, "w") do |out|
        %i[assembly fasta source division release].each { |key| out.puts("##{key}\t#{list[key]}") }
        list.lengths.each { |name, length| out.puts("#{name}\t#{length}") }
      end
      File.rename(tmp, path)
      path
    ensure
      FileUtils.rm_f(tmp) if tmp && File.exist?(tmp)
    end

    # ---- loading from the Ensembl FTP ---------------------------------------------------------------------

    def fasta_base_url(division, release)
      if division.to_sym == :vertebrates
        "https://ftp.ensembl.org/pub/release-#{release}/fasta/"
      else
        "https://ftp.ebi.ac.uk/ensemblgenomes/pub/release-#{release}/#{division}/fasta/"
      end
    end

    def first_index_release(division)
      division.to_sym == :vertebrates ? FIRST_INDEX_RELEASE : FIRST_INDEX_RELEASE_GENOMES
    end

    # Builds the list of one species and release from the FTP. Returns [status, List or message]:
    # :loaded, :not_found (no such species folder), :no_index (no dna_index and allow_fasta false),
    # :unresolved (primary_assembly and toplevel differ but no alt FASTA tells how).
    def build(division:, release:, ensembl_db_name:, allow_fasta: false)
      species_url = "#{fasta_base_url(division, release)}#{ensembl_db_name}/"
      dna_files = list_directory("#{species_url}dna/")
      return [:not_found, "no #{species_url}dna/"] if dna_files.nil?

      toplevel = dna_files.find { |name| name.end_with?(".dna.toplevel.fa.gz") }
      primary = dna_files.find { |name| name.end_with?(".dna.primary_assembly.fa.gz") }
      alt = dna_files.find { |name| name.end_with?(".dna.alt.fa.gz") }
      return [:not_found, "no dna.toplevel FASTA in #{species_url}dna/"] unless toplevel

      fasta = primary || toplevel
      assembly = assembly_from_fasta_name(fasta, release)
      fai = (list_directory("#{species_url}dna_index/") || []).find { |name| name.end_with?(".dna.toplevel.fa.gz.fai") }
      list_attrs = { assembly: assembly, fasta: fasta, division: division.to_s, release: release.to_i }

      if fai
        fai_url = "#{species_url}dna_index/#{fai}"
        lengths = parse_fai(fetch_text(fai_url))
        source = fai_url
        if primary && alt
          alt_url = "#{species_url}dna/#{alt}"
          alt_names = fasta_header_names(alt_url)
          unknown = alt_names.reject { |name| lengths.key?(name) }
          raise FetchError, "#{alt}: #{unknown.size} sequences not in #{fai}" if unknown.any?

          lengths = lengths.except(*alt_names)
          source = "#{fai_url} minus the sequences of #{alt_url}"
        elsif primary && !same_size?("#{species_url}dna/#{primary}", "#{species_url}dna/#{toplevel}")
          return [:unresolved, "#{primary} differs from #{toplevel} and Ensembl gives no dna.alt FASTA"] unless allow_fasta

          lengths = fasta_lengths("#{species_url}dna/#{primary}")
          source = "#{species_url}dna/#{primary}"
        end
      elsif allow_fasta
        source = "#{species_url}dna/#{fasta}"
        lengths = fasta_lengths(source)
      else
        return [:no_index, "no #{species_url}dna_index/ (set ALLOW_FASTA_DOWNLOAD=true to read #{fasta})"]
      end
      raise FetchError, "no sequence read from #{source}" if lengths.empty?

      [:loaded, List.new(**list_attrs, source: source, lengths: lengths)]
    end

    # Loads one species and release unless already stored (force: true reloads). Returns [status, detail].
    def load!(division:, release:, ensembl_db_name:, base_dir:, force: false, allow_fasta: false)
      path = path_in(base_dir, division:, release:, ensembl_db_name:)
      return [:exists, path.to_s] if !force && path.file? && path.size.positive?

      status, result = build(division:, release:, ensembl_db_name:, allow_fasta:)
      return [status, result] unless status == :loaded

      write!(path, result)
      [:loaded, "#{result.lengths.size} sequences (#{result.fasta}) -> #{path}"]
    rescue StandardError => e
      [:failed, "#{e.class}: #{e.message}"]
    end

    # Loads the lists of ASAP's organisms (asap_data organisms with an Ensembl database name) for a range of releases.
    # organisms: [{ ensembl_db_name:, subdomain:, latest_ensembl_release: }]; releases: an explicit list, or each
    # organism's releases from release_from (default: the first release with dna_index, or 54 / 1 with allow_fasta)
    # to release_to (default: the organism's latest_ensembl_release).
    def populate!(organisms:, base_dir:, releases: nil, release_from: nil, release_to: nil, db_types: DEFAULT_DB_TYPES,
                  force: false, allow_fasta: false, latest_only: false, releases_by_organism: nil, log: $stdout)
      stats = Hash.new(0)
      species_dirs = {}
      organisms.each do |organism|
        division = organism[:subdomain].to_s.to_sym
        next unless db_types.include?(division)

        organism_releases(organism, division, releases:, release_from:, release_to:, allow_fasta:, latest_only:,
                          assembly_releases: releases_by_organism&.fetch(organism[:id], [])).each do |release|
          dirs = species_dirs[[division, release]] ||= list_directory(fasta_base_url(division, release)) || []
          unless dirs.include?(organism[:ensembl_db_name].to_s)
            stats[:not_found] += 1
            next
          end

          status, detail = load!(division:, release:, ensembl_db_name: organism[:ensembl_db_name], base_dir:,
                                 force:, allow_fasta:)
          stats[status] += 1
          log&.puts("  #{division}/#{release}/#{organism[:ensembl_db_name]}: #{status} #{detail}") unless status == :exists
        end
      end
      stats
    end

    # latest_only: just the organism's latest release (release_to, or its latest_ensembl_release).
    # assembly_releases: the latest release of each of the organism's assemblies (one list per assembly), kept
    # within the same bounds.
    def organism_releases(organism, division, releases:, release_from:, release_to:, allow_fasta:, latest_only: false,
                          assembly_releases: nil)
      return Array(releases).map(&:to_i).select(&:positive?).sort.uniq if Array(releases).any?

      from = release_from || (allow_fasta ? EnsemblAssembliesLoader.default_release_from(division) : first_index_release(division))
      to = release_to || organism[:latest_ensembl_release].to_i
      to = EnsemblAssembliesLoader::DEFAULT_RELEASE_TO.fetch(division, 0) unless to.positive?
      unless assembly_releases.nil?
        return assembly_releases.map(&:to_i).select { |r| r >= from.to_i && r <= to.to_i }.uniq.sort
      end
      return (to.to_i >= from.to_i ? [to.to_i] : []) if latest_only

      (from.to_i..to.to_i).to_a
    end

    # "Homo_sapiens.GRCh38.dna.primary_assembly.fa.gz" -> "GRCh38"; names before release 76 also hold the release
    # ("Homo_sapiens.GRCh37.75.dna.toplevel.fa.gz").
    def assembly_from_fasta_name(name, release = nil)
      assembly = name.to_s[/\A[^.]+\.(.+)\.dna\.(?:primary_assembly|toplevel)\.fa\.gz\z/, 1]
      release && assembly ? assembly.delete_suffix(".#{release.to_i}") : assembly
    end

    def parse_fai(content)
      content.to_s.each_line.each_with_object({}) do |line, out|
        name, length = line.split("\t", 3)
        next if name.to_s.empty? || length.to_s !~ /\A\d+\z/

        out[name] = length.to_i
      end
    end

    # ---- FTP access (stubbed in tests) ---------------------------------------------------------------------

    # The containers reach the internet only through the egress proxy (OUTBOUND_PROXY_URL); curl reads these variables.
    # Without the proxy every listing failed at once and each organism was counted "not_found".
    def curl_env
      proxy = ENV["OUTBOUND_PROXY_URL"].to_s.strip
      proxy.empty? ? {} : { "https_proxy" => proxy, "http_proxy" => proxy }
    end

    # File and folder names of an FTP directory listing, or nil when the directory does not exist.
    def list_directory(url)
      stdout, _stderr, status = Open3.capture3(curl_env, "curl", "-sfL", url)
      return nil unless status.success?

      EnsemblAssembliesLoader.extract_directory_hrefs(stdout).map { |href| href.delete_suffix("/") }
    end

    def fetch_text(url)
      stdout, stderr, status = Open3.capture3(curl_env, "curl", "-sfL", url)
      raise FetchError, "curl #{url}: #{stderr.strip}" unless status.success?

      stdout
    end

    def same_size?(url_a, url_b)
      size = content_length(url_a)
      !size.nil? && size == content_length(url_b)
    end

    def content_length(url)
      stdout, _stderr, status = Open3.capture3(curl_env, "curl", "-sfIL", url)
      return nil unless status.success?

      stdout.scan(/^content-length:\s*(\d+)/i).flatten.last&.to_i
    end

    # Sequence names of a gzipped FASTA, from its header lines (streamed).
    def fasta_header_names(url)
      run_pipeline("curl -sfL #{Shellwords.escape(url)} | gzip -dc | LC_ALL=C awk '/^>/ { print substr($1, 2) }'")
        .each_line.map(&:chomp).reject(&:empty?)
    end

    # { name => length } of a gzipped FASTA, counting the bases of each sequence (streamed).
    def fasta_lengths(url)
      awk = 'BEGIN { n = "" } /^>/ { if (n != "") print n "\t" l; n = substr($1, 2); l = 0; next } ' \
            '{ l += length($0) } END { if (n != "") print n "\t" l }'
      parse_fai(run_pipeline("curl -sfL #{Shellwords.escape(url)} | gzip -dc | LC_ALL=C awk #{Shellwords.escape(awk)}"))
    end

    def run_pipeline(command)
      stdout, stderr, status = Open3.capture3(curl_env, "bash", "-o", "pipefail", "-c", command)
      raise FetchError, "#{command}: #{stderr.strip}" unless status.success?

      stdout
    end
  end
end
