# frozen_string_literal: true

require 'httparty'
require 'cgi'
require 'json'

module ExternalCatalog
  # GEO Series (GSE) catalog. Picks one matrix file per series:
  # SC: loom > h5ad > RDS > MTX > RAW archive; bulk: counts table > archive
  # (HT-seq series_matrix is metadata-only and is not cataloged).
  class GeoCatalog
    EUTILS = 'https://eutils.ncbi.nlm.nih.gov/entrez/eutils'.freeze
    FTP_HTTPS = 'https://ftp.ncbi.nlm.nih.gov'.freeze
    # Without an API key NCBI allows ~3 req/s; with a key ~10 req/s.
    EUTILS_MIN_INTERVAL_SEC = 0.34
    EUTILS_MIN_INTERVAL_WITH_KEY_SEC = 0.11
    EUTILS_ATTEMPTS = 8
    EUTILS_RETRYABLE_STATUS = [429, 500, 502, 503, 504].freeze
    # Empty / README-only GEO RAW.tar stubs are typically one 10 KiB tar block group.
    MIN_BULK_ARCHIVE_BYTES = 32_768
    MIN_BULK_SAMPLES = 2

    SC_HINT = /
      single[- ]?cell|scRNA|snRNA|single[- ]?nucleus|10x\s*genomics|
      drop-?seq|smart-?seq|sci-RNA|CITE-seq|scATAC
    /xi.freeze
    # GEO "suppfile" types (supplementary file formats of the series) that are single-cell matrices.
    SC_SUPPFILE_TYPES = %w[MTX H5AD LOOM].freeze
    # Supplementary types ASAP can read as a matrix inside a RAW.tar of a single-cell series.
    SC_ARCHIVE_MATRIX_SUPPFILE_TYPES = %w[MTX H5AD LOOM RDS H5].freeze

    def initialize(logger: Rails.logger, email: ENV['NCBI_EMAIL'], api_key: ENV['NCBI_API_KEY'])
      @logger = logger
      @email = email.to_s.strip.presence
      @api_key = api_key.to_s.strip.presence
      @eutils_min_interval =
        @api_key.present? ? EUTILS_MIN_INTERVAL_WITH_KEY_SEC : EUTILS_MIN_INTERVAL_SEC
      @last_eutils_at = nil
    end

    # Yields ExternalCatalog::Entry. +mode+: 'all' | 'sc' | 'bulk'
    # +skip_accessions+: GSE ids to skip before FTP listing (resume after a partial sync).
    # +only_bulk_samples+: when set, only catalog bulk series with exactly this sample count
    # (fast re-add path; still walks eutils but skips FTP for other sizes).
    def each(limit: nil, mode: 'all', skip_accessions: nil, only_bulk_samples: nil)
      return enum_for(
        :each,
        limit: limit,
        mode: mode,
        skip_accessions: skip_accessions,
        only_bulk_samples: only_bulk_samples
      ) unless block_given?

      skip = skip_accessions.present? ? skip_accessions.to_set : nil
      only_samples = only_bulk_samples.present? ? only_bulk_samples.to_i : nil
      yielded = 0
      skipped = 0
      retstart = 0
      page = 100
      loop do
        break if limit.present? && yielded >= limit.to_i

        ids = esearch_ids(retstart: retstart, retmax: page, mode: mode)
        break if ids.empty?

        summaries = esummary(ids)
        summaries.each do |summary|
          break if limit.present? && yielded >= limit.to_i

          accession = summary['accession'].to_s
          if skip&.include?(accession)
            skipped += 1
            next
          end

          entry = entry_from_summary(summary, mode: mode, only_bulk_samples: only_samples)
          next unless entry

          yield entry
          yielded += 1
        end

        retstart += ids.size
        break if ids.size < page
      end
      @logger.info(
        "[ExternalCatalog::GeoCatalog] finished yielded=#{yielded} skipped_seen=#{skipped} " \
        "retstart=#{retstart} only_bulk_samples=#{only_samples.inspect}"
      )
      yielded
    end

    # Sample FTP listings and return format / classification statistics.
    def explore(sample_size: 40)
      stats = {
        sampled: 0,
        sc_candidates: 0,
        bulk_candidates: 0,
        skipped_no_matrix: 0,
        sc_kinds: Hash.new(0),
        bulk_kinds: Hash.new(0),
        extensions: Hash.new(0),
        examples: { sc: [], bulk: [], skipped: [] }
      }

      each(limit: sample_size, mode: 'all') do |entry|
        stats[:sampled] += 1
        if entry.project_type_tag.to_s == 'sc'
          stats[:sc_candidates] += 1
          stats[:sc_kinds][entry.format_kind] += 1
          stats[:examples][:sc] << { gse: entry.external_id, kind: entry.format_kind, file: entry.filename } if stats[:examples][:sc].size < 5
        else
          stats[:bulk_candidates] += 1
          stats[:bulk_kinds][entry.format_kind] += 1
          stats[:examples][:bulk] << { gse: entry.external_id, kind: entry.format_kind, file: entry.filename } if stats[:examples][:bulk].size < 5
        end
        stats[:extensions][File.extname(entry.filename.to_s).downcase] += 1
      end

      # Also count series scanned that yielded nothing: approximate via esearch page with no entry
      stats
    end

    private

    def esearch_ids(retstart:, retmax:, mode: 'all')
      term =
        case mode.to_s
        when 'sc'
          'gse[Entry Type] AND "Expression profiling by high throughput sequencing"[DataSet Type] AND (single-cell OR scRNA-seq OR "single cell" OR snRNA-seq OR "single nucleus")'
        when 'bulk'
          'gse[Entry Type] AND "Expression profiling by high throughput sequencing"[DataSet Type] NOT (single-cell OR scRNA-seq OR "single cell")'
        else
          'gse[Entry Type] AND "Expression profiling by high throughput sequencing"[DataSet Type]'
        end
      params = {
        db: 'gds',
        term: term,
        retstart: retstart,
        retmax: retmax,
        retmode: 'json',
        sort: 'relevance'
      }
      body = eutils_get_json('esearch.fcgi', params, label: "esearch retstart=#{retstart}")
      Array(body.dig('esearchresult', 'idlist'))
    end

    def esummary(ids)
      params = { db: 'gds', id: ids.join(','), retmode: 'json' }
      body = eutils_get_json('esummary.fcgi', params, label: "esummary n=#{ids.size}")
      result = body['result'] || {}
      Array(result['uids']).filter_map { |uid| result[uid] }
    end

    def eutils_get_json(path, params, label:)
      query = params.dup
      query[:email] = @email if @email.present?
      query[:api_key] = @api_key if @api_key.present?
      query[:tool] = 'asap_external_catalog'

      last_error = nil
      EUTILS_ATTEMPTS.times do |attempt|
        throttle_eutils!
        response = perform_eutils_get("#{EUTILS}/#{path}", query: query)
        return parse_eutils_json(response.body) if response.success?

        last_error = "HTTP #{response.code}"
        unless EUTILS_RETRYABLE_STATUS.include?(response.code.to_i)
          raise "GEO #{label} failed: #{last_error}"
        end

        next_attempt = attempt + 2
        next unless next_attempt <= EUTILS_ATTEMPTS

        sleep_sec = [2**attempt, 60].min
        @logger.warn(
          "[ExternalCatalog::GeoCatalog] retry #{next_attempt}/#{EUTILS_ATTEMPTS} " \
          "for #{label} after #{last_error} sleep=#{sleep_sec}s"
        )
        sleep sleep_sec
      end

      raise "GEO #{label} failed after #{EUTILS_ATTEMPTS} attempts: #{last_error}"
    end

    # NCBI summaries sometimes carry raw control characters (e.g. a tab) inside JSON strings, which JSON.parse
    # refuses; as spaces they are valid both inside and outside strings.
    def parse_eutils_json(body)
      JSON.parse(body)
    rescue JSON::ParserError
      JSON.parse(body.to_s.gsub(/[\x00-\x1f]/, ' '))
    end

    def perform_eutils_get(url, query:)
      HTTParty.get(url, query: query, timeout: 60)
    end

    def throttle_eutils!
      return if @last_eutils_at.nil?

      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - @last_eutils_at
      remaining = @eutils_min_interval - elapsed
      sleep remaining if remaining.positive?
    ensure
      @last_eutils_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def entry_from_summary(summary, mode:, only_bulk_samples: nil)
      accession = summary['accession'].to_s
      return nil unless accession.start_with?('GSE')

      title = summary['title'].to_s
      ftp = summary['ftplink'].to_s
      return nil if ftp.blank?

      gdstype = summary['gdstype'].to_s
      sc = single_cell_series?(title, gdstype, summary['summary'], summary['suppfile'])
      # Only the title or type is a firm single-cell signal; the description or the suppfile types alone
      # may describe a bulk series (e.g. one that cites single-cell work), which falls back to bulk when no
      # single-cell matrix is found.
      firm_sc = single_cell_wording?(title, gdstype)
      return nil if mode.to_s == 'sc' && !sc
      return nil if mode.to_s == 'bulk' && firm_sc
      return nil if !sc && !bulk_samples_ok?(summary, only_bulk_samples)

      files = list_geo_files(ftp, accession)
      names = files.map { |f| f[:name] }
      companion_files = nil
      companions = nil
      datasets = nil
      n_obs = nil
      picked = nil
      if sc
        picked = FormatPriority.pick_geo_sc_file(names)
        if picked && picked[1] == :mtx
          companions = FormatPriority.find_mtx_companions(names, picked[0])
          # A lone MTX (no barcodes / features beside it): the per-sample triplets are in the RAW.tar.
          picked = nil unless companions
        end
        # Per-sample matrices often exist only inside the series RAW.tar (e.g. GSE296540: one MTX
        # triplet per sample); the import asks which member to use.
        unless picked
          archive = sc_archive(files, summary['suppfile'], tables: firm_sc)
          picked = archive&.first(2)
          datasets = archive&.last
        end
        return nil if picked.nil? && firm_sc

        if picked.nil?
          sc = false
          return nil if mode.to_s == 'sc' || !bulk_samples_ok?(summary, only_bulk_samples)
        end
      end
      return nil if mode.to_s == 'bulk' && sc

      if sc
        name, kind = picked
        meta = files.find { |f| f[:name] == name }
        project_type = 'sc'
        if kind == :mtx
          companion_files = %i[barcodes features].map do |role|
            companion_name = companions[role]
            companion_meta = files.find { |f| f[:name] == companion_name }
            {
              role: role.to_s,
              filename: companion_name,
              url: companion_meta[:url]
            }
          end
        end
      else
        # Single-sample GEO series are not useful ASAP bulk projects (often ENCODE stubs).
        n_obs = positive_int(summary['n_samples'])
        picked = FormatPriority.pick_geo_bulk_file(files.map { |f| f[:name] })
        return nil unless picked

        name, kind = picked
        meta = files.find { |f| f[:name] == name }
        project_type = 'bulk'
      end

      tax_id = extract_tax_id(summary)
      dois, pmids, identifiers = geo_reference_fields(summary, accession)
      filesize = meta[:filesize].to_i
      filesize = remote_filesize(meta[:url]) if filesize <= 0
      # Tiny RAW.tar usually contains only a README, not a matrix.
      return nil if kind == :archive_table && filesize < MIN_BULK_ARCHIVE_BYTES

      Entry.new(
        source: 'geo',
        external_id: accession,
        title: title,
        url: meta[:url],
        tax_id: tax_id,
        organism_label: summary['taxon'].to_s.presence,
        filesize: filesize,
        n_obs: n_obs,
        project_type_tag: project_type,
        format_kind: kind,
        filename: name,
        dois: dois,
        pmids: pmids,
        identifiers: identifiers,
        source_page_url: "https://www.ncbi.nlm.nih.gov/geo/query/acc.cgi?acc=#{accession}",
        companion_files: companion_files,
        # Datasets of the RAW.tar as listed by filelist.txt; nil when unknown.
        n_datasets: datasets&.size,
        datasets: datasets
      )
    rescue StandardError => e
      @logger.warn("[ExternalCatalog::GeoCatalog] #{accession}: #{e.class} #{e.message}")
      nil
    end

    def geo_reference_fields(summary, accession)
      identifiers = []
      identifiers << ReferenceIds.identifier_hash(kind: 'geo_series', value: accession)

      bioproject = summary['bioproject'].to_s.strip
      identifiers << ReferenceIds.identifier_hash(kind: 'bioproject', value: bioproject) if bioproject.present?

      Array(summary['extrelations']).each do |rel|
        next unless rel.is_a?(Hash)

        target = (rel['targetobject'] || rel['target'] || rel['value']).to_s
        identifiers << ReferenceIds.identifier_hash(kind: nil, value: target)
      end

      pmids = Array(summary['pubmedids']).filter_map { |p| ReferenceIds.normalize_pmid(p) }
      [[], pmids, identifiers.compact]
    end

    # Single-cell when the title, type or description says so, or when the series deposits sparse
    # single-cell matrices (suppfile MTX / H5AD / LOOM) under a title that does not.
    def single_cell_series?(title, gdstype, description = nil, suppfile = nil)
      return true if "#{title} #{gdstype} #{description}".match?(SC_HINT)

      (suppfile_types(suppfile) & SC_SUPPFILE_TYPES).any?
    end

    def single_cell_wording?(title, gdstype)
      "#{title} #{gdstype}".match?(SC_HINT)
    end

    # Single-sample GEO series are not useful ASAP bulk projects (often ENCODE stubs).
    def bulk_samples_ok?(summary, only_bulk_samples)
      n = positive_int(summary['n_samples'])
      return false if n.nil? || n < MIN_BULK_SAMPLES

      only_bulk_samples.blank? || n == only_bulk_samples.to_i
    end

    # "MTX, TSV" -> ["MTX", "TSV"]
    def suppfile_types(suppfile)
      suppfile.to_s.split(/[,;]/).map { |t| t.strip.upcase }.reject(&:blank?)
    end

    # [archive name, :archive_table, datasets or nil] of a single-cell series whose matrices are in an archive.
    # The series RAW.tar is described by filelist.txt: its datasets (one per sample holding a matrix), with
    # the MTX dimensions read through range requests; a RAW.tar listing no matrix is no single-cell archive.
    # Without a listing (another archive, or no filelist.txt) the suppfile types decide and the datasets
    # stay unknown (nil).
    def sc_archive(files, suppfile, tables: false)
      names = files.map { |f| f[:name] }
      raw = names.find { |n| n.to_s.downcase.end_with?('_raw.tar') }
      filelist = files.find { |f| f[:name] == 'filelist.txt' }
      if raw && filelist
        listed = raw_archive_listing(filelist[:url], tables: tables)
        if listed
          members, datasets = listed
          return nil if datasets.empty?

          raw_url = files.find { |f| f[:name] == raw }[:url]
          return [raw, :archive_table, raw_archive_mtx_dims!(raw_url, members, datasets)]
        end
      end
      return nil if (suppfile_types(suppfile) & SC_ARCHIVE_MATRIX_SUPPFILE_TYPES).empty?

      name = raw || names.find { |n| FormatPriority.geo_bulk_archive?(n) }
      name && [name, :archive_table, nil]
    end

    # +tables+: dense text matrices count as datasets (only for series whose title says single-cell, so that a
    # bulk series of per-sample count files is not taken for a single-cell archive).
    def raw_archive_listing(filelist_url, tables: false)
      GeoRawArchive.fetch(filelist_url, tables: tables, logger: @logger)
    end

    def raw_archive_mtx_dims!(tar_url, members, datasets)
      GeoRawArchive.add_mtx_dims!(tar_url, members, datasets, logger: @logger)
    end

    def extract_tax_id(summary)
      tid = summary['taxid'] || summary['taxonid']
      return tid.to_i if tid.to_i > 0

      taxon = summary['taxon'].to_s.split(';').map(&:strip).reject(&:blank?).first.to_s
      return nil if taxon.blank?

      HcaCatalog::SPECIES_TAX[taxon.downcase]
    end

    def list_geo_files(ftp_link, accession)
      https_base = ftp_link.sub(%r{\Aftp://ftp\.ncbi\.nlm\.nih\.gov}, FTP_HTTPS)
      https_base = https_base.sub(%r{\Aftp://}, 'https://')
      https_base += '/' unless https_base.end_with?('/')

      # Suppl only: HT-seq matrix/ holds series_matrix SOFT stubs, not usable counts.
      list_directory("#{https_base}suppl/")
    rescue StandardError => e
      @logger.debug("[ExternalCatalog::GeoCatalog] list #{accession} suppl/: #{e.message}")
      []
    end

    def list_directory(url)
      response = GeoRawArchive.http_get(url, timeout: 60)
      return [] unless response.success?

      hrefs = response.body.to_s.scan(/href="([^"?]+)"/i).flatten
      hrefs.filter_map do |href|
        # Path decoding, not form decoding: CGI.unescape turns a literal '+' (GSE94296_ROR1+_gene_counts.csv.gz)
        # into a space, giving a URL GEO answers with 400. Keep the href as served for the URL.
        name = URI.decode_uri_component(href)
        next if name.end_with?('/')
        next if name == '../' || name == './'

        base = url.end_with?('/') ? url : "#{url}/"
        { name: File.basename(name), url: "#{base}#{href}", filesize: 0 }
      end
    end

    def remote_filesize(url)
      return 0 if url.blank?

      response = HTTParty.head(url, timeout: 30)
      return 0 unless response.success?

      response.headers['content-length'].to_i
    rescue StandardError
      0
    end

    def positive_int(value)
      n = value.to_i
      n.positive? ? n : nil
    end
  end
end
