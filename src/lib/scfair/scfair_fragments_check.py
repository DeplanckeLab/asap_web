#!/usr/bin/env python3
"""Stream an scATAC-seq fragments file and summarize what schema_atac.md requires of it (no verdicts).

schema_atac.md "scATAC-seq Asset: Fragments File": a tab-separated file compressed with bgzip so that tabix can
index it, the rows of each chromosome contiguous (the chromosomes in any order) and sorted by the second column
(numerically), the file ending with the BGZF end-of-file block (SHOULD), five header-less columns
(chromosome, 0-based start, end, barcode, read count), each row a unique fragment, every obs index value of the
associated dataset (global obs for .h5mu) at least once in the barcode column, every barcode an obs index value.

The file is read once, BGZF block by BGZF block (each block header, size and CRC is checked while it is inflated).
Rows are checked in chunks with numpy; a chunk with any problem is re-read line by line to report line numbers.
Memory holds the obs index and the distinct barcodes seen, not the file. The summary gives, per rule, the number of
rows that break it with a few examples, and per chromosome its number of rows and largest end. The caller
(Scfair::FragmentsFileValidator) checks the chromosome names and lengths against the Ensembl sequence list of the
declared assembly and turns the summary into compliance checks.

Usage:
  python3 scfair_fragments_check.py FRAGMENTS.tsv.bgz --dataset DATASET.(h5ad|h5mu|loom|zarr|zarr.zip) [--output out.json]
  python3 scfair_fragments_check.py test
"""

from __future__ import annotations

import argparse
import json
import os
import struct
import sys
import tempfile
import zlib
from pathlib import Path
from typing import Any

import numpy as np

SUMMARY_VERSION = 1
EXAMPLE_LIMIT = 5
CHUNK_BYTES = 8 << 20
MAX_INT_DIGITS = 18
# Barcodes that are not obs index values are all counted; only this many distinct ones are kept.
MAX_FOREIGN_BARCODES = 100_000
BGZF_EOF = bytes.fromhex("1f8b08040000000000ff0600424302001b0003000000000000000000")


class BgzfError(Exception):
    pass


def bgzf_blocks(path: Path, summary: dict[str, Any]):
    """Yield the inflated data of each BGZF block; raise BgzfError at the first block that is not BGZF."""
    blocks = 0
    with path.open("rb") as fh:
        offset = 0
        while True:
            header = fh.read(12)
            if not header:
                break
            if len(header) < 12:
                raise BgzfError(f"truncated block header at byte {offset}")
            if header[0] != 0x1F or header[1] != 0x8B:
                raise BgzfError(f"not gzip data at byte {offset}")
            if header[2] != 8 or not header[3] & 0x04:
                raise BgzfError(f"gzip block at byte {offset} has no BGZF header: compressed with gzip, not bgzip")
            xlen = struct.unpack("<H", header[10:12])[0]
            extra = fh.read(xlen)
            bsize = None
            pos = 0
            while pos + 4 <= len(extra):
                slen = struct.unpack("<H", extra[pos + 2:pos + 4])[0]
                if extra[pos] == 66 and extra[pos + 1] == 67 and slen == 2:
                    bsize = struct.unpack("<H", extra[pos + 4:pos + 6])[0]
                pos += 4 + slen
            if bsize is None:
                raise BgzfError(f"gzip block at byte {offset} has no BGZF size field: compressed with gzip, not bgzip")
            rest_size = bsize + 1 - 12 - xlen
            rest = fh.read(rest_size)
            if rest_size < 8 or len(rest) != rest_size:
                raise BgzfError(f"truncated BGZF block at byte {offset}")
            crc, isize = struct.unpack("<II", rest[-8:])
            try:
                data = zlib.decompress(rest[:-8], -15)
            except zlib.error as exc:
                raise BgzfError(f"corrupt BGZF block at byte {offset}: {exc}") from exc
            if len(data) != isize or zlib.crc32(data) != crc:
                raise BgzfError(f"corrupt BGZF block at byte {offset}: size or CRC mismatch")
            blocks += 1
            offset += bsize + 1
            summary["bgzf"]["blocks"] = blocks
            summary["bgzf"]["eof_marker"] = isize == 0
            if data:
                yield data


def text(value: bytes) -> str:
    return value.decode("utf-8", "replace")


FIELD_PAD = 256


def padded(buf: np.ndarray, a: np.ndarray, b: np.ndarray, zero: bool = True) -> tuple[np.ndarray, np.ndarray] | None:
    """Fields buf[a:b] of each row as a (rows x widest) uint8 matrix, zero-padded unless zero is False, and their
    widths; None when a field is wider than FIELD_PAD (buf must extend FIELD_PAD bytes past the last field)."""
    width = b - a
    widest = int(width.max()) if len(width) else 0
    if widest > FIELD_PAD:
        return None
    if widest == 0:
        return np.zeros((len(width), 0), dtype=np.uint8), width
    mat = np.lib.stride_tricks.sliding_window_view(buf, widest)[a]
    if zero:
        mat[np.arange(widest)[None, :] >= width[:, None]] = 0
    return mat, width


HASH_FACTOR = np.uint64(1099511628211)


def row_hash(mat: np.ndarray, width: np.ndarray) -> np.ndarray:
    """64-bit polynomial hash of each row's first width bytes (independent of the padding)."""
    value = np.full(len(width), np.uint64(14695981039346656037), dtype=np.uint64)
    with np.errstate(over="ignore"):
        for k in range(mat.shape[1]):
            value = np.where(width > k, value * HASH_FACTOR + mat[:, k].astype(np.uint64), value)
    return value


class FragmentsScan:
    """Row checks with the state carried from one chunk to the next (current chromosome, start group)."""

    def __init__(self, obs_values: list[bytes] | None) -> None:
        self.obs_values = obs_values
        self.obs_pos = None if obs_values is None else {value: i for i, value in reversed(list(enumerate(obs_values)))}
        self.obs_index = None
        self.seen_obs = np.zeros(len(obs_values or []), dtype=bool)
        if obs_values:
            width = np.fromiter((len(v) for v in obs_values), dtype=np.int64, count=len(obs_values))
            joined = b"".join(obs_values)
            buf = np.frombuffer(joined + bytes(int(width.max()) + 1), dtype=np.uint8)
            offsets = np.concatenate(([0], np.cumsum(width)[:-1])).astype(np.int64)
            if len(joined) and width.min() > 0:
                mat = np.lib.stride_tricks.sliding_window_view(buf, int(width.max()))[offsets]
                mat[np.arange(mat.shape[1])[None, :] >= width[:, None]] = 0
                hashes = row_hash(mat, width)
                order = np.argsort(hashes, kind="stable")
                self.obs_index = (hashes[order], order, mat, width)
        self.counts: dict[str, int] = {}
        self.examples: dict[str, list[str]] = {}
        self.chromosomes: dict[bytes, list[int]] = {}  # name -> [rows, max_end], in file order
        self.foreign_barcodes: set[bytes] = set()
        self.current_chrom: bytes | None = None
        self.previous_start = -1
        self.group_keys: set[tuple[bytes, bytes]] = set()
        self.rows = 0
        self.lines = 0

    def issue(self, code: str, line_no: int, detail: str) -> None:
        self.counts[code] = self.counts.get(code, 0) + 1
        examples = self.examples.setdefault(code, [])
        if len(examples) < EXAMPLE_LIMIT:
            examples.append(f"line {line_no}: {detail}")

    # -- reference path: one line at a time ------------------------------------------------------------

    def line(self, raw: bytes) -> None:
        self.lines += 1
        line_no = self.lines
        if raw.startswith(b"#"):
            self.issue("header_line", line_no, text(raw[:80]))
            return
        cols = raw.split(b"\t")
        if len(cols) != 5:
            self.issue("columns", line_no, f"{len(cols)} columns")
            return
        self.rows += 1
        chrom, start_b, end_b, barcode, count_b = cols
        if not chrom:
            self.issue("chromosome_blank", line_no, "empty chromosome")
        start = int(start_b) if start_b.isdigit() else None
        end = int(end_b) if end_b.isdigit() else None
        if start is None:
            self.issue("start_not_int", line_no, f"start {text(start_b)!r}")
        if end is None:
            self.issue("end_not_int", line_no, f"end {text(end_b)!r}")
        if start is not None and end is not None and end <= start:
            self.issue("end_not_greater", line_no, f"{text(chrom)}:{start}-{end}")
        if not count_b.isdigit():
            self.issue("count_not_int", line_no, f"read count {text(count_b)!r}")
        elif int(count_b) < 1:
            self.issue("count_below_one", line_no, f"read count {text(count_b)}")
        if not barcode:
            self.issue("barcode_blank", line_no, "empty barcode")

        stats = self.chromosomes.get(chrom)
        if chrom != self.current_chrom:
            if stats is not None:
                self.issue("unsorted_chromosome", line_no, f"rows of {text(chrom)} are not contiguous")
            self.current_chrom = chrom
            self.previous_start = -1
            self.group_keys = set()
        if stats is None:
            stats = self.chromosomes[chrom] = [0, 0]
        stats[0] += 1
        if end is not None and end > stats[1]:
            stats[1] = end
        if start is not None:
            if start < self.previous_start:
                self.issue("unsorted_start", line_no, f"{text(chrom)}:{start} after start {self.previous_start}")
            if start != self.previous_start:
                self.group_keys = set()
                self.previous_start = start
            key = (end if end is not None else end_b, barcode)
            if key in self.group_keys:
                self.issue("duplicate_fragment", line_no, f"{text(chrom)}\t{start}\t{text(end_b)}\t{text(barcode)}")
            else:
                self.group_keys.add(key)
        self.barcode(barcode, line_no)

    def barcode(self, barcode: bytes, line_no: int) -> None:
        if self.obs_pos is None or not barcode:
            return
        position = self.obs_pos.get(barcode)
        if position is not None:
            self.seen_obs[position] = True
            return
        self.issue("barcode_not_in_obs", line_no, text(barcode))
        if len(self.foreign_barcodes) < MAX_FOREIGN_BARCODES:
            self.foreign_barcodes.add(barcode)

    # -- fast path: a chunk of whole lines with numpy -------------------------------------------------

    def chunk(self, data: bytes) -> None:
        """data: whole lines, each ending with b"\\n"."""
        if not self.fast_chunk(data):
            for raw in data[:-1].split(b"\n"):
                self.line(raw)

    def fast_chunk(self, data: bytes) -> bool:
        """Check a chunk with numpy; False (nothing recorded) when any line needs the reference path.

        Every decision to accept is exact: barcodes are matched to obs index values by hash, then byte by byte;
        a hash collision can only send the chunk to the reference path.
        """
        buf = np.frombuffer(data + bytes(FIELD_PAD), dtype=np.uint8)
        arr = buf[:len(data)]
        ends = np.flatnonzero(arr == 10)
        n = len(ends)
        if n == 0:
            return True
        starts = np.empty(n, dtype=np.int64)
        starts[0] = 0
        starts[1:] = ends[:-1] + 1
        tabs = np.flatnonzero(arr == 9)
        if len(tabs) != 4 * n:
            return False
        tabs = tabs.reshape(n, 4)
        if (tabs[:, 0] <= starts).any() or (tabs[:, 3] >= ends).any() or (arr[starts] == 35).any():
            return False
        if ((tabs[:, 3] - tabs[:, 2]) < 2).any():  # empty barcode
            return False

        def parse(a: np.ndarray, b: np.ndarray) -> np.ndarray | None:
            width = b - a
            if (width < 1).any() or (width > MAX_INT_DIGITS).any():
                return None
            mat, width = padded(buf, a, b, zero=False)
            digit = mat - np.uint8(48)
            if ((digit > 9) & (np.arange(mat.shape[1])[None, :] < width[:, None])).any():
                return None
            value = np.zeros(n, dtype=np.int64)
            for k in range(mat.shape[1]):
                value = np.where(width > k, value * 10 + digit[:, k], value)
            return value

        start = parse(tabs[:, 0] + 1, tabs[:, 1])
        end = parse(tabs[:, 1] + 1, tabs[:, 2])
        count = parse(tabs[:, 3] + 1, ends)
        if start is None or end is None or count is None or (end <= start).any() or (count < 1).any():
            return False

        # Chromosome blocks: a row continues the block of the row before when its name is the same.
        chrom_field = padded(buf, starts, tabs[:, 0])
        bc_field = padded(buf, tabs[:, 2] + 1, tabs[:, 3])
        if chrom_field is None or bc_field is None:
            return False
        chrom_mat, chrom_width = chrom_field
        first_chrom = data[: int(tabs[0, 0])]
        first_same = first_chrom == self.current_chrom
        same_as_previous = np.empty(n, dtype=bool)
        same_as_previous[0] = first_same
        same_as_previous[1:] = (chrom_width[1:] == chrom_width[:-1]) & (chrom_mat[1:] == chrom_mat[:-1]).all(axis=1)
        previous_start = np.empty(n, dtype=np.int64)
        previous_start[0] = self.previous_start if first_same else -1
        previous_start[1:] = start[:-1]
        previous_start[~same_as_previous] = -1
        if (start < previous_start).any():
            return False
        change_points = np.flatnonzero(~same_as_previous)
        new_chroms = [data[int(starts[i]):int(tabs[i, 0])] for i in change_points.tolist()]
        if any(chrom in self.chromosomes for chrom in new_chroms) or len(set(new_chroms)) != len(new_chroms):
            return False

        # Barcodes: hashed for the duplicate test, matched to the obs index values exactly.
        bc_mat, bc_width = bc_field
        bc_hash = row_hash(bc_mat, bc_width)
        foreign_rows = None
        obs_hits = None
        if self.obs_pos is not None and self.obs_index is None:
            foreign_rows = np.arange(n)
        elif self.obs_index is not None:
            obs_hash, obs_order, obs_mat, obs_width = self.obs_index
            pos = np.minimum(np.searchsorted(obs_hash, bc_hash), len(obs_hash) - 1)
            obs_row = obs_order[pos]
            common = min(bc_mat.shape[1], obs_mat.shape[1])
            in_obs = (obs_hash[pos] == bc_hash) & (obs_width[obs_row] == bc_width)
            in_obs &= (obs_mat[obs_row, :common] == bc_mat[:, :common]).all(axis=1)
            obs_hits = obs_row[in_obs]
            if not in_obs.all():
                foreign_rows = np.flatnonzero(~in_obs)

        # Duplicates: the same (end, barcode) within rows of the same chromosome and start.
        same_start = same_as_previous & (start == previous_start)
        group_id = np.cumsum(~same_start)  # 0: the group carried from the previous chunk
        in_groups = same_start.copy()
        in_groups[:-1] |= same_start[1:]
        if in_groups.any():
            g, e, h = group_id[in_groups], end[in_groups], bc_hash[in_groups]
            order = np.lexsort((h, e, g))
            g, e, h = g[order], e[order], h[order]
            if ((g[1:] == g[:-1]) & (e[1:] == e[:-1]) & (h[1:] == h[:-1])).any():
                return False

        def barcode_at(i: int) -> bytes:
            return data[int(tabs[i, 2]) + 1:int(tabs[i, 3])]

        if same_start[0]:
            carried = np.flatnonzero(group_id == 0).tolist()
            if any((int(end[i]), barcode_at(i)) in self.group_keys for i in carried):
                return False
        last = n - 1
        last_group = np.flatnonzero(group_id == group_id[last]).tolist()
        group_keys = set(self.group_keys) if group_id[last] == 0 else set()
        group_keys.update((int(end[i]), barcode_at(i)) for i in last_group)

        # Every check passed: record the chunk.
        bounds = change_points.tolist() + [n]
        if first_same:
            stats = self.chromosomes[first_chrom]
            stats[0] += bounds[0]
            stats[1] = max(stats[1], int(end[:bounds[0]].max()))
        if len(change_points):
            maxima = np.maximum.reduceat(end, change_points).tolist()
            for i, chrom in enumerate(new_chroms):
                self.chromosomes[chrom] = [bounds[i + 1] - bounds[i], maxima[i]]
        self.current_chrom = new_chroms[-1] if new_chroms else first_chrom
        self.previous_start = int(start[last])
        self.group_keys = group_keys
        base = self.lines
        self.rows += n
        self.lines += n
        if obs_hits is not None:
            self.seen_obs[obs_hits] = True
        if foreign_rows is not None:
            code = "barcode_not_in_obs"
            self.counts[code] = self.counts.get(code, 0) + len(foreign_rows)
            examples = self.examples.setdefault(code, [])
            for i in foreign_rows[:max(0, EXAMPLE_LIMIT - len(examples))].tolist():
                examples.append(f"line {base + i + 1}: {text(barcode_at(i))}")
            room = MAX_FOREIGN_BARCODES - len(self.foreign_barcodes)
            if room > 0:
                _, first = np.unique(bc_hash[foreign_rows], return_index=True)
                self.foreign_barcodes.update(barcode_at(i) for i in foreign_rows[first[:room]].tolist())
        return True

    def issues_json(self) -> dict[str, Any]:
        return {code: {"count": count, "examples": self.examples.get(code, [])} for code, count in self.counts.items()}


def decode(value: Any) -> str:
    if isinstance(value, bytes):
        return value.decode("utf-8", "replace")
    return str(value)


def extractor_module() -> Any:
    """The metadata extractor (scfair_loom_h5ad_extract_parser.py, next to this script: FragmentsCheckRunner copies
    both), whose input guard, Zarr reader and AnnData string decoder this check shares."""
    here = str(Path(__file__).resolve().parent)
    if here not in sys.path:
        sys.path.insert(0, here)
    import scfair_loom_h5ad_extract_parser as extractor  # noqa: PLC0415

    return extractor


def obs_index_values(extractor: Any, obs: Any) -> tuple[list[str], str]:
    """Values of the obs index of an AnnData obs group (h5py or zarr), decoded as the extractor decodes obs columns:
    plain string arrays, string-array and nullable-string-array encodings, and categoricals. Raises ValueError when
    the index is missing, has an encoding the decoder does not read, or has missing values."""
    key = str(extractor.decode_attr(obs.attrs.get("_index", "_index")))
    if key not in obs:
        raise ValueError(f"obs has no index column {key!r}")
    node = obs[key]
    if extractor.is_group(node):
        encoding = extractor.decode_attr(node.attrs.get("encoding-type", ""))
        if encoding != "categorical" and encoding not in extractor.STRING_ARRAY_ENCODINGS:
            raise ValueError(f"obs index {key!r} has the encoding {encoding!r}, which is not a string encoding")
    values = extractor.read_string_series(obs, key)
    missing = sum(1 for value in values if value is None)
    if missing:
        raise ValueError(f"obs index {key!r} has {missing} missing values")
    return [str(value) for value in values], f"obs/{key}"


def read_obs_index(dataset: Path) -> tuple[list[str], str]:
    """obs index values of the dataset: AnnData/MuData obs (MuData: the global obs), Loom /col_attrs/CellID.

    An AnnData-Zarr store is read as a .zarr directory or as the .zarr.zip archive the web file check takes. The
    dataset goes through the extractor's input guard first (no HDF5 link or storage outside the file, Zarr codecs
    from the allow-list): extractor.RefusedFileError otherwise.
    """
    extractor = extractor_module()
    extractor.check_input_file(dataset)
    packaging = extractor.zarr_packaging(dataset) or ("directory" if dataset.is_dir() else None)
    if packaging:
        info = extractor.zarr_store_layout(dataset, packaging)
        root, zip_store = extractor.open_zarr_root(dataset, info)
        try:
            return obs_index_values(extractor, root["obs"])
        finally:
            if zip_store is not None:
                zip_store.close()

    import h5py  # noqa: PLC0415

    with h5py.File(dataset, "r") as f:
        if dataset.suffix.lower() == ".loom":
            if "col_attrs" in f and "CellID" in f["col_attrs"]:
                return [decode(v) for v in f["col_attrs"]["CellID"][()]], "/col_attrs/CellID"
            raise ValueError("no /col_attrs/CellID in the Loom file")
        obs = f["obs"]
        if isinstance(obs, h5py.Group):
            return obs_index_values(extractor, obs)
        names = obs.dtype.names or ()
        key = "index" if "index" in names else "_index"
        return [decode(v) for v in obs[key]], f"obs[{key}]"


def obs_error_text(exc: Exception, dataset: Path) -> str:
    """Why the obs index could not be read, without server paths."""
    try:
        scrub = extractor_module().scrub_paths
    except Exception:  # noqa: BLE001 (the extractor itself may be what failed)
        def scrub(text: str, _path: Path | None = None) -> str:
            return text
    if type(exc).__name__ == "RefusedFileError":
        return f"the dataset is refused: {scrub(str(exc), dataset)}"
    return f"{type(exc).__name__}: {scrub(str(exc), dataset)}"[:500]


def check_fragments(fragments: Path, dataset: Path | None) -> dict[str, Any]:
    summary: dict[str, Any] = {
        "version": SUMMARY_VERSION,
        "fragments": {"path": str(fragments), "size": fragments.stat().st_size},
        "bgzf": {"valid": True, "blocks": 0, "eof_marker": False},
    }
    obs_values: list[str] = []
    obs_bytes: list[bytes] | None = None
    if dataset is not None:
        try:
            obs_values, source = read_obs_index(dataset)
            obs_bytes = [value.encode() for value in obs_values]
            summary["obs"] = {"source": source, "n_obs": len(obs_values)}
        except Exception as exc:  # noqa: BLE001 (reported: the barcode check then fails, FragmentsFileValidator)
            summary["obs"] = {"error": obs_error_text(exc, dataset)}

    scan = FragmentsScan(obs_bytes)
    pending: list[bytes] = []
    pending_size = 0
    try:
        for data in bgzf_blocks(fragments, summary):
            pending.append(data)
            pending_size += len(data)
            if pending_size < CHUNK_BYTES:
                continue
            buffer = b"".join(pending)
            cut = buffer.rfind(b"\n") + 1
            if cut:
                scan.chunk(buffer[:cut])
            pending = [buffer[cut:]]
            pending_size = len(pending[0])
        buffer = b"".join(pending)
        if buffer:
            if not buffer.endswith(b"\n"):
                buffer += b"\n"
            scan.chunk(buffer)
    except BgzfError as exc:
        summary["bgzf"]["valid"] = False
        summary["bgzf"]["error"] = str(exc)

    summary["rows"] = scan.rows
    summary["lines"] = scan.lines
    summary["issues"] = scan.issues_json()
    summary["chromosomes"] = [
        {"name": text(name), "rows": stats[0], "max_end": stats[1]} for name, stats in scan.chromosomes.items()
    ]
    if obs_bytes is not None:
        seen = {obs_values[i] for i in np.flatnonzero(scan.seen_obs).tolist()}
        missing = [value for value in obs_values if value not in seen]
        summary["obs"].update(
            {
                "missing_count": len(missing),
                "missing_examples": missing[:EXAMPLE_LIMIT],
                "distinct_barcodes_in_obs": len(seen),
                "distinct_barcodes_not_in_obs": len(scan.foreign_barcodes),
                "distinct_barcodes_not_in_obs_capped": len(scan.foreign_barcodes) >= MAX_FOREIGN_BARCODES,
            }
        )
    return summary


# ---------------------------------------------------------------------------------------------- self-tests


def write_bgzf(path: Path, content: str, block_size: int = 64, eof: bool = True) -> None:
    """Write content as BGZF (small blocks, so that lines cross block boundaries)."""
    data = content.encode()
    with path.open("wb") as fh:
        for pos in range(0, len(data), block_size):
            chunk = data[pos:pos + block_size]
            comp = zlib.compressobj(6, zlib.DEFLATED, -15)
            cdata = comp.compress(chunk) + comp.flush()
            bsize = 18 + len(cdata) + 8 - 1
            fh.write(b"\x1f\x8b\x08\x04\x00\x00\x00\x00\x00\xff\x06\x00BC\x02\x00" + struct.pack("<H", bsize))
            fh.write(cdata)
            fh.write(struct.pack("<II", zlib.crc32(chunk), len(chunk)))
        if eof:
            fh.write(BGZF_EOF)


def write_h5ad_obs(path: Path, names: list[str]) -> None:
    import h5py  # noqa: PLC0415

    with h5py.File(path, "w") as f:
        obs = f.create_group("obs")
        obs.attrs["_index"] = "_index"
        obs.create_dataset("_index", data=names, dtype=h5py.string_dtype())


def run_obs_index_self_tests(tmpdir: Path, fragments: Path, assert_equal: Any) -> None:
    """obs indexes in every AnnData string encoding (shared decoder of the extractor); an index that cannot be read
    and a dataset the input guard refuses are reported as obs errors."""
    import h5py  # noqa: PLC0415

    def dataset_with_index(name: str, write: Any) -> Path:
        path = tmpdir / name
        with h5py.File(path, "w") as f:
            obs = f.create_group("obs")
            obs.attrs["_index"] = "cell_id"
            obs.attrs["encoding-type"] = "dataframe"
            write(obs, f)
        return path

    def categorical(obs: Any, _f: Any) -> None:
        group = obs.create_group("cell_id")
        group.attrs["encoding-type"] = "categorical"
        group.create_dataset("codes", data=np.array([2, 0, 1], dtype=np.int8))
        group.create_dataset("categories", data=["AAA-1", "CCC-1", "GGG-1"], dtype=h5py.string_dtype())

    path = dataset_with_index("categorical.h5ad", categorical)
    assert_equal((["GGG-1", "AAA-1", "CCC-1"], "obs/cell_id"), read_obs_index(path), "categorical obs index")
    assert_equal(0, check_fragments(fragments, path)["obs"].get("missing_count"), "categorical obs index checked")

    def nullable(obs: Any, _f: Any) -> None:
        group = obs.create_group("cell_id")
        group.attrs["encoding-type"] = "nullable-string-array"
        group.create_dataset("values", data=["AAA-1", "CCC-1", "GGG-1"], dtype=h5py.string_dtype())
        group.create_dataset("mask", data=np.array([False, False, False]))

    assert_equal((["AAA-1", "CCC-1", "GGG-1"], "obs/cell_id"), read_obs_index(dataset_with_index("nullable.h5ad", nullable)),
                 "nullable-string-array obs index")

    def masked(obs: Any, _f: Any) -> None:
        nullable(obs, _f)
        obs["cell_id"]["mask"][1] = True

    s = check_fragments(fragments, dataset_with_index("masked.h5ad", masked))
    assert_equal("ValueError: obs index 'cell_id' has 1 missing values", s["obs"].get("error"), "masked obs index value")

    def numeric(obs: Any, _f: Any) -> None:
        group = obs.create_group("cell_id")
        group.attrs["encoding-type"] = "nullable-integer"
        group.create_dataset("values", data=np.arange(3))

    s = check_fragments(fragments, dataset_with_index("numeric.h5ad", numeric))
    assert_equal(True, "not a string encoding" in s["obs"].get("error", ""), "non-string obs index encoding")

    def external(obs: Any, f: Any) -> None:
        obs.create_dataset("cell_id", data=["AAA-1"], dtype=h5py.string_dtype())
        f["uns/link"] = h5py.ExternalLink(str(tmpdir / "categorical.h5ad"), "/obs")

    s = check_fragments(fragments, dataset_with_index("external.h5ad", external))
    assert_equal(True, s["obs"].get("error", "").startswith("the dataset is refused: the file reads data outside itself"),
                 f"a dataset with an external link is refused ({s['obs']!r})")


def run_zarr_self_tests(tmpdir: Path, fragments: Path, assert_equal: Any) -> None:
    """obs index of an AnnData-Zarr store, as a .zarr directory and as a .zarr.zip archive (ZIP_STORED)."""
    try:
        zarr = extractor_module().zarr_module()  # site-packages, else $ASAP_ZARR_PATH (asap_run image)
    except RuntimeError:
        print("Skipping AnnData-Zarr obs index tests (zarr not installed)")
        return
    import zipfile  # noqa: PLC0415

    store_dir = tmpdir / "d.zarr"
    names = ["AAA-1", "CCC-1", "GGG-1"]
    if int(str(zarr.__version__).split(".")[0]) >= 3:
        obs = zarr.open_group(str(store_dir), mode="w", zarr_format=2).create_group("obs")
        obs.create_array("_index", shape=(len(names),), dtype=str)[...] = np.array(names, dtype=object)
    else:
        import numcodecs  # noqa: PLC0415

        obs = zarr.open_group(str(store_dir), mode="w").create_group("obs")
        obs.create_dataset("_index", data=np.array(names, dtype=object), dtype=object, object_codec=numcodecs.VLenUTF8())
    obs.attrs["_index"] = "_index"
    archive_path = tmpdir / "d.zarr.zip"
    with zipfile.ZipFile(archive_path, "w", zipfile.ZIP_STORED) as archive:
        for path in sorted(store_dir.rglob("*")):
            if path.is_file():
                archive.write(path, str(path.relative_to(store_dir)))

    assert_equal((names, "obs/_index"), read_obs_index(store_dir), "zarr directory obs index")
    assert_equal((names, "obs/_index"), read_obs_index(archive_path), "zarr.zip obs index")
    s = check_fragments(fragments, archive_path)
    assert_equal(3, s["obs"].get("n_obs"), "zarr.zip dataset: obs read")
    assert_equal(0, s["obs"].get("missing_count"), "zarr.zip dataset: every obs value has a fragment")


def run_self_tests() -> None:
    global CHUNK_BYTES  # noqa: PLW0603 (small chunks exercise the carried state)
    print("Running scfair_fragments_check self-tests...")
    errors: list[str] = []

    def assert_equal(expected: Any, actual: Any, msg: str) -> None:
        if expected != actual:
            errors.append(f"{msg}: expected {expected!r}, got {actual!r}")

    good_rows = "".join([
        "1\t10\t100\tAAA-1\t1\n",
        "1\t10\t120\tCCC-1\t2\n",
        "1\t10\t120\tAAA-1\t1\n",
        "1\t50\t90\tAAA-1\t1\n",
        "10\t5\t60\tCCC-1\t1\n",
        "MT\t0\t16569\tGGG-1\t3\n",
    ])
    bad_rows = "\n".join([
        "# id=x",
        "1\t10\t100\tAAA-1\t1",
        "1\t5\t100\tAAA-1\t1",
        "1\t5\t100\tAAA-1\t1",
        "2\t7\t7\tTTT-1\t0",
        "1\t20\t30\tAAA-1\t1",
        "2\t-1\t9\tAAA-1\tx",
        "2\t1\t9\tAAA-1",
        "2\t10\t19\tAAA-1\t1\r",
    ]) + "\n"
    expected_bad = {"header_line": 1, "unsorted_start": 1, "duplicate_fragment": 1, "end_not_greater": 1,
                    "count_below_one": 1, "barcode_not_in_obs": 1, "unsorted_chromosome": 2, "start_not_int": 1,
                    "count_not_int": 2, "columns": 1}

    with tempfile.TemporaryDirectory() as tmp:
        tmpdir = Path(tmp)
        dataset = tmpdir / "d.h5ad"
        write_h5ad_obs(dataset, ["AAA-1", "CCC-1", "GGG-1"])
        good = tmpdir / "good.tsv.bgz"
        write_bgzf(good, good_rows)
        bad = tmpdir / "bad.tsv.bgz"
        write_bgzf(bad, bad_rows, eof=False)

        for chunk_bytes in (1 << 20, 40, 1):
            CHUNK_BYTES = chunk_bytes
            label = f"chunk {chunk_bytes}"
            s = check_fragments(good, dataset)
            assert_equal(True, s["bgzf"]["valid"], f"{label} good: bgzf valid")
            assert_equal(True, s["bgzf"]["eof_marker"], f"{label} good: eof marker")
            assert_equal(6, s["rows"], f"{label} good: rows")
            assert_equal({}, s["issues"], f"{label} good: no issues")
            assert_equal(
                [{"name": "1", "rows": 4, "max_end": 120}, {"name": "10", "rows": 1, "max_end": 60},
                 {"name": "MT", "rows": 1, "max_end": 16569}],
                s["chromosomes"], f"{label} good: chromosomes")
            assert_equal(0, s["obs"]["missing_count"], f"{label} good: every obs value has a fragment")

            s = check_fragments(bad, dataset)
            counts = {code: issue["count"] for code, issue in s["issues"].items()}
            assert_equal(expected_bad, counts, f"{label} bad: issue counts")
            assert_equal(["line 4: 1\t5\t100\tAAA-1"], s["issues"]["duplicate_fragment"]["examples"],
                         f"{label} bad: duplicate example")
            assert_equal(False, s["bgzf"]["eof_marker"], f"{label} bad: no eof marker")
            assert_equal(2, s["obs"]["missing_count"], f"{label} bad: CCC-1 and GGG-1 have no fragment")

            dup = tmpdir / "dup.tsv.bgz"
            write_bgzf(dup, "1\t10\t100\tAAA-1\t1\n1\t10\t90\tCCC-1\t1\n1\t10\t100\tAAA-1\t2\n")
            s = check_fragments(dup, dataset)
            assert_equal({"duplicate_fragment": 1}, {c: i["count"] for c, i in s["issues"].items()},
                         f"{label} duplicate across the start group")
        CHUNK_BYTES = 8 << 20

        plain = tmpdir / "plain.tsv.gz"
        import gzip  # noqa: PLC0415

        with gzip.open(plain, "wt") as fh:
            fh.write("1\t10\t100\tAAA-1\t1\n")
        s = check_fragments(plain, None)
        assert_equal(False, s["bgzf"]["valid"], "gzip: not bgzf")

        loom = tmpdir / "d.loom"
        import h5py  # noqa: PLC0415

        with h5py.File(loom, "w") as f:
            f.create_group("col_attrs").create_dataset("CellID", data=["AAA-1"], dtype=h5py.string_dtype())
        assert_equal((["AAA-1"], "/col_attrs/CellID"), read_obs_index(loom), "loom obs index")

        run_obs_index_self_tests(tmpdir, good, assert_equal)
        run_zarr_self_tests(tmpdir, good, assert_equal)

    if errors:
        print(f"FAILED ({len(errors)}):")
        for err in errors:
            print(f"  {err}")
        sys.exit(1)
    print("All self-tests passed.")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("fragments", help="Fragments file (.tsv.bgz), or 'test'")
    parser.add_argument("--dataset", help="Dataset whose obs index the barcodes must cover")
    parser.add_argument("--output", "-o", help="Output JSON path (default: stdout)")
    args = parser.parse_args()

    if args.fragments == "test":
        run_self_tests()
        return 0

    fragments = Path(args.fragments)
    if not fragments.is_file():
        print(f"File not found: {fragments}", file=sys.stderr)
        return 1
    dataset = Path(args.dataset) if args.dataset else None
    summary = check_fragments(fragments, dataset)
    if args.output:
        out = Path(args.output)
        out.parent.mkdir(parents=True, exist_ok=True)
        tmp = out.with_name(out.name + f".tmp{os.getpid()}")
        tmp.write_text(json.dumps(summary, indent=1) + "\n")
        tmp.replace(out)
    else:
        json.dump(summary, sys.stdout, indent=1)
        sys.stdout.write("\n")
    return 0


def main_safe() -> int:
    """main() with failures reported for FragmentsCheckRunner: a memory error prints "SCFAIR_ERROR: ..." (exit 4),
    any other error its traceback then "SCFAIR_ERROR: <error>" without server paths (exit 1)."""
    try:
        return main()
    except MemoryError:
        print("SCFAIR_ERROR: the file needs more memory than the check allows", file=sys.stderr)
        return 4
    except Exception as exc:  # noqa: BLE001 (reported to the caller)
        import traceback  # noqa: PLC0415

        traceback.print_exc()
        try:
            text = extractor_module().scrub_paths(str(exc))
        except Exception:  # noqa: BLE001
            text = ""
        lines = text.strip().splitlines()
        print(f"SCFAIR_ERROR: {type(exc).__name__}: {(lines[0] if lines else '')[:300]}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main_safe())
