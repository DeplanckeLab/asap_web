# frozen_string_literal: true

require 'httparty'
require 'stringio'
require 'zlib'

module ExternalCatalog
  # Datasets inside a GEO series RAW.tar, known without downloading it:
  # - GEO serves a filelist.txt beside the RAW.tar listing every member (name, size, type);
  # - the RAW.tar is an uncompressed tar, so HTTP range requests reach each member: the header of a
  #   Matrix Market member (genes x cells x non-zeros) is read from its first bytes.
  # A dataset is one matrix the import can choose in the archive: an MTX (with its barcodes / features), an
  # H5AD, H5, loom or RDS file, a nested archive (e.g. one 10x folder per sample as GSM..._x.tar.gz) and, when
  # asked, a dense text matrix (GSM..._counts_matrix.txt.gz).
  module GeoRawArchive
    TAR_BLOCK = 512
    # Bytes read at the start of a gzipped MTX member to reach its dimension line.
    MTX_HEAD_BYTES = 65_536
    # MTX dimensions are read for at most this many matrices per series (one range request each).
    MAX_MTX_DIMS = 48
    MATRIX_EXT_RE = /\.(h5ad|h5|hdf5|loom|rds|rdata)(\.gz)?\z/i
    ARCHIVE_EXT_RE = /\.(tar|tar\.gz|tgz|zip)\z/i
    TABLE_RE = /\.(txt|tsv|csv)(\.gz)?\z/i
    TABLE_HINT_RE = /count|matrix|expression|umi|dge|tpm|fpkm|rpkm|norm/i
    HTTP_ATTEMPTS = 3

    module_function

    # filelist.txt text -> [{ 'name', 'bytes', 'type' }] of the RAW.tar members (File rows only).
    def parse_filelist(text)
      text.to_s.each_line.filter_map do |line|
        cols = line.chomp.split("\t")
        next unless cols[0].to_s.strip == 'File' && cols[1].present?

        { 'name' => cols[1].strip, 'bytes' => cols[3].to_i, 'type' => cols[4].to_s.strip.upcase.presence }
      end
    end

    # Kind of a matrix member (mtx, h5ad, h5, loom, rds, archive, table) or nil for any other member;
    # dense text matrices only when +tables+.
    def matrix_kind(name, tables: false)
      role = FormatPriority.mtx_companion_role(name)
      return 'mtx' if role == :matrix
      return nil if role # barcodes / features of an MTX

      base = File.basename(name.to_s)
      ext = base[MATRIX_EXT_RE, 1]&.downcase
      return({ 'hdf5' => 'h5', 'rdata' => 'rds' }[ext] || ext) if ext
      return 'archive' if base.match?(ARCHIVE_EXT_RE)
      return 'table' if tables && base.match?(TABLE_RE) && base.match?(TABLE_HINT_RE)

      nil
    end

    # One dataset per matrix member, in archive order:
    # [{ 'name', 'bytes', 'matrices' => [{ 'file', 'kind', 'bytes' }] }]. An MTX dataset's bytes count its
    # barcodes / features files too.
    def datasets(members, tables: false)
      list = Array(members)
      sidecar_bytes = Hash.new(0)
      list.each do |m|
        next unless %i[barcodes features].include?(FormatPriority.mtx_companion_role(m['name']))

        sidecar_bytes[mtx_key(m['name'])] += m['bytes'].to_i
      end

      list.filter_map do |m|
        name = m['name'].to_s
        kind = matrix_kind(name, tables: tables)
        next unless kind

        bytes = m['bytes'].to_i
        label =
          if kind == 'mtx'
            bytes += sidecar_bytes[mtx_key(name)]
            mtx_label(name)
          else
            File.basename(name).sub(/\.gz\z/i, '').sub(ARCHIVE_EXT_RE, '').sub(/\.[^.]+\z/, '')
          end
        { 'name' => label, 'bytes' => bytes, 'matrices' => [{ 'file' => name, 'kind' => kind, 'bytes' => m['bytes'].to_i }] }
      end
    end

    # Directory + stem pairing an MTX with its barcodes / features (as FormatPriority does).
    def mtx_key(name)
      "#{File.dirname(name.to_s)}/#{FormatPriority.mtx_companion_stem(name)}"
    end

    # "GSM1_Rep1_matrix.mtx.gz" -> "GSM1_Rep1" (original case); a bare "matrix.mtx.gz" keeps its directory.
    def mtx_label(name)
      base = File.basename(name.to_s).sub(/\.gz\z/i, '')
      label = base.sub(/[._-]?matrix\.mtx\z/i, '').sub(/\.mtx\z/i, '')
      label.presence || File.basename(File.dirname(name.to_s)).presence || base
    end

    # GET with a few retries on connection errors and 5xx / 429 (GEO and the egress proxy refuse bursts).
    def http_get(url, headers: {}, timeout: 30)
      attempt = 0
      begin
        attempt += 1
        response = HTTParty.get(url, headers: headers, timeout: timeout)
        raise IOError, "HTTP #{response.code}" if response.code.to_i == 429 || response.code.to_i >= 500

        response
      rescue IOError, SocketError, SystemCallError, Timeout::Error, OpenSSL::SSL::SSLError, Net::OpenTimeout,
             Net::ReadTimeout => e
        raise e if attempt >= HTTP_ATTEMPTS

        sleep(2**attempt)
        retry
      end
    end

    # Fetches filelist.txt and returns [members, datasets], or nil when it is missing or unreadable.
    # +tables+: count dense text matrices as datasets (series whose title says single-cell).
    def fetch(filelist_url, tables: false, logger: Rails.logger)
      return nil if filelist_url.blank?

      response = http_get(filelist_url)
      return nil unless response.success?

      members = parse_filelist(response.body)
      return nil if members.empty?

      [members, datasets(members, tables: tables)]
    rescue StandardError => e
      logger.info("[ExternalCatalog::GeoRawArchive] filelist #{filelist_url}: #{e.class} #{e.message}")
      nil
    end

    # Adds 'nber_rows' / 'nber_cols' / 'nnz' to the MTX matrices of +datasets+ (in place), reading each
    # member's header through range requests on the uncompressed +tar_url+. Member offsets come from the
    # filelist sizes, checked against the tar header found there; a mismatch (e.g. a GNU long-name block)
    # stops the reading, keeping what was read.
    def add_mtx_dims!(tar_url, members, datasets, logger: Rails.logger)
      return datasets unless tar_url.to_s.downcase.end_with?('.tar')

      wanted = datasets.flat_map { |d| d['matrices'] }.select { |m| m['kind'] == 'mtx' }.first(MAX_MTX_DIMS)
      return datasets if wanted.empty?

      offsets = member_offsets(members)
      wanted.each do |matrix|
        offset = offsets[matrix['file']]
        break unless offset

        dims = read_mtx_dims(tar_url, offset, matrix['file'])
        break unless dims

        matrix['nber_rows'], matrix['nber_cols'], matrix['nnz'] = dims
      end
      datasets
    rescue StandardError => e
      logger.info("[ExternalCatalog::GeoRawArchive] MTX dims #{tar_url}: #{e.class} #{e.message}")
      datasets
    end

    # { member name => offset of its tar header }, assuming plain ustar blocks in filelist order.
    def member_offsets(members)
      offset = 0
      Array(members).to_h do |m|
        entry = [m['name'], offset]
        offset += TAR_BLOCK + (((m['bytes'].to_i + TAR_BLOCK - 1) / TAR_BLOCK) * TAR_BLOCK)
        entry
      end
    end

    # [rows, cols, nnz] of the MTX member whose tar header is at +offset+, or nil.
    def read_mtx_dims(tar_url, offset, name)
      last = offset + TAR_BLOCK + MTX_HEAD_BYTES - 1
      response = http_get(tar_url, headers: { 'Range' => "bytes=#{offset}-#{last}" }, timeout: 60)
      return nil unless response.code.to_i == 206

      body = response.body.to_s.b
      return nil if body.bytesize <= TAR_BLOCK
      return nil unless body[0, 100].delete("\0") == name

      mtx_dims_from_head(body.byteslice(TAR_BLOCK..))
    end

    # Dimension line of a (possibly gzipped) Matrix Market head: [rows, cols, nnz] or nil.
    def mtx_dims_from_head(bytes)
      text = gunzip_head(bytes) || bytes.to_s
      line = text.each_line.find { |l| l.strip.present? && !l.start_with?('%') }
      nums = line.to_s.split.map { |v| Integer(v, exception: false) }
      return nil unless nums.size == 3 && nums.all? { |n| n&.positive? }

      nums
    end

    def gunzip_head(bytes)
      return nil unless bytes.to_s.b.start_with?("\x1f\x8b".b)

      gz = Zlib::GzipReader.new(StringIO.new(bytes))
      out = +''
      begin
        out << gz.readpartial(16_384) while out.bytesize < 16_384
      rescue EOFError, Zlib::Error
        nil
      end
      out
    end
  end
end
