#!/usr/bin/env python3
"""Parse H5AD, H5MU (MuData), AnnData-Zarr (.zarr directory or .zarr.zip archive) or Loom files into minimal
extract JSON (extraction only, no checks).

Output matches src/config/scfair/minimal_extract_spec.json.

Usage:
  python3 scripts/scfair_loom_h5ad_extract_parser.py path/to/file.h5ad
  python3 scripts/scfair_loom_h5ad_extract_parser.py path/to/store.zarr.zip
  python3 scripts/scfair_loom_h5ad_extract_parser.py path/to/file.loom --output tmp/extract.json
  python3 scripts/scfair_loom_h5ad_extract_parser.py test [path/to/fixture.h5ad]
"""

from __future__ import annotations

import argparse
import contextlib
import json
import math
import sys
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

import h5py
import numpy as np

SPEC_REFERENCE = "src/config/scfair/minimal_extract_spec.json"
# Safety limit for plain obs columns (donor_id, ...): validators need every distinct value,
# so this only guards against pathological columns (e.g. a per-cell barcode). A column that
# hits it is flagged "truncated". Ontology label pairs are never capped.
MAX_DISTINCT = 100_000

# Distinct per-cell tuples of obs columns, each with the number of cells carrying it.
# Per-column distinct values lose which values occur on the same cell, which cross-field rules
# need (e.g. suspension_type allowed for the cell's assay). Each group stays small (2-5 columns)
# so the number of distinct tuples remains manageable on large atlases. Keys are referenced by
# the Rails validators (Scfair::ObsCombinations); see minimal_extract_spec.json.
OBS_COMBINATIONS = {
    # CF-1: suspension_type allowed for the assay.
    "assay_suspension": ["assay_ontology_term_id", "suspension_type"],
    # CF-2f, CF-4 and tissue/cell type prefix and root rules, which depend on tissue_type.
    "tissue_context": ["tissue_type", "tissue_ontology_term_id", "cell_type_ontology_term_id"],
    # CF-2a-d (cell line forced values), CF-3 (donor_id) and ethnicity rules.
    "donor_context": [
        "tissue_type",
        "donor_id",
        "development_stage_ontology_term_id",
        "sex_ontology_term_id",
        "self_reported_ethnicity_ontology_term_id",
    ],
    # CF-8: Visium spots outside the tissue have cell type "unknown".
    "spatial_spots": ["in_tissue", "cell_type_ontology_term_id"],
    # experimental_condition label and perturbation_types per condition term.
    "experimental_condition": [
        "experimental_condition_ontology_term_id",
        "experimental_condition",
        "perturbation_types",
    ],
    # Perturb extension: strategy (and perturbation_types) per genetic_perturbation_id.
    "genetic_perturbation": ["genetic_perturbation_id", "genetic_perturbation_strategy", "perturbation_types"],
}
# Safety limit per combination group; a group that hits it is flagged "truncated".
MAX_COMBINATION_ROWS = 100_000
# uns string lists kept by value (batch_condition, {column}_colors); longer ones keep shape only.
MAX_UNS_LIST_VALUES = 10_000
COLORS_SUFFIX = "_colors"

LABEL_PAIRS_OBS = {
    "assay_ontology_term_id": "assay",
    "cell_type_ontology_term_id": "cell_type",
    "development_stage_ontology_term_id": "development_stage",
    "disease_ontology_term_id": "disease",
    "self_reported_ethnicity_ontology_term_id": "self_reported_ethnicity",
    "sex_ontology_term_id": "sex",
    "tissue_ontology_term_id": "tissue",
}

# Pairs read only for catalog facets (extract "facet_pairs"), never for validation.
# Older CELLxGENE schemas (< 5.0) kept organism per cell in obs; current files store it in
# uns. FacetMetadataBuilder uses this obs pair only when uns has no organism.
FACET_ONLY_OBS_PAIRS = {
    "organism_ontology_term_id": "organism",
    # Optional schema pairs, outside LABEL_PAIRS_OBS: counted per {id, label} for facets.
    "experimental_condition_ontology_term_id": "experimental_condition",
    "strain_or_genetic_background_term_id": "strain_or_genetic_background",
}

# Plain categorical obs columns (no ontology ID). Besides the capped distinct_values, they get
# uncapped value_counts: [{"value": ..., "n_cells": ...}] (whole cell value, so a multi-value
# entry such as "chemical || diet" is one value). Spatial coordinates (array_row, array_col)
# are not categorical and are not counted.
COUNTED_OBS_FIELDS = {
    "tissue_type",
    "suspension_type",
    "donor_id",
    "is_primary_data",
    "perturbation_types",
    "strain_or_genetic_background",
    "genetic_perturbation_id",
    "genetic_perturbation_strategy",
    "in_tissue",
}

SCHEMA_OBS_FIELDS = [
    "assay_ontology_term_id",
    "assay",
    "tissue_type",
    "tissue_ontology_term_id",
    "tissue",
    "cell_type_ontology_term_id",
    "cell_type",
    "development_stage_ontology_term_id",
    "development_stage",
    "sex_ontology_term_id",
    "sex",
    "self_reported_ethnicity_ontology_term_id",
    "self_reported_ethnicity",
    "strain_or_genetic_background_term_id",
    "strain_or_genetic_background",
    "disease_ontology_term_id",
    "disease",
    "experimental_condition_ontology_term_id",
    "experimental_condition",
    "perturbation_types",
    "donor_id",
    "is_primary_data",
    "suspension_type",
    "array_row",
    "array_col",
    "in_tissue",
    "spatial_library_id",
    "genetic_perturbation_id",
    "genetic_perturbation_strategy",
    "segment_id",
]
# Schema obs columns with one value per cell (segment_id): missing values and dtype only, no distinct values
# (obs.segment_ids summarises them per library).
VALUES_NOT_LISTED_OBS_FIELDS = {"segment_id"}

SCHEMA_VAR_FIELDS = [
    "feature_is_filtered",
    "feature_biotype",
    "feature_length",
    "feature_name",
    "feature_reference",
    "feature_type",
    "feature_chromosome",
]

STRING_ARRAY_ENCODINGS = ("string-array", "ascii", "string", "nullable-string-array")
MAX_NESTED_STRING_VALUES = 1000
# obs['segment_id'] summary per spatial library (schema_spatial.md segment_id): examples kept per issue.
SEGMENT_ID_EXAMPLES = 3


# Reading layer. AnnData is read from HDF5 (.h5ad, and the modalities of a .h5mu) with h5py, and from an
# AnnData-Zarr store with zarr (schema_spatial.md "File formats"). Both expose groups (keys, "a/b" paths,
# attrs) and arrays (shape, dtype, ndim, size, slicing) the same way, so the readers below take either;
# zarr is imported only when a Zarr store is opened.
_ZARR: Any = None


def zarr_module() -> Any:
    """The zarr package. The asap_run image (v8.11 built on 11 Dec 2026 and later) installs zarr-python 3 outside
    site-packages, in $ASAP_ZARR_PATH (default /opt/zarr3), because anndata 0.11 fails to import when zarr 3 is importable."""
    global _ZARR
    if _ZARR is None:
        try:
            import zarr  # noqa: PLC0415 - optional, only for AnnData-Zarr stores
        except ImportError:
            import os  # noqa: PLC0415

            extra = os.environ.get("ASAP_ZARR_PATH", "/opt/zarr3")
            if not extra or not os.path.isdir(extra) or extra in sys.path:
                raise RuntimeError(
                    "Reading an AnnData-Zarr store needs the zarr Python package, which is not installed"
                ) from None
            sys.path.insert(0, extra)
            try:
                import zarr  # noqa: PLC0415
            except ImportError as exc:
                raise RuntimeError(
                    f"Reading an AnnData-Zarr store needs the zarr Python package (not found in {extra})"
                ) from exc
        _ZARR = zarr
    return _ZARR


def is_group(node: Any) -> bool:
    if isinstance(node, h5py.Group):
        return True
    return _ZARR is not None and isinstance(node, _ZARR.Group)


def is_array(node: Any) -> bool:
    if isinstance(node, h5py.Dataset):
        return True
    return _ZARR is not None and isinstance(node, _ZARR.Array)


def group_items(group: Any) -> list[tuple[str, Any]]:
    return [(key, group[key]) for key in group.keys()]


def is_string_dtype(dtype: np.dtype) -> bool:
    if h5py.check_string_dtype(dtype) is not None or dtype.kind in ("S", "U", "T"):
        return True
    # Zarr string arrays (VLenUTF8) read back as plain object arrays; h5py marks its own vlen strings,
    # so an h5py object dtype without string metadata is a vlen array of numbers.
    return dtype.kind == "O" and h5py.check_vlen_dtype(dtype) is None


def decode_attr(value: Any) -> Any:
    if isinstance(value, bytes):
        return value.decode("utf-8", "replace")
    if isinstance(value, np.ndarray):
        return [decode_attr(v) for v in value.tolist()]
    return value


def utf8_valid(raw: Any) -> bool | None:
    """Whether a stored string scalar decodes as strict UTF-8, or None when it is not a string.

    The readers decode with "replace" (an invalid byte becomes U+FFFD), so the validator cannot see invalid UTF-8 in
    the decoded value: this records it (schema_analysis_json.md: analysis_pipeline is "encoded in UTF-8").
    """
    if isinstance(raw, np.ndarray):
        if raw.size != 1:
            return None
        raw = raw.reshape(-1)[0]
    if isinstance(raw, (bytes, np.bytes_)):
        try:
            bytes(raw).decode("utf-8")
        except UnicodeDecodeError:
            return False
        return True
    if isinstance(raw, str):
        try:
            raw.encode("utf-8")
        except UnicodeEncodeError:  # lone surrogates
            return False
        return True
    return None


def decode_obs_value(value: Any) -> str | None:
    if value is None:
        return None
    if isinstance(value, bytes):
        return value.decode("utf-8", "replace")
    return str(value)


def to_json_safe(value: Any) -> Any:
    if value is None:
        return None
    if isinstance(value, np.bool_):
        return bool(value)
    if isinstance(value, np.integer):
        return int(value)
    if isinstance(value, np.floating):
        return float(value)
    if isinstance(value, np.ndarray):
        return [to_json_safe(v) for v in value.tolist()]
    if isinstance(value, dict):
        return {k: to_json_safe(v) for k, v in value.items()}
    if isinstance(value, (list, tuple)):
        return [to_json_safe(v) for v in value]
    return value


def uns_scalar(value: Any, type_name: str | None = None) -> dict[str, Any]:
    value = to_json_safe(value)
    if type_name is None:
        if isinstance(value, bool):
            type_name = "boolean"
        elif isinstance(value, int) and not isinstance(value, bool):
            type_name = "integer"
        else:
            type_name = "string"
            value = str(value)
    if type_name == "string":
        value = str(value)
    elif type_name == "integer":
        value = int(value)
    elif type_name == "boolean":
        value = bool(value)
    return {"type": type_name, "value": value}


def obs_column(distinct_values: list[str]) -> dict[str, Any]:
    return {"distinct_values": distinct_values}


def value_counts(values: list[str | None]) -> list[dict[str, Any]]:
    return ObsColumn.from_values(values).value_counts()


def var_column(per_feature_values: list[str]) -> dict[str, Any]:
    return {"per_feature_values": per_feature_values}


def paired_block(label_field: str, pairs: list[dict[str, str]]) -> dict[str, Any]:
    return {"label_field": label_field, "pairs": pairs}


def dtype_kind(dtype: str) -> str | None:
    """numpy kind of a recorded dtype ("f", "i", "u", "b", "U", "O", ...), None when it does not parse."""
    if dtype == "str":
        return "U"
    try:
        return np.dtype(dtype).kind
    except (TypeError, ValueError):
        return None


def array_meta(shape: tuple | list, dtype: str, has_inf: bool = False, has_nan: bool = False,
               all_nan: bool = False) -> dict[str, Any]:
    return {
        "type": "array",
        "shape": [int(s) for s in shape],
        "dtype": dtype,
        "dtype_kind": dtype_kind(dtype),
        "has_inf": bool(has_inf),
        "has_nan": bool(has_nan),
        "all_nan": bool(all_nan),
    }


def normalize_hwc_shape(shape: tuple[int, ...]) -> tuple[int, ...]:
    """Return height x width x channels for 3D image arrays.

    H5AD spatial images are stored as HWC. Only transpose channels-first CHW arrays.
    """
    if len(shape) == 3 and shape[0] in (3, 4):
        return (shape[1], shape[2], shape[0])
    return shape


def truncate_unique(values: list[str | None], max_n: int = MAX_DISTINCT) -> tuple[list[str], bool]:
    """Distinct values (not blank, as stored) in first-seen order, and whether max_n cut the list short."""
    return ObsColumn.from_values(values).distinct(max_n)


# obs columns (and Loom col_attrs) are held as integer codes into their distinct values (ObsColumn), never as
# one Python string per cell: a 2M-cell dataset with 100 QC columns would otherwise need about 14 GB (A4).
# A value is missing when its categorical code is -1 (or out of range), it is None or NaN, it is masked in a
# nullable array, or it is a string that is empty or only whitespace (schema.md: a REQUIRED obs column has a
# value on every observation). Values keep their stored text (not stripped), so the validator sees " || "
# delimiters and spaces as written.
def is_missing_text(value: str | None) -> bool:
    return value is None or not value.strip()


class ObsColumn:
    """One obs column as codes (one per observation, -1 when missing) into categories (decoded str)."""

    def __init__(self, codes: np.ndarray, categories: list[str | None], declared: bool = False):
        bad = [i for i, value in enumerate(categories) if is_missing_text(value)]
        codes = np.asarray(codes)
        if codes.dtype.kind != "i":
            codes = codes.astype(np.int64)
        elif not codes.flags.writeable:
            codes = codes.copy()
        n = len(categories)
        codes[(codes < 0) | (codes >= n)] = -1
        if bad:
            lut = np.arange(n, dtype=np.int64)
            lut[bad] = -1
            valid = codes >= 0
            codes = np.where(valid, lut[np.where(valid, codes, 0)], -1).astype(codes.dtype, copy=False)
        self.codes = codes
        self.categories = [value if value is not None else "" for value in categories]
        # Declared categories (an AnnData categorical): unused ones are reported (they show in readers' legends).
        self.declared = declared

    @classmethod
    def from_values(cls, values: list[str | None]) -> "ObsColumn":
        """From per-cell values (self-tests, small columns)."""
        index: dict[str | None, int] = {}
        codes = np.fromiter((index.setdefault(v, len(index)) for v in values), dtype=np.int64, count=len(values))
        return cls(codes, [None if v is None else str(v) for v in index])

    def __len__(self) -> int:
        return int(self.codes.shape[0])

    @property
    def n_missing(self) -> int:
        return int(np.count_nonzero(self.codes < 0))

    def missing_rows(self, limit: int) -> list[int]:
        return [int(i) for i in np.flatnonzero(self.codes < 0)[:limit]]

    def counts(self) -> np.ndarray:
        valid = self.codes[self.codes >= 0]
        return np.bincount(valid, minlength=len(self.categories)) if valid.size else np.zeros(len(self.categories), dtype=np.int64)

    def first_seen(self) -> np.ndarray:
        """Codes of the values used, in the order of their first observation."""
        valid = self.codes[self.codes >= 0]
        if not valid.size:
            return np.zeros(0, dtype=np.int64)
        used, first = np.unique(valid, return_index=True)
        return used[np.argsort(first, kind="stable")]

    def distinct(self, max_n: int = MAX_DISTINCT) -> tuple[list[str], bool]:
        order = self.first_seen()
        return [self.categories[i] for i in order[:max_n].tolist()], bool(order.size > max_n)

    def value_counts(self) -> list[dict[str, Any]]:
        """Cells per value (facets), values stripped: values equal once stripped are counted together."""
        codes, names = self.stripped()
        return ObsColumn(codes, names).value_counts_as_stored()

    def value_counts_as_stored(self) -> list[dict[str, Any]]:
        counts = self.counts()
        return [{"value": self.categories[i], "n_cells": int(counts[i])} for i in self.first_seen().tolist()]

    def unused(self) -> list[str]:
        if not self.declared:
            return []
        counts = self.counts()
        return [value for i, value in enumerate(self.categories) if counts[i] == 0 and not is_missing_text(value)]

    def value(self, row: int) -> str | None:
        code = int(self.codes[row])
        return self.categories[code] if code >= 0 else None

    def values_list(self) -> list[str | None]:
        cats = self.categories
        return [cats[c] if c >= 0 else None for c in self.codes.tolist()]

    def stripped(self) -> tuple[np.ndarray, list[str]]:
        """Codes and categories with the values stripped (values equal once stripped share one code)."""
        index: dict[str, int] = {}
        lut = np.array([index.setdefault(value.strip(), len(index)) for value in self.categories] or [0], dtype=np.int64)
        valid = self.codes >= 0
        return np.where(valid, lut[np.where(valid, self.codes, 0)], -1), list(index)


def factorize_array(raw: np.ndarray, mask: np.ndarray | None = None) -> ObsColumn | None:
    """A 1-D stored array (numbers, bool, fixed-width or variable-length strings) as an ObsColumn."""
    if raw.ndim != 1:
        return None
    n = raw.shape[0]
    kind = raw.dtype.kind
    valid = np.ones(n, dtype=bool) if mask is None else ~mask[:n].astype(bool)
    if kind in "biuf":
        if kind == "f":
            valid &= ~np.isnan(raw)
        uniq, inverse = np.unique(raw[valid], return_inverse=True)
        codes = np.full(n, -1, dtype=np.int64)
        codes[valid] = inverse.reshape(-1)
        return ObsColumn(codes, [str(v) for v in uniq.tolist()])
    if kind in "SU":
        uniq, inverse = np.unique(raw, return_inverse=True)
        codes = inverse.reshape(-1).astype(np.int64)
        categories = [decode_obs_value(v) for v in uniq.tolist()]
    else:
        # Object arrays (h5py vlen strings, Zarr VLenUTF8): hash-based, one dict entry per distinct value.
        index: dict[Any, int] = {}
        codes = np.fromiter((index.setdefault(v, len(index)) for v in raw), dtype=np.int64, count=n)
        categories = [object_text(v) for v in index]
    codes[~valid] = -1
    return ObsColumn(codes, categories)


def object_text(value: Any) -> str | None:
    if value is None or (isinstance(value, float) and value != value):
        return None
    return decode_obs_value(value)


def as_obs_columns(obs_series: dict[str, Any]) -> dict[str, ObsColumn]:
    """obs columns as ObsColumn (per-cell lists, as the self-tests write them, are factorized)."""
    return {key: value if isinstance(value, ObsColumn) else ObsColumn.from_values(value)
            for key, value in obs_series.items() if value is not None}


def column_length(node: Any) -> int | None:
    """Number of values of a stored column, from its shape (nothing is read)."""
    if is_array(node):
        return int(node.shape[0]) if node.ndim >= 1 else None
    if is_group(node):
        enc = decode_attr(node.attrs.get("encoding-type", ""))
        key = "codes" if enc == "categorical" else "values"
        if key in node and is_array(node[key]) and node[key].ndim >= 1:
            return int(node[key].shape[0])
    return None


def read_obs_column(node: Any) -> ObsColumn | None:
    """A dataframe column (categorical, string array, nullable array or plain array) as an ObsColumn, or None."""
    if is_array(node):
        return factorize_array(np.asarray(node[()]))
    if not is_group(node):
        return None
    enc = decode_attr(node.attrs.get("encoding-type", ""))
    if enc == "categorical" and "codes" in node and "categories" in node:
        return ObsColumn(np.asarray(node["codes"][()]), read_h5py_category_values(node["categories"]), declared=True)
    if (enc in STRING_ARRAY_ENCODINGS or str(enc).startswith("nullable-")) and "values" in node and is_array(node["values"]):
        mask = np.asarray(node["mask"][()]).astype(bool) if "mask" in node and is_array(node["mask"]) else None
        return factorize_array(np.asarray(node["values"][()]), mask)
    return None


def build_obs_combinations(obs_series: dict[str, ObsColumn], obs_cols: list[str]) -> dict[str, Any]:
    """Distinct per-cell tuples for each OBS_COMBINATIONS group with at least two present columns.

    Rows are [value_1, ..., value_n, n_cells] in the order of "columns" (values stripped); a blank or
    missing cell value is null. Rows are sorted by decreasing n_cells. A group with more than
    MAX_COMBINATION_ROWS distinct tuples keeps the most frequent ones and is flagged "truncated", with the
    number of tuples (n_rows_total) and of cells (n_cells_not_listed) left out.
    """
    obs_series = as_obs_columns(obs_series)
    out: dict[str, Any] = {}
    for name, wanted in OBS_COMBINATIONS.items():
        columns = [col for col in wanted if col in obs_cols and obs_series.get(col) is not None and len(obs_series[col])]
        if len(columns) < 2:
            continue
        stripped = [obs_series[col].stripped() for col in columns]
        n = min(codes.shape[0] for codes, _ in stripped)
        radices = [len(cats) + 1 for _, cats in stripped]
        if math.prod(radices) < 2 ** 62:
            # One int64 key per cell (mixed radix, 0 = missing), decoded back for the distinct keys only.
            key = np.zeros(n, dtype=np.int64)
            for (codes, _), radix in zip(stripped, radices):
                key = key * radix + (codes[:n] + 1)
            uniq_keys, first, counts = np.unique(key, return_index=True, return_counts=True)
            uniq = []
            for value in uniq_keys.tolist():
                digits = []
                for radix in reversed(radices):
                    value, digit = divmod(value, radix)
                    digits.append(digit)
                uniq.append(digits[::-1])
        else:
            stacked = np.stack([codes[:n] + 1 for codes, _ in stripped], axis=1)
            uniq_rows, first, counts = np.unique(stacked, axis=0, return_index=True, return_counts=True)
            uniq = uniq_rows.tolist()
        merged: dict[tuple, list[int]] = {}
        for row, first_row, n_cells in zip(uniq, first.tolist(), counts.tolist()):
            key = tuple((cats[code - 1] or None) if code > 0 else None for code, (_, cats) in zip(row, stripped))
            entry = merged.setdefault(key, [0, first_row])
            entry[0] += n_cells
            entry[1] = min(entry[1], first_row)
        if not merged:
            continue
        ordered = sorted(merged.items(), key=lambda kv: (-kv[1][0], kv[1][1]))
        kept = ordered[:MAX_COMBINATION_ROWS]
        block: dict[str, Any] = {"columns": columns, "rows": [list(key) + [entry[0]] for key, entry in kept]}
        if len(ordered) > len(kept):
            block["truncated"] = True
            block["n_rows_total"] = len(ordered)
            block["n_cells_not_listed"] = int(sum(entry[0] for _, entry in ordered[len(kept):]))
        out[name] = block
    return out


def read_h5py_raw_items(node: h5py.Dataset | h5py.Group) -> list[Any] | None:
    if is_array(node):
        raw = node[()]
    elif is_group(node):
        enc = decode_attr(node.attrs.get("encoding-type", ""))
        if enc in STRING_ARRAY_ENCODINGS and "values" in node:
            return read_h5py_raw_items(node["values"])
        return None
    else:
        return None
    if isinstance(raw, np.ndarray):
        return raw.tolist()
    if isinstance(raw, (list, tuple)):
        return list(raw)
    return [raw]


def read_h5py_encoded_string_series(node: h5py.Group, encoding: str) -> list[str | None]:
    if "values" not in node:
        return []
    items = read_h5py_raw_items(node["values"])
    if items is None:
        return []
    if encoding == "nullable-string-array" and "mask" in node:
        mask = node["mask"][()]
        mask_list = mask.tolist() if isinstance(mask, np.ndarray) else list(mask)
        out: list[str | None] = []
        for idx, item in enumerate(items):
            if idx < len(mask_list) and mask_list[idx]:
                out.append(None)
                continue
            out.append(decode_obs_value(item))
        return out
    return [decode_obs_value(v) for v in items]


def read_h5py_category_values(categories_node: h5py.Dataset | h5py.Group) -> list[str | None]:
    if is_array(categories_node):
        raw = categories_node[()]
        if isinstance(raw, np.ndarray):
            items = raw.tolist()
        elif isinstance(raw, (list, tuple)):
            items = list(raw)
        else:
            items = [raw]
        return [decode_obs_value(v) for v in items]

    if is_group(categories_node):
        enc = decode_attr(categories_node.attrs.get("encoding-type", ""))
        if enc in STRING_ARRAY_ENCODINGS and "values" in categories_node:
            return read_h5py_encoded_string_series(categories_node, enc)
    return []


def read_string_series(group: h5py.Group, key: str) -> list[str | None]:
    """Per-row values of a dataframe column (var columns, segment ids: small; obs columns use ObsColumn).
    Missing values (see ObsColumn) are None; nullable arrays (nullable-boolean, -integer, -string-array) read
    with their mask."""
    if key not in group:
        return []
    column = read_obs_column(group[key])
    return column.values_list() if column is not None else []


def read_dataset_scalar(group: h5py.Group, key: str) -> Any | None:
    if key not in group:
        return None
    node = group[key]
    if not is_array(node):
        return None
    val = node[()]
    if isinstance(val, bytes):
        return val.decode("utf-8", "replace")
    if isinstance(val, np.ndarray) and val.shape == ():
        val = val.item()
    if np.ndim(val) == 0:
        if isinstance(val, bytes):
            return val.decode("utf-8", "replace")
        return val
    # ASAP stores many loom global attrs as length-1 string datasets under attrs/.
    if isinstance(val, np.ndarray) and val.size == 1:
        item = val.reshape(-1)[0]
        if isinstance(item, bytes):
            return item.decode("utf-8", "replace")
        return item
    return None


STRUCTURAL_DATAFRAME_KEYS = {"_index", "index", "__categories"}


def describe_uns_entries(group: h5py.Group) -> dict[str, Any]:
    """Kind and size of every top-level uns key, with the values of small 1-D string lists.

    "uns" keeps scalar values only; this also covers lists, arrays and groups, and records
    empty values (the schema forbids an empty value for a present uns key). Length-1 string
    datasets count as scalars, as ASAP stores many Loom global attributes that way. A string
    scalar also records whether its stored bytes are strict UTF-8 ("utf8", see utf8_valid).
    """
    out: dict[str, Any] = {}
    for key in list_group_columns(group):
        node = group[key]
        if is_group(node):
            enc = decode_attr(node.attrs.get("encoding-type", ""))
            if enc in STRING_ARRAY_ENCODINGS and "values" in node:
                values = read_h5py_encoded_string_series(node, enc)
                entry: dict[str, Any] = {"kind": "array", "size": len(values), "dtype": "str"}
                if len(values) <= MAX_UNS_LIST_VALUES:
                    entry["values"] = [v or "" for v in values]
            else:
                entry = {"kind": "group", "size": len(list(node.keys()))}
        elif is_array(node):
            if node.ndim == 0 or node.size == 1:
                val = read_dataset_scalar(group, key)
                blank = val is None or (isinstance(val, str) and not val.strip())
                entry = {"kind": "scalar", "size": 0 if blank else 1}
                utf8 = utf8_valid(node[()])
                if utf8 is not None:
                    entry["utf8"] = utf8
            else:
                entry = {"kind": "array", "size": int(node.size), "shape": [int(x) for x in node.shape], "dtype": str(node.dtype)}
                if node.ndim == 1 and node.size <= MAX_UNS_LIST_VALUES and is_string_dtype(node.dtype):
                    entry["values"] = [decode_obs_value(v) or "" for v in node[()].tolist()]
        else:
            continue
        out[key] = entry
    return out


def obs_category_count(group: h5py.Group, key: str, series: ObsColumn | None) -> dict[str, Any] | None:
    """Number of categories of an obs column (anndata cat.categories.size), for {column}_colors.

    Categorical columns report their declared categories, unused ones included; other columns
    (e.g. Loom col_attrs) report their distinct non-blank values.
    """
    if key not in group:
        return None
    node = group[key]
    if is_group(node) and decode_attr(node.attrs.get("encoding-type", "")) == "categorical" and "categories" in node:
        return {"n_categories": len(read_h5py_category_values(node["categories"])), "categorical": True}
    if series is None:
        return None
    if isinstance(series, list):
        series = ObsColumn.from_values(series)
    return {"n_categories": len({value.strip() for value in series.distinct(len(series) + 1)[0]}), "categorical": False}


def build_obs_category_counts(
    group: h5py.Group | None,
    obs_series: dict[str, ObsColumn],
    uns_keys: list[str],
) -> dict[str, Any]:
    out: dict[str, Any] = {}
    if group is None:
        return out
    obs_series = as_obs_columns(obs_series)
    for key in uns_keys:
        if not key.endswith(COLORS_SUFFIX):
            continue
        column = key[: -len(COLORS_SUFFIX)]
        info = obs_category_count(group, column, obs_series.get(column))
        if info is not None:
            out[column] = info
    return out


# raw.var values (schema.md "var and raw.var"): each feature column of raw.var follows the rules of the var column
# of the same name. With the index identical to var's, each schema column of raw.var (but feature_is_filtered,
# which MUST NOT be there) is compared with that var column: a column with the same values is only marked
# equal_to_var (it takes var's verdict); otherwise the extract keeps the values that differ (diff_rows, diff_values)
# when they are at most this share of the features, else all of them (per_feature_values), as for a column var lacks.
RAW_VAR_DIFF_MAX_SHARE = 0.5


def raw_var_column(raw_values: list[str], var_values: list[str] | None) -> dict[str, Any]:
    """One raw.var column against the var column of the same name (None: var has no values for it)."""
    if var_values is not None and raw_values == var_values:
        return {"equal_to_var": True}
    if var_values is not None and len(raw_values) == len(var_values):
        rows = [i for i, (raw, var) in enumerate(zip(raw_values, var_values)) if raw != var]
        if len(rows) <= len(raw_values) * RAW_VAR_DIFF_MAX_SHARE:
            return {"equal_to_var": False, "diff_rows": rows, "diff_values": [raw_values[i] for i in rows]}
    return {"equal_to_var": False, "per_feature_values": raw_values}


def describe_raw(f: h5py.File, var_index: list[str] | None, var_columns: dict[str, Any] | None = None) -> dict[str, Any]:
    """AnnData raw: whether it exists, raw.var columns, whether its index equals var's and, if it does, the
    values of its schema columns against those of var (var_columns, as built by build_var_columns)."""
    if "raw" not in f or not is_group(f["raw"]):
        return {"present": False}
    raw = f["raw"]
    out: dict[str, Any] = {"present": True, "x_present": "X" in raw}
    if "var" in raw and is_group(raw["var"]):
        raw_index = resolve_var_index_series(raw["var"])
        column_names = dataframe_stored_column_names(raw["var"])
        index_matches = raw_index is not None and var_index is not None and raw_index == var_index
        out["var"] = {
            "column_names": column_names,
            "n_vars": len(raw_index) if raw_index is not None else None,
            "index_matches_var": index_matches,
        }
        if index_matches:
            var_values = {col: block["per_feature_values"] for col, block in (var_columns or {}).items()}
            columns: dict[str, Any] = {}
            for col in column_names:
                if col not in SCHEMA_VAR_FIELDS or col == "feature_is_filtered":
                    continue
                raw_values = [str(v) if v is not None else "" for v in read_string_series(raw["var"], col)]
                columns[col] = raw_var_column(raw_values, var_values.get(col))
                dtype = column_dtype(raw["var"], col)
                if dtype:
                    columns[col]["dtype"] = dtype
            out["var"]["columns"] = columns
    return out


def list_group_columns(group: h5py.Group) -> list[str]:
    # Top-level keys only (used for uns and other groups without column-order).
    return sorted(k for k in group.keys() if k not in STRUCTURAL_DATAFRAME_KEYS)


def read_dataframe_declared_columns(group: h5py.Group) -> list[str]:
    co = group.attrs.get("column-order")
    if co is None:
        return []
    if isinstance(co, np.ndarray):
        co = co.tolist()
    if isinstance(co, (list, tuple)):
        return [str(decode_attr(v)) for v in co]
    return [str(decode_attr(co))]


def dataframe_stored_column_names(group: h5py.Group) -> list[str]:
    """Return AnnData dataframe column names as stored in HDF5.

    Names may contain "/" (stored as nested paths) or leading "_" (valid metadata).
    Existence is tested with ``name in group``, not via ``group.keys()`` alone.
    """
    declared = read_dataframe_declared_columns(group)
    stored: set[str] = set()
    if declared:
        declared_set = set(declared)
        for col in declared:
            if col in group:
                stored.add(col)
        for key in group.keys():
            if key in STRUCTURAL_DATAFRAME_KEYS:
                continue
            if key in declared_set:
                continue
            if any(d.startswith(f"{key}/") for d in declared_set):
                continue
            stored.add(key)
        return sorted(stored)

    return list_group_columns(group)


def top_level_groups(f: h5py.File, candidates: list[str]) -> list[str]:
    return sorted(name for name in candidates if name in f)


# Matrix content (schema.md "X (Matrix Layers)" and the assay tables of the core, spatial and atac schemas):
# per matrix, its encoding, dtype and zero count; for the raw matrix (raw.X, or X without raw), the counts
# rules too: non-zero values that are not finite, negative or not integers, cells without a non-zero value,
# and cells identical to another cell. Matrices are streamed in blocks of rows (columns for CSC), so memory
# stays bounded on files of tens of GB; identical cells are found by a 128-bit hash of each row's non-zero
# (column, value) pairs, which does not depend on the encoding.
MATRIX_BLOCK_VALUES = 4_000_000
MATRIX_EXAMPLES = 3
_HASH_SEED = np.uint64(0x9E3779B97F4A7C15)


def mix64(x: np.ndarray) -> np.ndarray:
    """splitmix64 finaliser on a uint64 array (wrapping arithmetic)."""
    x = x ^ (x >> np.uint64(30))
    x = x * np.uint64(0xBF58476D1CE4E5B9)
    x = x ^ (x >> np.uint64(27))
    x = x * np.uint64(0x94D049BB133111EB)
    return x ^ (x >> np.uint64(31))


def matrix_parts(node: Any) -> dict[str, Any] | None:
    """Encoding, shape and dtype of an AnnData matrix (dense array, csr_matrix or csc_matrix group)."""
    if is_array(node):
        if node.ndim != 2:
            return {"encoding": "array", "shape": [int(s) for s in node.shape], "dtype": str(node.dtype), "readable": False}
        return {"encoding": "array", "shape": [int(s) for s in node.shape], "dtype": str(node.dtype)}
    if not is_group(node):
        return None
    encoding = str(decode_attr(node.attrs.get("encoding-type")) or "unknown")
    shape = node.attrs.get("shape")
    info: dict[str, Any] = {"encoding": encoding, "shape": [int(s) for s in shape] if shape is not None else None}
    if "data" in node and is_array(node["data"]):
        info["dtype"] = str(node["data"].dtype)
    if encoding not in ("csr_matrix", "csc_matrix") or not all(k in node for k in ("data", "indices", "indptr")) \
            or info["shape"] is None or len(info["shape"]) != 2:
        info["readable"] = False
    return info


class MatrixScan:
    """Accumulates the value and row statistics of one matrix over its blocks; with features, also which
    columns (features) hold a non-zero value (feature_is_filtered against X and raw.X)."""

    def __init__(self, n_rows: int, n_cols: int, content: bool, features: bool = False):
        self.content = content
        self.n_rows = n_rows
        self.n_cols = n_cols
        self.n_nonzero = 0
        self.n_explicit_zeros = 0
        self.n_nonfinite = 0
        self.n_negative = 0
        self.n_non_integer = 0
        self.non_integer_examples: list[float] = []
        self.integer_dtype = False
        self.feature_nonzero = np.zeros(n_cols, dtype=bool) if features else None
        if content:
            self.row_nonzero = np.zeros(n_rows, dtype=bool)
            self.hashes = np.zeros((n_rows, 2), dtype=np.uint64)
            self.weight = mix64(np.arange(n_cols, dtype=np.uint64) + _HASH_SEED)

    def zero_features(self) -> list[int] | None:
        """Indices of the columns without any non-zero value (None unless features were tracked)."""
        if self.feature_nonzero is None:
            return None
        return np.flatnonzero(~self.feature_nonzero).tolist()

    def check_indices(self, indices: np.ndarray, bound: int, what: str) -> None:
        if indices.size and (int(indices.min()) < 0 or int(indices.max()) >= bound):
            raise ValueError(f"{what} index out of range (0..{bound - 1})")

    def values(self, data: np.ndarray, stored_zeros_count: bool) -> np.ndarray:
        """Counts over one block of values; returns the non-zero mask."""
        nonzero = data != 0
        n_nonzero = int(np.count_nonzero(nonzero))
        self.n_nonzero += n_nonzero
        if stored_zeros_count:
            self.n_explicit_zeros += int(data.size - n_nonzero)
        if not self.content or n_nonzero == 0:
            return nonzero
        if data.dtype.kind in "iub":
            self.integer_dtype = True
            if data.dtype.kind == "i":
                self.n_negative += int(np.count_nonzero(data < 0))
            return nonzero
        values = data[nonzero]
        finite = np.isfinite(values)
        self.n_nonfinite += int(values.size - np.count_nonzero(finite))
        values = values[finite]
        self.n_negative += int(np.count_nonzero(values < 0))
        fractional = values != np.floor(values)
        n_fractional = int(np.count_nonzero(fractional))
        if n_fractional:
            self.n_non_integer += n_fractional
            room = MATRIX_EXAMPLES - len(self.non_integer_examples)
            if room > 0:
                self.non_integer_examples.extend(float(v) for v in values[fractional][:room])
        return nonzero

    def entry_hashes(self, data: np.ndarray, columns: np.ndarray, nonzero: np.ndarray) -> list[np.ndarray]:
        """Two 64-bit hashes of each (column, value) entry, 0 for a zero value. The second is a non-linear
        function of the first, so the row sums of the two make a 128-bit row hash."""
        first = mix64(data.astype(np.float64).view(np.uint64) ^ self.weight[columns])
        if not nonzero.all():
            first[~nonzero] = 0
        second = (first ^ (first >> np.uint64(29))) * np.uint64(0xBF58476D1CE4E5B9)
        second ^= second >> np.uint64(32)
        return [first, second]

    def csr_block(self, row0: int, indptr: np.ndarray, data: np.ndarray, indices: np.ndarray) -> None:
        self.check_indices(indices, self.n_cols, "column")
        nonzero = self.values(data, stored_zeros_count=True)
        if self.feature_nonzero is not None:
            self.feature_nonzero[indices[nonzero]] = True
        if not self.content:
            return
        offsets = (indptr - indptr[0]).astype(np.int64)
        rows = slice(row0, row0 + len(indptr) - 1)
        counts = np.concatenate(([0], np.cumsum(nonzero, dtype=np.int64)))
        self.row_nonzero[rows] = (counts[offsets[1:]] - counts[offsets[:-1]]) > 0
        for k, entry in enumerate(self.entry_hashes(data, indices.astype(np.int64), nonzero)):
            cumulative = np.concatenate((np.zeros(1, dtype=np.uint64), np.cumsum(entry, dtype=np.uint64)))
            self.hashes[rows, k] = cumulative[offsets[1:]] - cumulative[offsets[:-1]]

    def csc_block(self, col0: int, indptr: np.ndarray, data: np.ndarray, indices: np.ndarray) -> None:
        self.check_indices(indices, self.n_rows, "row")
        nonzero = self.values(data, stored_zeros_count=True)
        if self.feature_nonzero is not None:
            offsets = (indptr - indptr[0]).astype(np.int64)
            counts = np.concatenate(([0], np.cumsum(nonzero, dtype=np.int64)))
            self.feature_nonzero[col0:col0 + len(indptr) - 1] |= (counts[offsets[1:]] - counts[offsets[:-1]]) > 0
        if not self.content:
            return
        rows = indices.astype(np.int64)
        self.row_nonzero[rows[nonzero]] = True
        columns = np.repeat(np.arange(col0, col0 + len(indptr) - 1, dtype=np.int64), np.diff(indptr).astype(np.int64))
        if rows.size == 0:
            return
        order = np.argsort(rows, kind="stable")
        sorted_rows = rows[order]
        starts = np.flatnonzero(np.concatenate(([True], sorted_rows[1:] != sorted_rows[:-1])))
        for k, entry in enumerate(self.entry_hashes(data, columns, nonzero)):
            self.hashes[sorted_rows[starts], k] += np.add.reduceat(entry[order], starts)

    def dense_block(self, row0: int, block: np.ndarray, col0: int = 0) -> None:
        """Rows row0.. and columns col0.. of a dense matrix. Accumulates: a row read in several tiles (a Loom
        matrix, read in chunk-aligned tiles of features x cells) gets the same hash as a row read at once."""
        nonzero = self.values(block, stored_zeros_count=False)
        if self.feature_nonzero is not None:
            self.feature_nonzero[col0:col0 + block.shape[1]] |= nonzero.any(axis=0)
        if not self.content:
            return
        # Only the non-zero entries are hashed (a zero adds nothing to a row hash), in row-major order, so each
        # row's entries are contiguous as in a CSR block.
        row_of, column_of = np.nonzero(nonzero)
        per_row = np.bincount(row_of, minlength=block.shape[0])
        rows = slice(row0, row0 + block.shape[0])
        self.row_nonzero[rows] |= per_row > 0
        if row_of.size == 0:
            return
        offsets = np.concatenate(([0], np.cumsum(per_row)))
        data = block[row_of, column_of]
        for k, entry in enumerate(self.entry_hashes(data, column_of + col0, np.ones(data.size, dtype=bool))):
            cumulative = np.concatenate((np.zeros(1, dtype=np.uint64), np.cumsum(entry, dtype=np.uint64)))
            self.hashes[rows, k] += cumulative[offsets[1:]] - cumulative[offsets[:-1]]


def duplicate_rows(hashes: np.ndarray, rows: np.ndarray) -> tuple[int, list[tuple[int, int]]]:
    """Rows (among rows) identical to an earlier one, and a few (first, duplicate) pairs."""
    if rows.size < 2:
        return 0, []
    subset = hashes[rows]
    order = np.lexsort((rows, subset[:, 1], subset[:, 0]))
    sorted_hashes = subset[order]
    same = np.all(sorted_hashes[1:] == sorted_hashes[:-1], axis=1)
    n_duplicates = int(np.count_nonzero(same))
    examples: list[tuple[int, int]] = []
    if n_duplicates:
        sorted_rows = rows[order]
        start = 0
        for i in range(1, len(order)):
            if not same[i - 1]:
                start = i
            elif len(examples) < MATRIX_EXAMPLES:
                examples.append((int(sorted_rows[start]), int(sorted_rows[i])))
            else:
                break
    return n_duplicates, examples


def shape_mismatch(info: dict[str, Any], node: Any, expected: tuple[int | None, int | None] | None) -> str | None:
    """Why the shape a matrix declares cannot be trusted, or None. The shape attribute of a sparse matrix is only
    a declaration: it must match the length of indptr (rows + 1 for CSR, columns + 1 for CSC), the stored data
    and indices, and the obs and var indexes (expected: their lengths, None when unknown). Nothing is read but
    array shapes, so no memory is allocated from a declared size before it is checked."""
    n_rows, n_cols = info["shape"]
    issues = []
    if info["encoding"] != "array":
        n_indptr = int(node["indptr"].shape[0]) if node["indptr"].ndim == 1 else -1
        outer = n_rows if info["encoding"] == "csr_matrix" else n_cols
        if n_indptr != outer + 1:
            issues.append(f"indptr has {n_indptr} values ({outer + 1} expected)")
        if node["data"].shape[:1] != node["indices"].shape[:1]:
            issues.append(f"data has {node['data'].shape[0]} values and indices {node['indices'].shape[0]}")
    if expected is not None:
        if expected[0] is not None and n_rows != expected[0]:
            issues.append(f"{n_rows} rows for {expected[0]} observations in the obs index")
        if expected[1] is not None and n_cols != expected[1]:
            issues.append(f"{n_cols} columns for {expected[1]} features in the var index")
        # The axis indptr does not bound (CSR columns, CSC rows) is checked against its index only.
        if info["encoding"] == "csr_matrix" and expected[1] is None:
            issues.append(f"its {n_cols} columns cannot be checked: no var index")
        if info["encoding"] == "csc_matrix" and expected[0] is None:
            issues.append(f"its {n_rows} rows cannot be checked: no obs index")
    if not issues:
        return None
    return f"declared shape {n_rows} x {n_cols} does not match the file: {'; '.join(issues)}"


def summarize_matrix(node: Any, content: bool, row_groups: dict[str, np.ndarray] | None = None,
                     obs_names: Any = None, expected: tuple[int | None, int | None] | None = None,
                     features: bool = False) -> dict[str, Any] | None:
    """Encoding, dtype and zeros of a matrix; with content, the counts rules (see MATRIX_BLOCK_VALUES).
    row_groups: named boolean masks over the rows (e.g. in_tissue values), each summarised apart.
    expected: (n_obs, n_vars) from the obs and var indexes; a matrix whose shape does not match them (or its own
    indptr) is unreadable. features: also list the columns without a non-zero value (zero_feature_indices)."""
    info = matrix_parts(node)
    if info is None or info.get("readable") is False:
        return info
    mismatch = shape_mismatch(info, node, expected)
    if mismatch:
        info["readable"] = False
        info["error"] = mismatch
        return info
    n_rows, n_cols = info["shape"]
    scan = MatrixScan(n_rows, n_cols, content, features)
    try:
        if info["encoding"] == "array":
            step = max(1, MATRIX_BLOCK_VALUES // max(n_cols, 1))
            for row0 in range(0, n_rows, step):
                scan.dense_block(row0, np.asarray(node[row0:row0 + step]))
            info["n_stored"] = n_rows * n_cols
        else:
            indptr = np.asarray(node["indptr"][()], dtype=np.int64)
            data_node, indices_node = node["data"], node["indices"]
            if indptr.size and (indptr[0] != 0 or int(indptr[-1]) != int(data_node.shape[0]) or np.any(np.diff(indptr) < 0)):
                raise ValueError(f"indptr must start at 0, be non-decreasing and end at the {data_node.shape[0]} stored values")
            block = scan.csr_block if info["encoding"] == "csr_matrix" else scan.csc_block
            n_outer = len(indptr) - 1
            start = 0
            while start < n_outer:
                stop = int(np.searchsorted(indptr, indptr[start] + MATRIX_BLOCK_VALUES, side="right")) - 1
                stop = min(max(stop, start + 1), n_outer)
                lo, hi = int(indptr[start]), int(indptr[stop])
                block(start, indptr[start:stop + 1], np.asarray(data_node[lo:hi]), np.asarray(indices_node[lo:hi]))
                start = stop
            info["n_stored"] = int(indptr[-1])
    except Exception as exc:  # noqa: BLE001 - a corrupt or unexpected matrix is reported, not fatal
        info["readable"] = False
        info["error"] = f"{type(exc).__name__}: {exc}"
        return info
    info["n_values"] = n_rows * n_cols
    info["n_zeros"] = n_rows * n_cols - scan.n_nonzero
    if info["encoding"] != "array":
        info["n_explicit_zeros"] = scan.n_explicit_zeros
    zero_features = scan.zero_features()
    if zero_features is not None:
        info["zero_feature_indices"] = zero_features
    if not content:
        return info
    return add_counts_summary(info, scan, n_rows, row_groups, obs_names)


def add_counts_summary(info: dict[str, Any], scan: MatrixScan, n_rows: int, row_groups: dict[str, np.ndarray] | None,
                       obs_names: Any) -> dict[str, Any]:
    """The counts rules of a scanned raw matrix: values, empty and identical rows (also per row group)."""
    info["n_nonfinite"] = scan.n_nonfinite
    info["n_negative"] = scan.n_negative
    info["n_non_integer"] = scan.n_non_integer
    info["non_integer_examples"] = scan.non_integer_examples
    all_rows = np.arange(n_rows, dtype=np.int64)
    info.update(row_summary(scan, all_rows, obs_names))
    if row_groups:
        info["row_groups"] = {
            name: {"n_rows": int(mask.sum()), **row_summary(scan, all_rows[mask[:n_rows]], obs_names)}
            for name, mask in row_groups.items() if mask.size >= n_rows
        }
    return info


def row_summary(scan: MatrixScan, rows: np.ndarray, obs_names: Any) -> dict[str, Any]:
    empty = rows[~scan.row_nonzero[rows]]
    n_duplicates, pairs = duplicate_rows(scan.hashes, rows)
    names = obs_names() if callable(obs_names) and (empty.size or pairs) else None

    def label(row: int) -> str:
        return names[row] if names is not None and row < len(names) else f"row {row}"

    return {
        "n_empty_rows": int(empty.size),
        "empty_row_examples": [label(int(r)) for r in empty[:MATRIX_EXAMPLES]],
        "n_duplicate_rows": n_duplicates,
        "duplicate_examples": [[label(a), label(b)] for a, b in pairs],
    }


def in_tissue_groups(obs_series: dict[str, ObsColumn]) -> dict[str, np.ndarray] | None:
    """Rows per obs['in_tissue'] value (Visium raw matrix rules), or None without the column."""
    series = obs_series.get("in_tissue")
    if series is None or not len(series):
        return None
    if isinstance(series, list):
        series = ObsColumn.from_values(series)

    def as_int(value: str | None) -> int:
        try:
            number = float(value)  # type: ignore[arg-type]
        except (TypeError, ValueError):
            return -1
        return int(number) if number in (0.0, 1.0) else -1

    lut = np.array([as_int(value) for value in series.categories] or [-1], dtype=np.int64)
    valid = series.codes >= 0
    values = np.where(valid, lut[np.where(valid, series.codes, 0)], -1)
    return {f"in_tissue={flag}": values == flag for flag in (1, 0)}


def index_length(group: Any) -> int | None:
    """Number of rows of an AnnData dataframe (obs, var, raw.var), from the shape of its index."""
    if group is None or not is_group(group):
        return None
    for key in dataframe_index_keys(group):
        length = column_length(group[key])
        if length is not None:
            return length
    return None


def summarize_matrices(data: Any, obs_series: dict[str, ObsColumn], n_obs: int | None,
                       obs_names: Any = None) -> dict[str, Any]:
    """X, raw/X and every layer; the raw matrix (raw/X, or X without raw/X) with the counts rules. Each matrix
    must have the shape of the obs index (n_obs) and var index (raw.X: raw.var), else it is unreadable. With
    raw.X, X and raw.X also list their all-zero features (feature_is_filtered rules). obs_names: a callable
    returning the observation names (examples), read only when needed."""
    raw_present = "raw" in data and is_group(data["raw"]) and "X" in data["raw"]
    raw_path = "raw/X" if raw_present else "X"
    groups = in_tissue_groups(obs_series)
    n_vars = index_length(data["var"]) if "var" in data else None
    n_raw_vars = index_length(data["raw"]["var"]) if raw_present and "var" in data["raw"] else None
    paths = ["X"] + (["raw/X"] if raw_present else [])
    if "layers" in data and is_group(data["layers"]):
        paths += [f"layers/{key}" for key in sorted(data["layers"].keys())]
    out: dict[str, Any] = {}
    for path in paths:
        if path not in data:
            continue
        content = path == raw_path
        expected = (n_obs, n_raw_vars if path == "raw/X" else n_vars)
        summary = summarize_matrix(data[path], content, groups if content else None, obs_names if content else None,
                                   expected=expected, features=raw_present and path in ("X", "raw/X"))
        if summary is not None:
            summary["raw_counts"] = content
            out[path] = summary
    return out


# Loom matrices (dense, genes x cells) take the AnnData role ASAP's H5AD export gives them (asap_run
# anndata_mapping_loom_export.py): /attrs/anndata_mapping x_path -> X, raw_x_path -> raw.X, layers -> layers[name]
# (a path used as X or raw.X is not a layer). Without a mapping, the Loom convention (anndata.read_loom and the
# mapping defaults): /matrix -> X, /layers/<name> -> layers[name], no raw.X.
LOOM_MAPPING_KEY = "anndata_mapping"
# Layer names taken as raw.X when the Loom file has no anndata_mapping (AnndataMappingBuilder::RAW_LAYER_NAMES).
LOOM_RAW_LAYER_NAMES = ("raw_X", "raw.X", "raw")
LOOM_DEFAULT_X = "/matrix"


def read_loom_mapping(f: h5py.File) -> dict[str, Any] | None:
    """/attrs/anndata_mapping as a JSON object, or None (absent or not valid JSON)."""
    if "attrs" not in f or not is_group(f["attrs"]):
        return None
    text = read_dataset_scalar(f["attrs"], LOOM_MAPPING_KEY)
    if not isinstance(text, str):
        return None
    try:
        mapping = json.loads(text)
    except ValueError:
        return None
    return mapping if isinstance(mapping, dict) and mapping.get("x_path") else None


def loom_matrix_roles(f: h5py.File, mapping: dict[str, Any] | None) -> tuple[str, str | None, dict[str, str]]:
    """Loom dataset paths of X, raw.X (or None) and each layer."""

    def absolute(path: Any) -> str | None:
        text = str(path).strip() if path is not None else ""
        return (text if text.startswith("/") else f"/{text}") if text else None

    if mapping:
        x_path = absolute(mapping.get("x_path")) or LOOM_DEFAULT_X
        raw_path = absolute(mapping.get("raw_x_path"))
        declared = mapping.get("layers") if isinstance(mapping.get("layers"), dict) else {}
        layers = {str(name): path for name, value in declared.items() if (path := absolute(value))}
    else:
        x_path = LOOM_DEFAULT_X
        layers = {key: f"/layers/{key}" for key in sorted(f["layers"].keys())} if "layers" in f and is_group(f["layers"]) else {}
        # Same inference as ASAP's export (AnndataMappingBuilder::RAW_LAYER_NAMES): a layer named raw_X, raw.X or
        # raw is raw.X; otherwise /matrix is the only (raw) matrix.
        raw_path = next((layers[name] for name in LOOM_RAW_LAYER_NAMES if name in layers), None)
    return x_path, raw_path, {name: path for name, path in layers.items() if path not in (x_path, raw_path)}


def loom_tile_shape(node: h5py.Dataset) -> tuple[int, int]:
    """Genes x cells of a read tile: whole HDF5 chunks (each decompressed once), as many as fit in
    MATRIX_BLOCK_VALUES (at least one), along the genes first. A contiguous dataset is read by whole gene rows."""
    n_genes, n_cells = (int(s) for s in node.shape)
    chunk_genes, chunk_cells = node.chunks or (1, n_cells)
    chunk_genes = max(1, min(int(chunk_genes), n_genes))
    chunk_cells = max(1, min(int(chunk_cells), n_cells))
    n_chunks = max(1, MATRIX_BLOCK_VALUES // (chunk_genes * chunk_cells))
    along_genes = min(-(-n_genes // chunk_genes), n_chunks)
    along_cells = max(1, n_chunks // along_genes)
    return min(chunk_genes * along_genes, n_genes), min(chunk_cells * along_cells, n_cells)


def summarize_loom_matrix(f: h5py.File, path: str, content: bool, row_groups: dict[str, np.ndarray] | None = None,
                          obs_names: Any = None, features: bool = False) -> dict[str, Any]:
    """A Loom matrix in AnnData orientation (shape cells x genes). Loom stores dense matrices, so there is no
    sparse encoding to check: without content or features only shape and dtype are read; with content (the raw
    matrix) the counts rules, streamed in chunk-aligned tiles of genes x cells. features: also list the genes
    without a non-zero value (zero_feature_indices), as for an .h5ad (feature_is_filtered against X and raw.X)."""
    info: dict[str, Any] = {"encoding": "array", "orientation": "genes_x_cells", "loom_path": path}
    node = f[path] if path in f else None
    if node is None or not is_array(node) or node.ndim != 2:
        detail = "not found in the Loom file" if node is None else "not a 2-D dataset"
        info.update({"shape": [int(s) for s in node.shape][::-1] if node is not None and is_array(node) else None,
                     "readable": False, "error": f"{path} {detail}"})
        return info
    n_genes, n_cells = (int(s) for s in node.shape)
    info.update({"shape": [n_cells, n_genes], "dtype": str(node.dtype)})
    if not content and not features:
        return info
    scan = MatrixScan(n_cells, n_genes, content, features)
    tile_genes, tile_cells = loom_tile_shape(node)
    try:
        for cell0 in range(0, n_cells, tile_cells):
            for gene0 in range(0, n_genes, tile_genes):
                tile = np.asarray(node[gene0:gene0 + tile_genes, cell0:cell0 + tile_cells])
                scan.dense_block(cell0, tile.T, col0=gene0)
    except Exception as exc:  # noqa: BLE001 - a corrupt or unexpected matrix is reported, not fatal
        info["readable"] = False
        info["error"] = f"{type(exc).__name__}: {exc}"
        return info
    info["n_stored"] = info["n_values"] = n_cells * n_genes
    info["n_zeros"] = n_cells * n_genes - scan.n_nonzero
    zero_features = scan.zero_features()
    if zero_features is not None:
        info["zero_feature_indices"] = zero_features
    if not content:
        return info
    return add_counts_summary(info, scan, n_cells, row_groups, obs_names)


def summarize_loom_matrices(f: h5py.File, obs_series: dict[str, ObsColumn], obs_index: ObsColumn | None = None) -> dict[str, Any]:
    """X, raw/X and layers of a Loom file, keyed as in an .h5ad extract; the raw matrix (raw.X, or X without
    raw.X) with the counts rules. With raw.X, X and raw.X also list their all-zero genes (feature_is_filtered
    rules): ASAP's H5AD export copies /row_attrs/feature_is_filtered to var unchanged."""
    mapping = read_loom_mapping(f)
    x_path, raw_path, layers = loom_matrix_roles(f, mapping)
    raw_role = "raw/X" if raw_path else "X"

    index_key = str((mapping or {}).get("obs_index_key") or "CellID")

    def obs_names() -> list[str] | None:
        index = obs_index
        if index is None:
            cols = f["col_attrs"] if "col_attrs" in f and is_group(f["col_attrs"]) else None
            index = read_obs_column(cols[index_key]) if cols is not None and index_key in cols else None
        return [v if v is not None else "" for v in index.values_list()] if index is not None else None

    roles = [("X", x_path)] + ([("raw/X", raw_path)] if raw_path else []) + [(f"layers/{name}", path) for name, path in layers.items()]
    out: dict[str, Any] = {}
    for role, path in roles:
        content = role == raw_role
        summary = summarize_loom_matrix(f, path, content, in_tissue_groups(obs_series) if content else None,
                                        obs_names if content else None,
                                        features=raw_path is not None and role in ("X", "raw/X"))
        summary["raw_counts"] = content
        out[role] = summary
    return out


def read_matrix_dims_h5ad(f: h5py.File) -> dict[str, Any]:
    n_obs = None
    n_vars = None
    encoding = None
    if "X" not in f:
        return {"n_obs": n_obs, "n_vars": n_vars, "encoding": encoding}

    x = f["X"]
    encoding = decode_attr(x.attrs.get("encoding-type"))
    shape_attr = x.attrs.get("shape")
    if shape_attr is not None:
        sh = tuple(int(s) for s in shape_attr)
        if len(sh) >= 2:
            return {"n_obs": sh[0], "n_vars": sh[1], "encoding": encoding}

    if is_array(x) and len(x.shape) >= 2:
        return {"n_obs": int(x.shape[0]), "n_vars": int(x.shape[1]), "encoding": encoding}

    return {"n_obs": n_obs, "n_vars": n_vars, "encoding": encoding}


def read_obs_declared_columns(f: h5py.File) -> list[str]:
    if "obs" not in f:
        return []
    return read_dataframe_declared_columns(f["obs"])


def array_stats(arr: np.ndarray) -> tuple[bool, bool]:
    if not np.issubdtype(arr.dtype, np.floating):
        return False, False
    return bool(np.isinf(arr).any()), bool(np.isnan(arr).any())


def scan_float_array(node: Any) -> tuple[bool, bool, bool]:
    """(has_inf, has_nan, all_nan) of a stored array, read in blocks of rows (A4: an embedding of millions of
    cells is never loaded at once). Not floating point, or empty: no inf, no NaN."""
    if node.dtype.kind != "f" or node.size == 0:
        return False, False, False
    if node.ndim == 0:
        value = np.asarray(node[()])
        return bool(np.isinf(value).any()), bool(np.isnan(value).any()), bool(np.isnan(value).all())
    row_size = max(1, math.prod(int(n) for n in node.shape[1:]))
    step = max(1, MATRIX_BLOCK_VALUES // row_size)
    has_inf = has_nan = False
    all_nan = True
    for row0 in range(0, int(node.shape[0]), step):
        block = np.asarray(node[row0:row0 + step])
        nan = np.isnan(block)
        if not has_nan and nan.any():
            has_nan = True
        if all_nan and not nan.all():
            all_nan = False
        if not has_inf and np.isinf(block).any():
            has_inf = True
    return has_inf, has_nan, all_nan


def stored_array_meta(node: Any) -> dict[str, Any]:
    has_inf, has_nan, all_nan = scan_float_array(node)
    dtype = "str" if is_string_dtype(node.dtype) else str(node.dtype)
    return array_meta(node.shape, dtype, has_inf, has_nan, all_nan)


def describe_obsm_entry(node: Any) -> dict[str, Any]:
    """One obsm value: an array gets shape, dtype (and kind), inf/NaN flags; anything else (a sparse matrix, a
    dataframe, another group) its encoding-type as "type" and its shape, so it is reported, never dropped (B6)."""
    if is_array(node):
        return stored_array_meta(node)
    if not is_group(node):
        return {"type": "unknown"}
    encoding = str(decode_attr(node.attrs.get("encoding-type", "")) or "group")
    if encoding in ("array", "dense_array") and "data" in node and is_array(node["data"]):
        return stored_array_meta(node["data"])
    entry: dict[str, Any] = {"type": encoding}
    shape = node.attrs.get("shape")
    if shape is not None:
        entry["shape"] = [int(n) for n in np.asarray(shape).reshape(-1).tolist()]
    elif encoding == "dataframe":
        entry["shape"] = [index_length(node), len(read_dataframe_declared_columns(node))]
    return entry


def read_obsm_array_meta(obsm_group: h5py.Group, key: str) -> dict[str, Any] | None:
    if key not in obsm_group:
        return None
    return describe_obsm_entry(obsm_group[key])


def describe_pairwise_entries(group: Any) -> dict[str, Any] | None:
    """obsp, varm, varp: per key its type (array, or the encoding-type of a sparse matrix or other group), shape and
    size (number of stored values: array size, length of a sparse matrix's data), which MUST NOT be zero."""
    if group is None or not is_group(group):
        return None
    out: dict[str, Any] = {}
    for key, node in group_items(group):
        if is_array(node):
            out[key] = {"type": "array", "shape": [int(n) for n in node.shape], "size": int(node.size),
                        "dtype": str(node.dtype)}
            continue
        if not is_group(node):
            continue
        encoding = str(decode_attr(node.attrs.get("encoding-type", "")) or "group")
        shape = node.attrs.get("shape")
        entry: dict[str, Any] = {"type": encoding}
        if shape is not None:
            entry["shape"] = [int(n) for n in np.asarray(shape).reshape(-1).tolist()]
        if "data" in node and is_array(node["data"]):
            entry["size"] = int(node["data"].shape[0]) if node["data"].ndim else int(node["data"].size)
        out[key] = entry
    return out


def read_col_embedding_meta(f: h5py.File, path: str) -> dict[str, Any] | None:
    if path not in f:
        return None
    node = f[path]
    if not is_array(node) or node.ndim == 0:
        return None
    return stored_array_meta(node)


def walk_nested_extension(
    group: h5py.Group, prefix_parts: list[str], scalars: dict, arrays: dict, groups: list | None = None
) -> None:
    for key in group.keys():
        node = group[key]
        rel = "/".join(prefix_parts + [key])
        if is_group(node):
            if groups is not None:
                groups.append(rel)
            walk_nested_extension(node, prefix_parts + [key], scalars, arrays, groups)
            continue
        if not is_array(node):
            continue
        if node.ndim == 0:
            val = node[()]
            if isinstance(val, bytes):
                val = val.decode("utf-8", "replace")
            scalars[rel] = uns_scalar(val)
        else:
            shape = normalize_hwc_shape(tuple(int(s) for s in node.shape))
            has_inf, has_nan, all_nan = scan_float_array(node)
            meta = array_meta(shape, str(node.dtype), has_inf, has_nan, all_nan)
            # Small 1-D string lists (e.g. perturb derived_genomic_regions) are validated by
            # value, so keep them; numeric arrays (images, coordinates) stay shape/dtype only.
            if node.ndim == 1 and node.size <= MAX_NESTED_STRING_VALUES and is_string_dtype(node.dtype):
                meta["values"] = [decode_obs_value(v) or "" for v in node[()].tolist()]
            arrays[rel] = meta


def build_nested_extension(f: h5py.File, prefix: str, include_groups: bool = False) -> dict[str, Any] | None:
    """Scalars and array metadata under prefix; with include_groups, also the relative path of
    every nested group (uns/spatial: a library dict may be empty, since all its keys are optional)."""
    if prefix not in f:
        return None
    root = f[prefix]
    if not is_group(root):
        return None
    scalars: dict[str, Any] = {}
    arrays: dict[str, Any] = {}
    groups: list[str] | None = [] if include_groups else None
    walk_nested_extension(root, [], scalars, arrays, groups)
    if not scalars and not arrays and not groups:
        return None
    out: dict[str, Any] = {"type": "nested"}
    if scalars:
        out["scalars"] = scalars
    if arrays:
        out["arrays"] = arrays
    if groups:
        out["groups"] = groups
    return out


def read_segmentation_ids(f: h5py.File, spatial_root: str) -> dict[str, set[str]]:
    """segment_id values of every compartment, per library that has a segmentation."""
    out: dict[str, set[str]] = {}
    if spatial_root not in f or not is_group(f[spatial_root]):
        return out
    for library_id, node in group_items(f[spatial_root]):
        if not is_group(node) or "segmentation" not in node:
            continue
        segmentation = node["segmentation"]
        ids: set[str] = set()
        if is_group(segmentation):
            for _name, compartment in group_items(segmentation):
                if is_group(compartment):
                    ids.update(v for v in read_string_series(compartment, "segment_id") if v is not None)
        out[library_id] = ids
    return out


# Segmentation polygons (schema_spatial.md "Cell segmentation"): uns['spatial'][library_id]['segmentation']
# [compartment] holds GeoArrow offsets arrays with interleaved (n_vertices, 2) coordinates.
SEGMENTATION_OFFSET_KEYS = ("ring_offsets", "polygon_offsets", "geometry_offsets")
SEGMENTATION_METADATA_KEYS = ("method", "software", "software_version", "reference_image", "parameters")


def scalar_string(node: Any) -> str | None:
    """The value of a 0-d (or length-1) string dataset, else None."""
    if not is_array(node) or not is_string_dtype(node.dtype) or node.size != 1:
        return None
    value = node[()]
    if isinstance(value, np.ndarray):
        value = value.reshape(-1)[0]
    return decode_obs_value(value)


def summarize_offsets(node: Any) -> dict[str, Any]:
    """dtype, length, first and last value and monotonicity of an offsets array."""
    out: dict[str, Any] = {"ndim": int(node.ndim), "dtype": str(node.dtype), "length": int(node.shape[0]) if node.ndim else 0}
    if node.ndim != 1 or node.dtype.kind not in "iu" or node.shape[0] == 0:
        return out
    values = np.asarray(node[()], dtype=np.int64)
    out.update({"first": int(values[0]), "last": int(values[-1]), "non_decreasing": bool(np.all(values[1:] >= values[:-1]))})
    return out


def offsets_valid(summary: dict[str, Any] | None, end: int) -> bool:
    return bool(summary and summary.get("first") == 0 and summary.get("last") == end and summary.get("non_decreasing"))


def summarize_compartment(node: Any) -> dict[str, Any]:
    """One segmentation compartment: keys, geometry_type, segment_id, coords, offsets, rings and metadata."""
    out: dict[str, Any] = {"is_group": is_group(node)}
    if not is_group(node):
        return out
    keys = sorted(node.keys())
    out["keys"] = keys
    if "geometry_type" in node:
        out["geometry_type"] = scalar_string(node["geometry_type"])
    if "segment_id" in node and is_array(node["segment_id"]):
        ids_node = node["segment_id"]
        ids: dict[str, Any] = {"ndim": int(ids_node.ndim), "dtype": str(ids_node.dtype), "is_string": is_string_dtype(ids_node.dtype)}
        if ids_node.ndim == 1:
            values = [v if v is not None else "" for v in read_string_series(node, "segment_id")]
            ids["length"] = len(values)
            seen: set[str] = set()
            duplicated: list[str] = []
            n_duplicated = 0
            for value in values:
                if value in seen:
                    n_duplicated += 1
                    if len(duplicated) < SEGMENT_ID_EXAMPLES:
                        duplicated.append(value)
                seen.add(value)
            ids.update({"n_duplicated": n_duplicated, "duplicated_examples": duplicated,
                        "n_na": sum(1 for v in values if v.strip() == "na")})
            out["segment_ids_list"] = values
        out["segment_id"] = ids
    coords = None
    if "coords" in node and is_array(node["coords"]):
        coords_node = node["coords"]
        info: dict[str, Any] = {"shape": [int(s) for s in coords_node.shape], "dtype": str(coords_node.dtype)}
        if coords_node.ndim == 2 and coords_node.shape[1] == 2 and coords_node.dtype.kind == "f":
            coords = np.asarray(coords_node[()], dtype=np.float64)
            info["n_nonfinite"] = int(coords.size - np.count_nonzero(np.isfinite(coords)))
        out["coords"] = info
    offsets = {key: summarize_offsets(node[key]) for key in SEGMENTATION_OFFSET_KEYS if key in node and is_array(node[key])}
    out.update(offsets)
    if "metadata" in node:
        meta = node["metadata"]
        meta_out: dict[str, Any] = {"is_group": is_group(meta)}
        if is_group(meta):
            meta_out["keys"] = sorted(meta.keys())
            meta_out["values"] = {key: scalar_string(meta[key]) for key in meta.keys() if key in SEGMENTATION_METADATA_KEYS}
            parameters = meta_out["values"].get("parameters")
            if parameters is not None:
                try:
                    json.loads(parameters)
                    meta_out["parameters_json"] = True
                except ValueError:
                    meta_out["parameters_json"] = False
        out["metadata"] = meta_out
    out["rings"] = summarize_rings(node, coords, out)
    out.pop("segment_ids_list", None)
    return out


def summarize_rings(node: Any, coords: np.ndarray | None, summary: dict[str, Any]) -> dict[str, Any] | None:
    """Rings with fewer than 4 vertices, rings that are not closed, and polygons whose first ring is not
    the largest (a hole lies inside its exterior ring, so is smaller): read only when the offsets are valid."""
    if coords is None:
        return None
    n_vertices = coords.shape[0]
    ring_summary = summary.get("ring_offsets")
    if not offsets_valid(ring_summary, n_vertices):
        return None
    ring_offsets = np.asarray(node["ring_offsets"][()], dtype=np.int64)
    n_rings = len(ring_offsets) - 1
    multi = summary.get("geometry_type") == "MultiPolygon"
    if multi:
        if not offsets_valid(summary.get("polygon_offsets"), n_rings):
            return None
        polygon_rings = np.asarray(node["polygon_offsets"][()], dtype=np.int64)
    else:
        polygon_rings = None
    n_parts = len(polygon_rings) - 1 if polygon_rings is not None else n_rings
    if not offsets_valid(summary.get("geometry_offsets"), n_parts):
        return None
    geometry_offsets = np.asarray(node["geometry_offsets"][()], dtype=np.int64)
    if polygon_rings is None:
        polygon_rings = geometry_offsets

    starts, ends = ring_offsets[:-1], ring_offsets[1:]
    sizes = ends - starts
    short = sizes < 4
    closed = np.zeros(n_rings, dtype=bool)
    nonempty = sizes > 0
    closed[nonempty] = np.all(coords[starts[nonempty]] == coords[ends[nonempty] - 1], axis=1)
    open_rings = nonempty & ~closed

    # Shoelace area of each ring from the cross products of consecutive vertices.
    cross = coords[:-1, 0] * coords[1:, 1] - coords[1:, 0] * coords[:-1, 1] if n_vertices > 1 else np.zeros(0)
    cumulative = np.concatenate(([0.0], np.cumsum(cross)))
    last_pair = np.maximum(ends - 1, starts)
    area = np.abs(cumulative[np.minimum(last_pair, len(cumulative) - 1)] - cumulative[np.minimum(starts, len(cumulative) - 1)]) / 2
    poly_starts, poly_ends = polygon_rings[:-1], polygon_rings[1:]
    with_holes = np.flatnonzero(poly_ends - poly_starts >= 2)
    hole_area = area.copy()
    hole_area[poly_starts[poly_ends > poly_starts]] = 0
    n_bad_exterior = 0
    bad_polygons = np.zeros(0, dtype=np.int64)
    if with_holes.size:
        filled = np.flatnonzero(poly_ends > poly_starts)
        largest_hole = np.maximum.reduceat(hole_area, poly_starts[filled])
        largest = np.zeros(len(poly_starts))
        largest[filled] = largest_hole
        bad = largest[with_holes] >= area[poly_starts[with_holes]]
        bad_polygons = with_holes[bad]
        n_bad_exterior = int(bad_polygons.size)

    # Segment of each ring (or polygon), to name examples by segment_id.
    ids = summary.get("segment_ids_list") or []

    def segment_of_rings(rings: np.ndarray) -> list[str]:
        polygons = np.searchsorted(polygon_rings, rings, side="right") - 1 if summary.get("geometry_type") == "MultiPolygon" else rings
        segments = np.searchsorted(geometry_offsets, polygons, side="right") - 1
        return [ids[s] if 0 <= s < len(ids) else f"segment {s}" for s in segments[:SEGMENT_ID_EXAMPLES].tolist()]

    def segment_of_polygons(polygons: np.ndarray) -> list[str]:
        segments = np.searchsorted(geometry_offsets, polygons, side="right") - 1 if multi else polygons
        return [ids[s] if 0 <= s < len(ids) else f"segment {s}" for s in segments[:SEGMENT_ID_EXAMPLES].tolist()]

    return {
        "n_rings": int(n_rings),
        "n_short": int(np.count_nonzero(short)),
        "short_examples": segment_of_rings(np.flatnonzero(short)),
        "n_open": int(np.count_nonzero(open_rings)),
        "open_examples": segment_of_rings(np.flatnonzero(open_rings)),
        "n_exterior_not_largest": n_bad_exterior,
        "exterior_examples": segment_of_polygons(bad_polygons),
    }


def summarize_segmentations(f: Any, spatial_root: str) -> dict[str, Any] | None:
    """Per library with a segmentation entry: its compartments (or is_group false), each summarised."""
    if spatial_root not in f or not is_group(f[spatial_root]):
        return None
    out: dict[str, Any] = {}
    for library_id, node in group_items(f[spatial_root]):
        if not is_group(node) or "segmentation" not in node:
            continue
        segmentation = node["segmentation"]
        if not is_group(segmentation):
            out[library_id] = {"is_group": False}
            continue
        out[library_id] = {
            "is_group": True,
            "compartments": {name: summarize_compartment(child) for name, child in group_items(segmentation)},
        }
    return out or None


def summarize_segment_ids(
    f: h5py.File, spatial_root: str, obs_series: dict[str, ObsColumn]
) -> dict[str, Any] | None:
    """obs['segment_id'] per obs['spatial_library_id'] value, against the segment_id arrays of that
    library's segmentation: duplicated values (other than "na") and values that are not a segment
    of the library (a library without segmentation allows only "na"). Uncapped counts, a few
    examples. None unless both obs columns are present."""
    obs_series = as_obs_columns(obs_series)
    libraries = obs_series.get("spatial_library_id")
    segments = obs_series.get("segment_id")
    if libraries is None or segments is None or not len(libraries) or len(libraries) != len(segments):
        return None
    known = read_segmentation_ids(f, spatial_root)
    # A missing library or segment counts as "" (a segment "" is unknown to every segmentation).
    library_names = libraries.categories + [""]
    library_index = np.where(libraries.codes >= 0, libraries.codes, len(libraries.categories))
    segment_codes, segment_categories = segments.stripped()
    segment_names = segment_categories + [""]
    segment_index = np.where(segment_codes >= 0, segment_codes, len(segment_categories))
    is_na = np.array([name == "na" for name in segment_names], dtype=bool)[segment_index]
    n_obs = np.bincount(library_index, minlength=len(library_names))
    n_na = np.bincount(library_index[is_na], minlength=len(library_names))
    keys = library_index[~is_na].astype(np.int64) * len(segment_names) + segment_index[~is_na]
    uniq, first, counts = np.unique(keys, return_index=True, return_counts=True)
    order = np.argsort(first, kind="stable")
    uniq, counts = uniq[order], counts[order]
    key_library, key_segment = np.divmod(uniq, len(segment_names))
    per_library: dict[str, dict[str, Any]] = {}
    for code in np.flatnonzero(n_obs).tolist():
        library_id = library_names[code]
        mine = key_library == code
        segment_of = key_segment[mine]
        known_ids = known.get(library_id, ())
        is_known = np.array([name in known_ids for name in segment_names], dtype=bool)
        duplicated = segment_of[counts[mine] >= 2]
        unknown = segment_of[~is_known[segment_of]]
        entry = per_library.setdefault(library_id, {
            "n_obs": 0, "n_na": 0, "n_duplicated": 0, "duplicated_examples": [],
            "n_unknown": 0, "unknown_examples": [], "segmentation": library_id in known,
        })
        # Two codes can name one library (a categorical with repeated categories): their counts add up.
        entry["n_obs"] += int(n_obs[code])
        entry["n_na"] += int(n_na[code])
        entry["n_duplicated"] += int(duplicated.size)
        entry["n_unknown"] += int(unknown.size)
        for name, values in (("duplicated_examples", duplicated), ("unknown_examples", unknown)):
            room = SEGMENT_ID_EXAMPLES - len(entry[name])
            entry[name].extend(segment_names[i] for i in values[:max(room, 0)].tolist())
    return {"libraries": per_library}


def pair_counts(ids: ObsColumn, labels: ObsColumn | None, rows: np.ndarray | None = None,
                strip: bool = False) -> list[tuple[str, str | None, int]]:
    """(id, label, n_cells) of the given rows (all rows by default), in the order of their first cell; a missing
    label is None. With strip, values equal once stripped are one value (facets)."""
    id_codes, id_names = ids.stripped() if strip else (ids.codes, ids.categories)
    if labels is not None:
        label_codes, label_names = labels.stripped() if strip else (labels.codes, labels.categories)
    else:
        label_codes, label_names = np.full(len(ids), -1, dtype=np.int64), []
    if rows is None:
        rows = np.ones(len(ids), dtype=bool)
    rows = rows & (id_codes >= 0)
    radix = len(label_names) + 1
    keys = id_codes[rows].astype(np.int64) * radix + (label_codes[rows] + 1)
    uniq, first, counts = np.unique(keys, return_index=True, return_counts=True)
    order = np.argsort(first, kind="stable")
    out = []
    for key, n in zip(uniq[order].tolist(), counts[order].tolist()):
        id_code, label_code = divmod(key, radix)
        out.append((id_names[id_code], label_names[label_code - 1] if label_code else None, int(n)))
    return out


def store_obs_label_pairs(
    obs_series: dict[str, ObsColumn],
    id_field: str,
    label_field: str,
) -> dict[str, Any] | None:
    """Return every distinct {id, label} pair with the number of cells carrying it (cells with both values).

    Not capped: these are the ontology facets (cell type, tissue, ...) that downstream
    catalogs index, and large atlases can carry well over a few hundred values. IDs of cells without a label
    are in obs.columns (the ID is validated, the missing label reported apart).
    """
    ids = obs_series.get(id_field)
    labels = obs_series.get(label_field)
    if ids is None or labels is None or len(ids) != len(labels):
        return None
    pairs = [{"id": i, "label": l, "n_cells": n} for i, l, n in pair_counts(ids, labels, rows=labels.codes >= 0)]
    if not pairs:
        return None
    return paired_block(label_field, pairs)


def build_paired_obs(obs_series: dict[str, ObsColumn], obs_cols: list[str]) -> dict[str, Any]:
    obs_series = as_obs_columns(obs_series)
    paired: dict[str, Any] = {}
    for id_field, label_field in LABEL_PAIRS_OBS.items():
        if id_field not in obs_cols or label_field not in obs_cols:
            continue
        block = store_obs_label_pairs(obs_series, id_field, label_field)
        if block:
            paired[id_field] = block
    return paired


# Examples kept per obs column issue (missing values, duplicated index values) and unused categories listed.
OBS_ISSUE_EXAMPLES = 3
MAX_UNUSED_CATEGORIES = 20


def row_names(index: ObsColumn | None, rows: list[int]) -> list[str]:
    """Observation names (obs index) of rows, or "row N" without an index."""
    out = []
    for row in rows:
        name = index.value(row) if index is not None and row < len(index) else None
        out.append(name if name is not None else f"row {row}")
    return out


def build_obs_columns(
    obs_series: dict[str, ObsColumn],
    obs_cols: list[str],
    group: Any = None,
    index: ObsColumn | None = None,
) -> dict[str, Any]:
    """Every schema obs column present: distinct values (as stored), missing values (count, examples), unused
    declared categories and, with the obs group (.h5ad, Zarr), the storage dtype (column_dtype)."""
    obs_series = as_obs_columns(obs_series)
    columns: dict[str, Any] = {}
    for col in obs_cols:
        if col not in SCHEMA_OBS_FIELDS:
            continue
        entry: dict[str, Any] = {}
        series = obs_series.get(col)
        if series is not None:
            if col not in VALUES_NOT_LISTED_OBS_FIELDS:
                distinct, truncated = series.distinct()
                entry["distinct_values"] = distinct
                if truncated:
                    entry["truncated"] = True
            if col in COUNTED_OBS_FIELDS:
                entry["value_counts"] = series.value_counts()
            entry["n_missing"] = series.n_missing
            if series.n_missing:
                entry["missing_examples"] = row_names(index, series.missing_rows(OBS_ISSUE_EXAMPLES))
            unused = series.unused()
            if unused:
                entry["n_unused_categories"] = len(unused)
                entry["unused_categories"] = unused[:MAX_UNUSED_CATEGORIES]
        else:
            entry["readable"] = False
        dtype = column_dtype(group, col) if group is not None else None
        if dtype:
            entry["dtype"] = dtype
        columns[col] = entry
    return columns


def summarize_obs_index(index: ObsColumn | None) -> dict[str, Any] | None:
    """obs index (observation names, MUST be unique): size, missing names, names used more than once."""
    if index is None:
        return None
    counts = index.counts()
    repeated = np.flatnonzero(counts >= 2)
    first = index.first_seen()
    examples = [index.categories[i] for i in first[np.isin(first, repeated)][:OBS_ISSUE_EXAMPLES].tolist()]
    return {
        "n": len(index),
        "n_missing": index.n_missing,
        "n_duplicated": int(counts[repeated].sum() - repeated.size),
        "n_duplicated_values": int(repeated.size),
        "duplicated_examples": examples,
    }


# obs columns whose type is int (schema_spatial.md): their storage dtype is recorded (.h5ad, Zarr), since the
# distinct values are strings and "12.0" from a float column would read as an integer. Every schema obs and var
# column now records its dtype (build_obs_columns, build_var_columns); kept for the extract specification.
TYPED_OBS_FIELDS = ("array_row", "array_col", "in_tissue")


def column_dtype(group: Any, column: str) -> str | None:
    """Storage dtype of a dataframe column (obs, var, raw.var): the numpy dtype ("int64", "float64", "bool"),
    "str" for strings, "categorical[<categories dtype>]", or the encoding-type of another group (e.g.
    "nullable-boolean", "nullable-integer", "string-array")."""
    if group is None or column not in group:
        return None
    node = group[column]
    if is_array(node):
        return "str" if is_string_dtype(node.dtype) else str(node.dtype)
    if not is_group(node):
        return None
    encoding = str(decode_attr(node.attrs.get("encoding-type")) or "group")
    if encoding == "categorical" and "categories" in node and is_array(node["categories"]):
        categories = node["categories"].dtype
        return f"categorical[{'str' if is_string_dtype(categories) else categories}]"
    if encoding == "categorical" and "categories" in node and is_group(node["categories"]):
        return "categorical[str]"
    return encoding


def build_var_columns(var_series: dict[str, list[str | None]], var_cols: list[str], group: Any = None) -> dict[str, Any]:
    """Schema var columns: per-feature values and, with the var group (.h5ad, Zarr, .h5mu), the storage dtype."""
    columns: dict[str, Any] = {}
    for col in var_cols:
        if col not in SCHEMA_VAR_FIELDS:
            continue
        series = var_series.get(col)
        dtype = column_dtype(group, col) if group is not None else None
        if not series:
            if dtype:
                columns[col] = {"per_feature_values": [], "dtype": dtype}
            continue
        columns[col] = var_column([str(v) if v is not None else "" for v in series])
        if dtype:
            columns[col]["dtype"] = dtype
    return columns


def read_var_series(group: Any, var_cols: list[str]) -> dict[str, list[str | None]]:
    """Per-feature values of the schema var columns only (other columns are listed by name)."""
    if group is None:
        return {}
    return {col: series for col in var_cols if col in SCHEMA_VAR_FIELDS and (series := read_string_series(group, col))}


def build_paired_uns(uns_scalars: dict[str, Any]) -> dict[str, Any]:
    paired: dict[str, Any] = {}
    term_id = uns_scalars.get("organism_ontology_term_id")
    label = uns_scalars.get("organism")
    if term_id is not None and label is not None:
        paired["organism_ontology_term_id"] = paired_block(
            "organism",
            [{"id": str(term_id), "label": str(label)}],
        )
    return paired


def count_obs_pairs(
    obs_series: dict[str, ObsColumn],
    id_field: str,
    label_field: str,
    id_only: bool,
) -> list[dict[str, Any]]:
    """Count {id, label} pairs per cell (values stripped). With id_only, keep only rows that have an ID but no
    label (label None); otherwise keep every row with an ID. Rows without an ID are dropped."""
    ids = obs_series.get(id_field)
    if ids is None or not len(ids):
        return []
    labels = obs_series.get(label_field)
    if labels is not None and len(labels) != len(ids):
        labels = None
    rows = None
    if id_only and labels is not None:
        rows = labels.stripped()[0] < 0
    return [{"id": i, "label": l, "n_cells": n} for i, l, n in pair_counts(ids, labels, rows=rows, strip=True)]


def build_facet_pairs(
    obs_series: dict[str, ObsColumn],
    obs_cols: list[str],
    uns_scalars: dict[str, Any],
    paired_uns: dict[str, Any],
) -> dict[str, Any]:
    """Facet-only pairs that paired_fields leaves out, kept apart so validation input is unchanged.

    - obs: rows with an ontology ID but no label (or no label column), label None;
      plus FACET_ONLY_OBS_PAIRS (organism per cell, older schemas), every row with an ID.
    - uns: organism ID without an organism label.
    FacetMetadataBuilder merges these with paired_fields.
    """
    obs_series = as_obs_columns(obs_series)
    obs: dict[str, Any] = {}
    for id_field, label_field in LABEL_PAIRS_OBS.items():
        if id_field not in obs_cols:
            continue
        pairs = count_obs_pairs(obs_series, id_field, label_field, id_only=True)
        if pairs:
            obs[id_field] = paired_block(label_field, pairs)
    for id_field, label_field in FACET_ONLY_OBS_PAIRS.items():
        if id_field not in obs_cols:
            continue
        pairs = count_obs_pairs(obs_series, id_field, label_field, id_only=False)
        if pairs:
            obs[id_field] = paired_block(label_field, pairs)

    uns: dict[str, Any] = {}
    term_id = uns_scalars.get("organism_ontology_term_id")
    if "organism_ontology_term_id" not in paired_uns and term_id is not None and str(term_id).strip():
        uns["organism_ontology_term_id"] = paired_block(
            "organism", [{"id": str(term_id).strip(), "label": None}]
        )
    return {"obs": obs, "uns": uns}


def dataframe_index_keys(group: Any) -> list[str]:
    """Where an AnnData dataframe keeps its index: the column the _index attribute names first, then the
    conventional "_index" and "index" datasets (B15: a file whose _index attribute names another column)."""
    keys: list[str] = []
    named = decode_attr(group.attrs.get("_index")) if hasattr(group, "attrs") else None
    if isinstance(named, str) and named and named in group:
        keys.append(named)
    keys += [key for key in ("_index", "index") if key in group and key not in keys]
    return keys


def read_index_column(group: Any) -> ObsColumn | None:
    if group is None or not is_group(group):
        return None
    for key in dataframe_index_keys(group):
        column = read_obs_column(group[key])
        if column is not None:
            return column
    return None


def resolve_var_index_series(var_group: h5py.Group) -> list[str] | None:
    column = read_index_column(var_group)
    if column is None or not len(column):
        return None
    return [v if v is not None else "" for v in column.values_list()]


def obs_columns_to_read(obs_cols: list[str], uns_keys: list[str]) -> list[str]:
    """The obs columns the checks use (A4): schema fields, segment_id, the facet-only pairs and every column with
    a {column}_colors uns key. Other columns are listed by name only, never read."""
    wanted = set(SCHEMA_OBS_FIELDS) | {"segment_id"} | set(FACET_ONLY_OBS_PAIRS) | set(FACET_ONLY_OBS_PAIRS.values())
    wanted |= {key[: -len(COLORS_SUFFIX)] for key in uns_keys if key.endswith(COLORS_SUFFIX) and len(key) > len(COLORS_SUFFIX)}
    return [col for col in obs_cols if col in wanted]


def read_obs_series(group: Any, columns: list[str], n_obs: int | None) -> tuple[dict[str, ObsColumn], dict[str, int]]:
    """The given obs columns as ObsColumn; a column whose length differs from the obs index (n_obs) is not read
    but returned in the mismatches (column -> length)."""
    series: dict[str, ObsColumn] = {}
    mismatches: dict[str, int] = {}
    if group is None:
        return series, mismatches
    for col in columns:
        if col not in group:
            continue
        node = group[col]
        length = column_length(node)
        if n_obs is not None and length is not None and length != n_obs:
            mismatches[col] = length
            continue
        column = read_obs_column(node)
        if column is not None:
            series[col] = column
    return series, mismatches


def assemble_extract(parsed: dict[str, Any]) -> dict[str, Any]:
    doc = {
        "specification": SPEC_REFERENCE,
        "source_url": parsed["source_url"],
        "format": parsed["format"],
        "extracted_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    }
    rest = {k: v for k, v in parsed.items() if k not in {"source_url", "format"}}
    return {**doc, **rest}


def parse_anndata(f: Any, data_root: Any = None) -> dict[str, Any]:
    """Extract of one AnnData object: an .h5ad file, the root of an AnnData-Zarr store, or the global
    obs/uns/obsm of a .h5mu file with the var, raw and X of one modality (data_root)."""
    data = f if data_root is None else data_root
    obs_group = f["obs"] if "obs" in f and is_group(f["obs"]) else None
    var_group = data["var"] if "var" in data and is_group(data["var"]) else None
    obs_cols = dataframe_stored_column_names(obs_group) if obs_group is not None else []
    var_cols = dataframe_stored_column_names(var_group) if var_group is not None else []
    uns_keys = list_group_columns(f["uns"]) if "uns" in f else []

    dims = read_matrix_dims_h5ad(data)
    n_obs = dims["n_obs"]
    n_vars = dims["n_vars"]
    matrix_encoding = dims["encoding"]
    declared_obs = read_obs_declared_columns(f)
    groups_present = top_level_groups(f, ["obs", "var", "X", "uns", "obsm"])

    # obs: the index, then only the columns the checks use, each checked against the index length first (A4).
    obs_index = read_index_column(obs_group)
    n_obs_index = len(obs_index) if obs_index is not None else None
    obs_series, length_mismatches = read_obs_series(obs_group, obs_columns_to_read(obs_cols, uns_keys), n_obs_index)

    paired_obs = build_paired_obs(obs_series, obs_cols)
    obs_columns = build_obs_columns(obs_series, obs_cols, obs_group, obs_index)
    obs_combinations = build_obs_combinations(obs_series, obs_cols)

    uns: dict[str, Any] = {}
    uns_scalars: dict[str, Any] = {}
    if "uns" in f:
        for key in uns_keys:
            val = read_dataset_scalar(f["uns"], key)
            if val is not None:
                uns[key] = uns_scalar(val)
                uns_scalars[key] = val

    paired_uns = build_paired_uns(uns_scalars)
    facet_pairs = build_facet_pairs(obs_series, obs_cols, uns_scalars, paired_uns)
    uns_entries = describe_uns_entries(f["uns"]) if "uns" in f else {}
    obs_category_counts = build_obs_category_counts(obs_group, obs_series, uns_keys)

    var_columns = build_var_columns(read_var_series(var_group, var_cols), var_cols, var_group)
    var_index = None
    var_index_series = resolve_var_index_series(var_group) if var_group is not None else None
    if var_index_series:
        var_index = var_column(var_index_series)
    raw_doc = describe_raw(data, var_index_series, var_columns)
    # A .h5mu modality has its own obs (same index as the global one, checked by the multiome rules).
    data_obs = data["obs"] if data_root is not None and "obs" in data and is_group(data["obs"]) else None
    n_obs_matrix = index_length(data_obs) if data_obs is not None else n_obs_index
    cache: dict[str, Any] = {}

    def obs_names() -> list[str] | None:
        if "names" not in cache:
            cache["names"] = [v if v is not None else "" for v in obs_index.values_list()] if obs_index is not None else None
        return cache["names"]

    matrices = summarize_matrices(data, obs_series, n_obs_matrix, obs_names)

    obsm_keys = list(f["obsm"].keys()) if "obsm" in f else []
    obsm = read_obsm_metas(f["obsm"]) if "obsm" in f and is_group(f["obsm"]) else {}

    extensions: dict[str, Any] = {}
    spatial = build_nested_extension(f, "uns/spatial", include_groups=True)
    if spatial:
        extensions["spatial"] = spatial
        segmentation = summarize_segmentations(f, "uns/spatial")
        if segmentation:
            spatial["segmentation"] = segmentation
    segment_ids = summarize_segment_ids(f, "uns/spatial", obs_series)
    perturb = build_nested_extension(f, "uns/genetic_perturbations")
    if perturb:
        extensions["genetic_perturbations"] = perturb

    matrix_inventory: dict[str, Any] = {"n_obs": n_obs, "n_vars": n_vars,
                                        "obs_index_length": n_obs_index, "var_index_length": index_length(var_group)}
    if matrix_encoding:
        matrix_inventory["encoding"] = str(matrix_encoding)

    obs_inventory: dict[str, Any] = {"column_names": obs_cols}
    if declared_obs:
        obs_inventory["declared_column_names"] = declared_obs
    if obs_category_counts:
        obs_inventory["category_counts"] = obs_category_counts
    if length_mismatches:
        obs_inventory["length_mismatches"] = length_mismatches

    var_doc: dict[str, Any] = {"columns": var_columns}
    if var_index is not None:
        var_doc["index"] = var_index

    obs_doc: dict[str, Any] = {"columns": obs_columns, "combinations": obs_combinations}
    index_summary = summarize_obs_index(obs_index)
    if index_summary is not None:
        obs_doc["index"] = index_summary
    if segment_ids:
        obs_doc["segment_ids"] = segment_ids

    return {
        "file_inventory": {
            "matrix": matrix_inventory,
            "structure": {"groups_present": groups_present},
            "obs": obs_inventory,
            "var": {"column_names": var_cols},
            "uns": {"top_level_keys": uns_keys, "entries": uns_entries},
            "obsm": {"keys": obsm_keys},
        },
        "raw": raw_doc,
        "matrices": matrices,
        "uns": uns,
        "paired_fields": {"obs": paired_obs, "uns": paired_uns},
        "facet_pairs": facet_pairs,
        "obs": obs_doc,
        "var": var_doc,
        "extensions": extensions or None,
        "obsm": obsm or None,
        "obsp": describe_pairwise_entries(f["obsp"]) if "obsp" in f else None,
        "varm": describe_pairwise_entries(data["varm"]) if "varm" in data else None,
        "varp": describe_pairwise_entries(data["varp"]) if "varp" in data else None,
    }


def parse_h5ad(file_path: Path) -> dict[str, Any]:
    container: dict[str, Any] = {"type": "h5ad"}
    with h5py.File(file_path, "r") as f:
        legacy = legacy_anndata_layout(f)
        container["anndata_version"] = anndata_version(f.attrs, legacy)
        if not legacy:
            parsed = parse_anndata(f)
    if legacy:
        # Written by anndata < 0.8: read through a view in the current layout; the check warns (h5ad.file_format).
        container["legacy_anndata_layout"] = legacy
        with legacy_anndata_view(file_path) as view, h5py.File(view, "r") as f:
            parsed = parse_anndata(f)
    return {"source_url": str(file_path.resolve()), "format": "h5ad", "container": container, **parsed}


# Multiome (schema_multiome.md): a MuData object in H5MU format, with exactly the modalities "rna" and "atac".
# The core obs, uns and obsm are the global ones; X, raw, layers and var are those of each modality. The
# extract's var/raw/matrix come from mod['rna'] (core gene rules); "multiome" summarises every modality,
# with mod['atac'].var and raw for the atac var rules.
MULTIOME_VAR_MODALITY = "atac"


def read_uns_scalars(group: Any) -> dict[str, Any]:
    out: dict[str, Any] = {}
    for key in list_group_columns(group):
        val = read_dataset_scalar(group, key)
        if val is not None:
            out[key] = uns_scalar(val)
    return out


def read_obsm_metas(group: Any) -> dict[str, Any]:
    return {key: describe_obsm_entry(node) for key, node in group_items(group)}


def describe_modality(mod: Any, global_index: list[str] | None, with_var: bool) -> dict[str, Any]:
    """One modality of a .h5mu file: obs index against the global one, obs columns, uns keys (and scalar
    values), obsm embeddings, X dimensions; with_var adds var (columns, index) and raw as for an .h5ad.
    {column}_colors keys of the modality uns get their entry (kind, size, values) and their column its
    category count, as the global ones (schema_multiome.md: colors of a modality obs column)."""
    out: dict[str, Any] = {"encoding_type": decode_attr(mod.attrs.get("encoding-type"))}
    obs = mod["obs"] if "obs" in mod and is_group(mod["obs"]) else None
    index = resolve_var_index_series(obs) if obs is not None else None
    out["n_obs"] = len(index) if index is not None else None
    out["obs_index_matches"] = index is not None and global_index is not None and index == global_index
    out["obs_column_names"] = dataframe_stored_column_names(obs) if obs is not None else []
    uns = mod["uns"] if "uns" in mod and is_group(mod["uns"]) else None
    out["uns_keys"] = list_group_columns(uns) if uns is not None else []
    out["uns"] = read_uns_scalars(uns) if uns is not None else {}
    color_keys = [key for key in out["uns_keys"] if key.endswith(COLORS_SUFFIX) and len(key) > len(COLORS_SUFFIX)]
    entries = describe_uns_entries(uns) if uns is not None and color_keys else {}
    out["uns_entries"] = {key: entries[key] for key in color_keys if key in entries}
    color_series: dict[str, ObsColumn] = {}
    if obs is not None:
        for key in color_keys:
            column = key[: -len(COLORS_SUFFIX)]
            if column in obs and not is_group(obs[column]):
                series = read_obs_column(obs[column])
                if series is not None:
                    color_series[column] = series
    out["obs_category_counts"] = build_obs_category_counts(obs, color_series, color_keys)
    out["obsm"] = read_obsm_metas(mod["obsm"]) if "obsm" in mod and is_group(mod["obsm"]) else {}
    out["matrix"] = read_matrix_dims_h5ad(mod)
    if with_var:
        var = mod["var"] if "var" in mod and is_group(mod["var"]) else None
        var_cols = dataframe_stored_column_names(var) if var is not None else []
        index_series = resolve_var_index_series(var) if var is not None else None
        var_doc: dict[str, Any] = {"column_names": var_cols,
                                   "columns": build_var_columns(read_var_series(var, var_cols), var_cols, var)}
        if index_series:
            var_doc["index"] = var_column(index_series)
        out["var"] = var_doc
        out["raw"] = describe_raw(mod, index_series, var_doc["columns"])
        out["matrices"] = summarize_matrices(mod, {}, index_length(obs), lambda: index)
    for name in ("obsp", "varm", "varp"):
        if name in mod:
            out[name] = describe_pairwise_entries(mod[name])
    return out


def parse_h5mu(file_path: Path) -> dict[str, Any]:
    with h5py.File(file_path, "r") as f:
        mods = f["mod"] if "mod" in f and is_group(f["mod"]) else {}
        names = sorted(mods.keys()) if mods else []
        rna = mods["rna"] if "rna" in names and is_group(mods["rna"]) else {}
        parsed = parse_anndata(f, data_root=rna)
        global_index = resolve_var_index_series(f["obs"]) if "obs" in f and is_group(f["obs"]) else None
        multiome: dict[str, Any] = {
            "modalities": names,
            "n_obs": len(global_index) if global_index is not None else None,
            "modality": {
                name: describe_modality(mods[name], global_index, with_var=name == MULTIOME_VAR_MODALITY)
                for name in names if is_group(mods[name])
            },
        }
        # MuData stores a boolean mask per modality in the global obsm (obsm['rna'], obsm['atac']): part of the
        # MuData format, not an embedding.
        obsm = parsed.get("obsm") or {}
        masks = [key for key in names if key in obsm and obsm[key].get("dtype") == "bool" and len(obsm[key]["shape"]) == 1]
        if masks:
            multiome["obsm_modality_masks"] = masks
            parsed["obsm"] = {k: v for k, v in obsm.items() if k not in masks} or None
            inventory_obsm = parsed["file_inventory"]["obsm"]
            inventory_obsm["keys"] = [k for k in inventory_obsm["keys"] if k not in masks]
        parsed["file_inventory"]["structure"]["groups_present"] = top_level_groups(f, ["obs", "uns", "obsm", "mod"])
        container = {"type": "h5mu", "root_encoding_type": decode_attr(f.attrs.get("encoding-type")),
                     # MuData writes each modality with anndata: the version of mod['rna'].
                     "anndata_version": anndata_version(rna.attrs, None) if is_group(rna) else None}
    return {"source_url": str(file_path.resolve()), "format": "h5ad", "container": container, **parsed,
            "multiome": multiome}


# AnnData-Zarr (schema_spatial.md "File formats"): a directory with the .zarr extension, or an uncompressed
# ZIP archive (ZIP_STORED) with the .zarr.zip extension whose root is the root of the store; Zarr format 2 or 3.
ZARR_DIR_SUFFIX = ".zarr"
ZARR_ZIP_SUFFIX = ".zarr.zip"
ZARR_V2_ROOT_FILES = (".zgroup", ".zattrs", ".zmetadata")
ZARR_V3_ROOT_FILE = "zarr.json"
# A SpatialData store holds its elements in these groups (its AnnData tables under "tables").
SPATIALDATA_ELEMENT_GROUPS = ("images", "labels", "points", "shapes", "tables")


def zarr_packaging(file_path: Path) -> str | None:
    name = file_path.name.lower()
    if name.endswith(ZARR_ZIP_SUFFIX):
        return "zip"
    if name.endswith(ZARR_DIR_SUFFIX):
        return "directory"
    return None


def zarr_store_layout(file_path: Path, packaging: str) -> dict[str, Any]:
    """Zarr format version, consolidated metadata and, for a ZIP archive, its compression and root, read
    from the store's file names (before zarr opens it)."""
    import zipfile  # noqa: PLC0415

    info: dict[str, Any] = {"type": "zarr", "packaging": packaging}
    if packaging == "zip":
        with zipfile.ZipFile(file_path) as archive:
            entries = archive.infolist()
            names = {entry.filename for entry in entries}
            info["zip"] = {
                "n_entries": len(entries),
                "n_compressed_entries": sum(1 for e in entries if e.compress_type != zipfile.ZIP_STORED and not e.is_dir()),
                "root_is_store": bool(names & set(ZARR_V2_ROOT_FILES + (ZARR_V3_ROOT_FILE,))),
            }
            v3_root = archive.read(ZARR_V3_ROOT_FILE) if ZARR_V3_ROOT_FILE in names else None
    else:
        names = {child.name for child in file_path.iterdir()} if file_path.is_dir() else set()
        v3_root = (file_path / ZARR_V3_ROOT_FILE).read_bytes() if ZARR_V3_ROOT_FILE in names else None
    if v3_root is not None:
        info["zarr_format"] = 3
        try:
            info["consolidated"] = json.loads(v3_root).get("consolidated_metadata") is not None
        except ValueError:
            info["consolidated"] = False
    elif ".zgroup" in names:
        info["zarr_format"] = 2
        info["consolidated"] = ".zmetadata" in names
    else:
        info["zarr_format"] = None
        info["consolidated"] = False
    return info


def open_zarr_root(file_path: Path, info: dict[str, Any]) -> tuple[Any, Any]:
    """Root group of the store (read-only) and the ZIP store to close, or None."""
    zarr = zarr_module()
    major = int(str(zarr.__version__).split(".")[0])
    if info.get("zarr_format") == 3 and major < 3:
        raise RuntimeError(
            f"Zarr format 3 store: reading it needs zarr-python 3 or later (installed: zarr {zarr.__version__}). "
            "Submit the dataset as a Zarr format 2 store or as an .h5ad file until then"
        )
    if info.get("zarr_format") is None:
        raise RuntimeError(f"Not a Zarr store: no .zgroup or zarr.json at the root of {file_path.name}")
    store = zarr.storage.ZipStore(str(file_path), mode="r") if info["packaging"] == "zip" else str(file_path)
    try:
        if info.get("consolidated"):
            root = zarr.open_consolidated(store, mode="r")
        else:
            root = zarr.open_group(store, mode="r")
    except Exception:
        if info["packaging"] == "zip":
            store.close()
        raise
    return root, (store if info["packaging"] == "zip" else None)


def parse_zarr(file_path: Path) -> dict[str, Any]:
    packaging = zarr_packaging(file_path)
    info = zarr_store_layout(file_path, packaging)
    if info["packaging"] == "zip" and not info["zip"]["root_is_store"]:
        # The archive holds the store in a sub-folder: report it rather than read a wrong root.
        info["root_encoding_type"] = None
        info["spatialdata"] = False
        return {"source_url": str(file_path.resolve()), "format": "h5ad", "container": info,
                **parse_anndata({})}
    root, zip_store = open_zarr_root(file_path, info)
    try:
        root_attrs = root.attrs
        encoding = decode_attr(root_attrs.get("encoding-type"))
        info["root_encoding_type"] = str(encoding) if encoding is not None else None
        info["anndata_version"] = anndata_version(root_attrs, None)
        info["spatialdata"] = "spatialdata_attrs" in root_attrs or (
            encoding != "anndata" and any(name in root for name in SPATIALDATA_ELEMENT_GROUPS)
        )
        parsed = parse_anndata(root)
    finally:
        if zip_store is not None:
            zip_store.close()
    return {"source_url": str(file_path.resolve()), "format": "h5ad", "container": info, **parsed}


def parse_loom(file_path: Path) -> dict[str, Any]:
    with h5py.File(file_path, "r") as f:
        col_attrs = sorted(f["col_attrs"].keys()) if "col_attrs" in f else []
        row_attrs = sorted(f["row_attrs"].keys()) if "row_attrs" in f else []
        global_attrs = sorted(f["attrs"].keys()) if "attrs" in f else []

        n_obs = None
        n_vars = None
        if "matrix" in f:
            sh = f["/matrix"].shape
            if len(sh) >= 2:
                n_vars = int(sh[0])
                n_obs = int(sh[1])

        col_group = f["col_attrs"] if "col_attrs" in f and is_group(f["col_attrs"]) else None
        global_names = sorted(f["attrs"].keys()) if "attrs" in f and is_group(f["attrs"]) else []
        # Only the col_attrs the checks use, each checked against the number of cells first (A4).
        obs_series, length_mismatches = read_obs_series(col_group, obs_columns_to_read(col_attrs, global_names), n_obs)
        mapping = read_loom_mapping(f)
        index_key = str((mapping or {}).get("obs_index_key") or "CellID")
        obs_index = None
        if col_group is not None and index_key in col_group:
            length = column_length(col_group[index_key])
            if n_obs is None or length == n_obs:
                obs_index = read_obs_column(col_group[index_key])

        paired_obs = build_paired_obs(obs_series, col_attrs)
        obs_columns = build_obs_columns(obs_series, col_attrs, None, obs_index)
        obs_combinations = build_obs_combinations(obs_series, col_attrs)

        uns: dict[str, Any] = {}
        uns_scalars: dict[str, Any] = {}
        if "attrs" in f:
            for key in global_attrs:
                val = read_dataset_scalar(f["attrs"], key)
                if val is not None:
                    uns[key] = uns_scalar(val)
                    uns_scalars[key] = val

        paired_uns = build_paired_uns(uns_scalars)
        facet_pairs = build_facet_pairs(obs_series, col_attrs, uns_scalars, paired_uns)
        uns_entries = describe_uns_entries(f["attrs"]) if "attrs" in f else {}
        obs_category_counts = build_obs_category_counts(
            f["col_attrs"] if "col_attrs" in f else None, obs_series, global_attrs
        )

        groups_present = top_level_groups(f, ["matrix", "col_attrs", "row_attrs", "attrs"])
        anndata_mapping_present = "attrs" in f and "anndata_mapping" in f["attrs"]

        col_embeddings: dict[str, Any] = {}
        spatial_emb = read_col_embedding_meta(f, "/col_attrs/spatial")
        if spatial_emb:
            col_embeddings["/col_attrs/spatial"] = spatial_emb

        extensions: dict[str, Any] = {}
        spatial_ext = build_nested_extension(f, "attrs/spatial", include_groups=True)
        if spatial_ext:
            extensions["spatial"] = spatial_ext
            segmentation = summarize_segmentations(f, "attrs/spatial")
            if segmentation:
                spatial_ext["segmentation"] = segmentation
        segment_ids = summarize_segment_ids(f, "attrs/spatial", obs_series)
        perturb_ext = build_nested_extension(f, "attrs/genetic_perturbations")
        if perturb_ext:
            extensions["genetic_perturbations"] = perturb_ext

        row_group = f["row_attrs"] if "row_attrs" in f and is_group(f["row_attrs"]) else None
        var_columns = build_var_columns(read_var_series(row_group, row_attrs), row_attrs)

        var_index = None
        if "row_attrs" in f:
            for idx_key in ("Accession", "index", "_index"):
                if idx_key not in f["row_attrs"]:
                    continue
                series = read_string_series(f["row_attrs"], idx_key)
                if series:
                    var_index = var_column([str(v) if v is not None else "" for v in series])
                    break

        var_doc: dict[str, Any] = {"columns": var_columns}
        if var_index is not None:
            var_doc["index"] = var_index
        matrices = summarize_loom_matrices(f, obs_series, obs_index)

        return {
            "source_url": str(file_path.resolve()),
            "format": "loom",
            "file_inventory": {
                "matrix": {"n_obs": n_obs, "n_vars": n_vars},
                "structure": {
                    "groups_present": groups_present,
                    "anndata_mapping_present": bool(anndata_mapping_present),
                },
                "obs": {"column_names": col_attrs, **({"category_counts": obs_category_counts} if obs_category_counts else {}),
                        **({"length_mismatches": length_mismatches} if length_mismatches else {})},
                "var": {"column_names": row_attrs},
                "uns": {"top_level_keys": global_attrs, "entries": uns_entries},
                "obsm": {"keys": []},
            },
            "uns": uns,
            "paired_fields": {"obs": paired_obs, "uns": paired_uns},
            "facet_pairs": facet_pairs,
            "obs": {
                "columns": obs_columns,
                "combinations": obs_combinations,
                **({"index": summarize_obs_index(obs_index)} if obs_index is not None else {}),
                **({"segment_ids": segment_ids} if segment_ids else {}),
            },
            "var": var_doc,
            "extensions": extensions or None,
            "obsm": None,
            "col_embeddings": col_embeddings or None,
            "matrices": matrices,
        }


# Input guard: an uploaded file is untrusted and is checked before it is read.
# - HDF5 (.h5ad, .h5mu, .loom): an external link, a dataset stored in an external raw file or a virtual dataset
#   makes a read return the content of another file of the server (any file the container can read). The file is
#   refused when any link of it is an external link, a soft link that does not resolve inside the file, or a
#   dataset with external storage or virtual (its mapping can name any file).
# - AnnData-Zarr: zarr-python decodes chunks with the codecs the metadata names, and numcodecs has codecs that
#   unpickle (pickle) or are not needed for AnnData. Every .zarray, .zmetadata and zarr.json of the store is read
#   first (no zarr needed) and a codec outside ZARR_ALLOWED_CODECS refuses the file. A directory store must not
#   contain symbolic links.
# - .h5ad written by anndata < 0.8 (compound obs/var, or categories in obs/__categories) is not refused: the readers
#   below would misread its categorical columns, so it is read through legacy_anndata_view (obs, var and raw.var
#   rewritten by the anndata package, the rest linked to the file), and the extract records the layout
#   (container.legacy_anndata_layout) for the warning of the h5ad.file_format check.
# scfair_fragments_check.py applies the same guard to the dataset it reads.


class RefusedFileError(Exception):
    """The file is refused before being read; the message says why and is shown to the user (main_safe)."""


REFUSED_MARKER = "SCFAIR_REFUSED: "
ERROR_MARKER = "SCFAIR_ERROR: "
EXIT_REFUSED = 3
EXIT_MEMORY = 4
MAX_HDF5_LINKS = 1_000_000
MAX_REPORTED_ITEMS = 5
# numcodecs ids (Zarr format 2 compressor and filters; "numcodecs.<id>" in Zarr format 3) and Zarr format 3 codec
# names that only decompress, checksum or reinterpret bytes. Object codecs that unpickle (pickle) or decode
# arbitrary objects (json2, msgpack2) are left out: AnnData writes strings with vlen-utf8.
ZARR_NUMCODECS_ALLOWED = frozenset({
    "blosc", "zstd", "gzip", "zlib", "lz4", "bz2", "lzma",
    "delta", "fixedscaleoffset", "quantize", "packbits", "astype", "shuffle", "bitround", "categorize",
    "vlen-utf8", "vlen-bytes", "vlen-array",
    "crc32", "crc32c", "adler32", "fletcher32", "jenkins_lookup3",
})
ZARR_ALLOWED_CODECS = ZARR_NUMCODECS_ALLOWED | {f"numcodecs.{name}" for name in ZARR_NUMCODECS_ALLOWED} | {
    "bytes", "endian", "transpose", "sharding_indexed",
}
ZARR_METADATA_FILES = (".zarray", ".zmetadata", "zarr.json", ".zgroup", ".zattrs")
MAX_ZARR_METADATA_BYTES = 64 << 20


def hdf5_unsafe_links(f: h5py.File) -> list[str]:
    """Paths of the links that can make a read leave the file, with the reason (empty when the file is safe)."""
    externals: list[str] = []
    soft: list[str] = []
    datasets: list[str] = []
    root = f["/"]
    seen_groups = {root.id}
    stack: list[tuple[str, h5py.Group]] = [("", root)]
    n_links = 0
    while stack:
        prefix, group = stack.pop()
        for key in group.keys():
            n_links += 1
            if n_links > MAX_HDF5_LINKS:
                raise RefusedFileError(f"the file has more than {MAX_HDF5_LINKS:,} HDF5 links")
            path = f"{prefix}/{key}"
            link = group.get(key, getlink=True)
            if isinstance(link, h5py.ExternalLink):
                externals.append(f"{path} (HDF5 external link)")
            elif isinstance(link, h5py.SoftLink):
                soft.append(path)
            else:
                node = group.get(key)
                if isinstance(node, h5py.Group):
                    if node.id not in seen_groups:
                        seen_groups.add(node.id)
                        stack.append((path, node))
                elif isinstance(node, h5py.Dataset):
                    if node.is_virtual:
                        datasets.append(f"{path} (virtual dataset)")
                    elif node.external:
                        datasets.append(f"{path} (dataset stored in an external file)")
    if externals or datasets:
        # Soft links are resolved only once no link leads to another file.
        return externals + datasets
    problems = []
    for path in soft:
        node = f.get(path)
        if node is not None and node.id.fileno != f.id.fileno:
            problems.append(f"{path} (soft link to another file)")
    return problems


def check_hdf5_input(file_path: Path) -> None:
    try:
        f = h5py.File(file_path, "r")
    except OSError:
        return  # not HDF5: the reader reports it
    with f:
        problems = hdf5_unsafe_links(f)
        if problems:
            shown = "; ".join(problems[:MAX_REPORTED_ITEMS])
            more = f" and {len(problems) - MAX_REPORTED_ITEMS} more" if len(problems) > MAX_REPORTED_ITEMS else ""
            raise RefusedFileError(
                f"the file reads data outside itself: {shown}{more}. The check reads only self-contained files: "
                "write the file again without external links, external storage or virtual datasets"
            )


def legacy_anndata_layout(f: h5py.File) -> str | None:
    """Why the .h5ad has a layout written by anndata < 0.8, or None."""
    for name in ("obs", "var"):
        node = f.get(name)
        if isinstance(node, h5py.Dataset) and node.dtype.names:
            return f"{name} is an HDF5 compound dataset, the layout of anndata < 0.7"
    for name in ("obs", "var", "raw/var"):
        node = f.get(name)
        if isinstance(node, h5py.Group) and "__categories" in node:
            return f"{name} keeps its categories in {name}/__categories, the layout of anndata 0.7"
    return None


# container.anndata_version: the anndata version the on-disk layout shows. anndata >= 0.8 writes the AnnData
# specification v0.1.0, with the attribute encoding-type "anndata" on the root group (on each modality in a .h5mu);
# 0.7 kept categories in obs/__categories, < 0.7 wrote obs/var as compound datasets. None: the layout does not
# show it (no root encoding-type and no older layout, e.g. a 0.7 file without categorical columns, or another writer).
ANNDATA_VERSION_CURRENT = ">=0.8"


def anndata_version(root_attrs: Any, legacy: str | None) -> str | None:
    if legacy:
        return "<0.7" if "anndata < 0.7" in legacy else "0.7"
    return ANNDATA_VERSION_CURRENT if decode_attr(root_attrs.get("encoding-type")) == "anndata" else None


# anndata < 0.7 kept raw at the top level ("raw.X", "raw.var", "raw.varm", "raw.cat"): the view has a raw group.
LEGACY_RAW_KEYS = ("raw.X", "raw.var", "raw.varm", "raw.cat")
# Groups whose members are matrices: an anndata < 0.7 sparse member (h5sparse_format) is wrapped one by one.
MATRIX_CONTAINERS = ("layers", "obsm", "varm", "obsp", "varp")


def link_legacy_node(out: h5py.Group, name: str, node: Any, source: str, path: str) -> None:
    """out[name] reads source:path. A sparse matrix in the anndata < 0.7 encoding (attributes h5sparse_format and
    h5sparse_shape) becomes a csr_matrix / csc_matrix group whose data, indices and indptr link to the file; a group
    of matrices holding one is rebuilt member by member; anything else is one external link."""
    if isinstance(node, h5py.Group) and "h5sparse_format" in node.attrs:
        group = out.create_group(name)
        group.attrs["encoding-type"] = f"{decode_attr(node.attrs['h5sparse_format'])}_matrix"
        group.attrs["encoding-version"] = "0.1.0"
        group.attrs["shape"] = np.asarray(node.attrs.get("h5sparse_shape", node.attrs.get("shape")))
        for key in node.keys():
            group[key] = h5py.ExternalLink(source, f"{path}/{key}")
        return
    if isinstance(node, h5py.Group) and name.rsplit("/", 1)[-1] in MATRIX_CONTAINERS and \
            any(isinstance(child, h5py.Group) and "h5sparse_format" in child.attrs for child in node.values()):
        group = out.create_group(name)
        for key, value in node.attrs.items():
            group.attrs[key] = value
        for key, child in node.items():
            link_legacy_node(group, key, child, source, f"{path}/{key}")
        return
    out[name] = h5py.ExternalLink(source, path)


def plain_strings(frame: Any) -> Any:
    """The dataframe with its string index and string columns as object arrays: pandas reads them as its string
    dtype, which anndata writes only with allow_write_nullable_strings, in an encoding the readers here do not read."""
    import pandas as pd  # noqa: PLC0415

    if not isinstance(frame, pd.DataFrame):
        return frame
    frame = frame.copy()
    if pd.api.types.is_string_dtype(frame.index.dtype):
        frame.index = pd.Index(frame.index.astype(object), name=frame.index.name)
    for column in frame.columns:
        series = frame[column]
        if isinstance(series.dtype, pd.CategoricalDtype):
            if pd.api.types.is_string_dtype(series.cat.categories.dtype):
                frame[column] = series.cat.set_categories(series.cat.categories.astype(object))
        elif pd.api.types.is_string_dtype(series.dtype) and series.dtype != object:
            frame[column] = series.astype(object)
    return frame


@contextlib.contextmanager
def legacy_anndata_view(file_path: Path) -> Any:
    """A temporary .h5ad that reads as the file written by anndata >= 0.8: obs, var and raw.var read by the anndata
    package (which still reads the anndata 0.7 and < 0.7 layouts) and written again; anndata < 0.7 also gets uns
    (without the <column>_categories entries), obsm and varm written again. Every other element is an external
    link to the file, so no matrix is copied. The input guard has run on the file itself."""
    import tempfile  # noqa: PLC0415

    import anndata  # noqa: PLC0415

    write_elem = anndata.io.write_elem if hasattr(anndata, "io") and hasattr(anndata.io, "write_elem") \
        else anndata.experimental.write_elem
    read_elem = anndata.io.read_elem if hasattr(anndata, "io") and hasattr(anndata.io, "read_elem") \
        else anndata.experimental.read_elem
    source = str(file_path.resolve())
    with tempfile.TemporaryDirectory(prefix="scfair_legacy_") as tmp:
        view = Path(tmp) / "legacy_view.h5ad"
        with h5py.File(source, "r") as f, h5py.File(view, "w") as out:
            compound = isinstance(f.get("obs"), h5py.Dataset)
            written: dict[str, Any] = {}
            if compound:
                # The < 0.7 layout is only read whole: X stays on disk (backed), the dataframes and uns are read.
                adata = anndata.read_h5ad(source, backed="r")
                written = {"obs": adata.obs, "var": adata.var, "uns": dict(adata.uns)}
                for key in ("obsm", "varm"):
                    if isinstance(f.get(key), h5py.Dataset):
                        written[key] = dict(getattr(adata, key))
                raw_var = adata.raw.var if adata.raw is not None else None
                adata.file.close()
            else:
                written = {name: read_elem(f[name]) for name in ("obs", "var") if name in f}
                raw_var = read_elem(f["raw/var"]) if isinstance(f.get("raw"), h5py.Group) and "var" in f["raw"] else None
            for key, value in f.attrs.items():
                out.attrs[key] = value
            if "encoding-type" not in out.attrs:
                out.attrs["encoding-type"] = "anndata"
                out.attrs["encoding-version"] = "0.1.0"
            for key, node in f.items():
                if key in written or key in LEGACY_RAW_KEYS or key == "raw":
                    continue
                link_legacy_node(out, key, node, source, f"/{key}")
            for key, value in written.items():
                write_elem(out, key, plain_strings(value))
            raw_x = f.get("raw/X") if isinstance(f.get("raw"), h5py.Group) else f.get("raw.X")
            if raw_x is not None:
                raw = out.create_group("raw")
                if isinstance(f.get("raw"), h5py.Group):
                    for key, value in f["raw"].attrs.items():
                        raw.attrs[key] = value
                    members = {key: f"/raw/{key}" for key in f["raw"].keys() if key != "var"}
                else:
                    raw.attrs["encoding-type"] = "raw"
                    raw.attrs["encoding-version"] = "0.1.0"
                    members = {key.split(".", 1)[1]: f"/{key}" for key in ("raw.X", "raw.varm") if key in f}
                for key, path in members.items():
                    link_legacy_node(raw, key, f[path], source, path)
                if raw_var is not None:
                    write_elem(raw, "var", plain_strings(raw_var))
        yield view


def zarr_codec_names(meta: Any) -> list[str]:
    """Codec ids named by one Zarr metadata document (a .zarray, a zarr.json, or a consolidated metadata entry)."""
    names: list[str] = []
    if not isinstance(meta, dict):
        return names

    def add(codec: Any) -> None:
        if codec is None:
            return
        if isinstance(codec, str):
            names.append(codec)
            return
        if not isinstance(codec, dict):
            names.append(repr(codec)[:40])
            return
        name = codec.get("id", codec.get("name"))
        names.append(str(name))
        config = codec.get("configuration")
        if isinstance(config, dict):  # sharding_indexed: inner chunk codecs and index codecs
            for key in ("codecs", "index_codecs"):
                for inner in config.get(key) or []:
                    add(inner)

    add(meta.get("compressor"))
    for codec in meta.get("filters") or []:
        add(codec)
    for codec in meta.get("codecs") or []:
        add(codec)
    if meta.get("storage_transformers"):
        names.append("storage_transformers")
    for key in ("metadata",):  # .zmetadata: {"metadata": {"a/.zarray": {...}}}
        nested = meta.get(key)
        if isinstance(nested, dict):
            for value in nested.values():
                names.extend(zarr_codec_names(value))
    consolidated = meta.get("consolidated_metadata")  # Zarr format 3 root zarr.json
    if isinstance(consolidated, dict) and isinstance(consolidated.get("metadata"), dict):
        for value in consolidated["metadata"].values():
            names.extend(zarr_codec_names(value))
    return names


def zarr_metadata_documents(file_path: Path) -> list[tuple[str, bytes]]:
    """(name, content) of every Zarr metadata file of a .zarr.zip archive or a .zarr directory."""
    docs: list[tuple[str, bytes]] = []
    if zarr_packaging(file_path) == "zip":
        import zipfile  # noqa: PLC0415

        with zipfile.ZipFile(file_path) as archive:
            for entry in archive.infolist():
                if entry.is_dir() or entry.filename.rsplit("/", 1)[-1] not in ZARR_METADATA_FILES:
                    continue
                if entry.file_size > MAX_ZARR_METADATA_BYTES:
                    raise RefusedFileError(f"the Zarr metadata file {entry.filename} is larger than 64 MB")
                docs.append((entry.filename, archive.read(entry)))
        return docs
    import os  # noqa: PLC0415

    root = str(file_path)
    for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
        for name in dirnames + filenames:
            if os.path.islink(os.path.join(dirpath, name)):
                rel = os.path.relpath(os.path.join(dirpath, name), root)
                raise RefusedFileError(f"the Zarr store contains a symbolic link ({rel})")
        for name in filenames:
            if name in ZARR_METADATA_FILES:
                path = Path(dirpath) / name
                if path.stat().st_size > MAX_ZARR_METADATA_BYTES:
                    raise RefusedFileError(f"the Zarr metadata file {path.relative_to(root)} is larger than 64 MB")
                docs.append((str(path.relative_to(root)), path.read_bytes()))
    return docs


def check_zarr_input(file_path: Path) -> None:
    refused: dict[str, str] = {}
    for name, content in zarr_metadata_documents(file_path):
        if name.rsplit("/", 1)[-1] in (".zgroup", ".zattrs"):
            continue  # no codecs
        try:
            meta = json.loads(content)
        except ValueError:
            raise RefusedFileError(f"the Zarr metadata file {name} is not valid JSON") from None
        for codec in zarr_codec_names(meta):
            if codec not in ZARR_ALLOWED_CODECS:
                refused.setdefault(codec[:60], name)
    if refused:
        shown = ", ".join(f"{codec!r} (in {name})" for codec, name in list(refused.items())[:MAX_REPORTED_ITEMS])
        raise RefusedFileError(
            f"the Zarr store uses codecs the check does not decode: {shown}. Allowed: compressors "
            "blosc, zstd, gzip, zlib, lz4, bz2, lzma, the Zarr format 3 bytes, transpose, crc32c and sharding codecs, "
            "vlen-utf8 and vlen-bytes for strings, and the numeric numcodecs filters"
        )


def check_input_file(file_path: Path) -> None:
    """Raise RefusedFileError when the file must not be read (see the comment above RefusedFileError)."""
    if zarr_packaging(file_path):
        check_zarr_input(file_path)
    elif file_path.is_file():
        check_hdf5_input(file_path)


def scrub_paths(text: str, file_path: Path | None = None) -> str:
    """The text without server paths: the input path becomes its file name, other paths under a server root
    (/data, /srv, /tmp, ...) '<path>'. Paths inside the file (/obs/donor_id) are kept."""
    import re  # noqa: PLC0415

    if file_path is not None:
        for variant in {str(file_path), str(file_path.resolve())}:
            text = text.replace(variant, file_path.name)
    roots = "data|srv|home|tmp|opt|usr|etc|var|root|mnt|proc|run|scratch"
    return re.sub(rf"(?<![\w.:/])/(?:{roots})(?:/[\w.+-]*)+", "<path>", text)


def main_safe() -> int:
    """main() with the failures reported for the caller (ScfairMinimalExtractService): a refused file prints
    REFUSED_MARKER and its reason (exit 3), a memory error ERROR_MARKER (exit 4), any other error its traceback
    then ERROR_MARKER and the error without server paths (exit 1)."""
    input_path = Path(sys.argv[1]) if len(sys.argv) > 1 and not sys.argv[1].startswith("-") else None
    try:
        return main()
    except RefusedFileError as exc:
        print(f"{REFUSED_MARKER}{scrub_paths(str(exc), input_path)}", file=sys.stderr)
        return EXIT_REFUSED
    except MemoryError:
        print(f"{ERROR_MARKER}the file needs more memory than the check allows", file=sys.stderr)
        return EXIT_MEMORY
    except Exception as exc:  # noqa: BLE001 (reported to the caller)
        import traceback  # noqa: PLC0415

        traceback.print_exc()
        message = scrub_paths(str(exc), input_path).strip().splitlines()
        print(f"{ERROR_MARKER}{type(exc).__name__}: {(message[0] if message else '')[:300]}", file=sys.stderr)
        return 1


def parse_file(file_path: Path) -> dict[str, Any]:
    check_input_file(file_path)
    ext = file_path.suffix.lower()
    if ext == ".h5ad":
        parsed = parse_h5ad(file_path)
    elif ext == ".loom":
        parsed = parse_loom(file_path)
    elif ext == ".h5mu":
        parsed = parse_h5mu(file_path)
    elif zarr_packaging(file_path):
        parsed = parse_zarr(file_path)
    else:
        raise ValueError(f"Unsupported extension: {ext} (expected .h5ad, .h5mu, .zarr, .zarr.zip or .loom)")
    return assemble_extract(parsed)


def run_input_guard_self_tests(tmp: Path, assert_true: Any) -> None:
    """check_input_file: HDF5 links and storage that read other files, Zarr codecs; pre-0.8 AnnData layouts read."""
    import contextlib  # noqa: PLC0415
    import io  # noqa: PLC0415
    import zipfile  # noqa: PLC0415

    def refusal(path: Path) -> str | None:
        try:
            check_input_file(path)
        except RefusedFileError as exc:
            return str(exc)
        return None

    secret = tmp / "secret.txt"
    secret.write_bytes(b"SECRET-CONTENT-" * 10)
    other = tmp / "other_user.h5ad"
    with h5py.File(other, "w") as h:
        h.create_dataset("obs/donor_id", data=np.array(["PRIVATE_DONOR"], dtype=object), dtype=h5py.string_dtype())

    def h5_strings(group: Any, key: str, values: Any) -> None:
        group.create_dataset(key, data=np.array(values, dtype=object), dtype=h5py.string_dtype())

    def anndata_file(name: str, edit: Any = None) -> Path:
        path = tmp / name
        with h5py.File(path, "w") as h:
            write_test_anndata(h, h5_strings)
            if edit:
                edit(h)
        return path

    clean = anndata_file("guard_clean.h5ad")
    assert_true(refusal(clean) is None, "guard: a plain .h5ad is read")
    assert_true(parse_file(clean)["format"] == "h5ad", "guard: a plain .h5ad is parsed")

    def external_storage(h: Any) -> None:
        h.create_dataset("uns/stolen", shape=(1,), dtype="S64", external=[(str(secret), 0, 64)])

    path = anndata_file("guard_external_storage.h5ad", external_storage)
    message = refusal(path)
    assert_true(message is not None and "/uns/stolen (dataset stored in an external file)" in message,
                f"guard: external storage refused (got {message!r})")
    try:
        parse_file(path)
        assert_true(False, "guard: parse_file refuses external storage")
    except RefusedFileError:
        pass

    def external_link(h: Any) -> None:
        h["uns/citation_link"] = h5py.ExternalLink(str(other), "/obs/donor_id")
        h["uns/via_soft"] = h5py.SoftLink("/uns/citation_link")

    message = refusal(anndata_file("guard_external_link.h5ad", external_link))
    assert_true(message is not None and "/uns/citation_link (HDF5 external link)" in message,
                f"guard: external link refused (got {message!r})")
    assert_true(message is not None and "PRIVATE_DONOR" not in message, "guard: the linked value is not read")

    def virtual(h: Any) -> None:
        layout = h5py.VirtualLayout(shape=(1,), dtype=h5py.string_dtype())
        layout[:] = h5py.VirtualSource(str(other), "obs/donor_id", shape=(1,))
        h.create_virtual_dataset("uns/virtual", layout)

    message = refusal(anndata_file("guard_virtual.h5ad", virtual))
    assert_true(message is not None and "(virtual dataset)" in message, f"guard: virtual dataset refused (got {message!r})")

    def harmless_links(h: Any) -> None:
        h["uns/title_alias"] = h5py.SoftLink("/uns/title")
        h["uns/dangling"] = h5py.SoftLink("/no/such/node")
        h["uns/loop"] = h["uns"]  # hard link to its own group: the walk must end
    assert_true(refusal(anndata_file("guard_soft.h5ad", harmless_links)) is None,
                "guard: soft links inside the file and hard-link loops are accepted")

    # Files written by anndata < 0.8 are read (legacy_anndata_view), not refused, and the extract names the layout.
    string = h5py.string_dtype()
    legacy = tmp / "guard_legacy_07.h5ad"
    with h5py.File(legacy, "w") as h:
        for name, index, column, codes, categories in (
                ("obs", ["c0", "c1", "c2"], "donor_id", [0, 1, 1], ["d1", "d2"]),
                ("var", ["ENSG00000000001", "ENSG00000000002"], "feature_biotype", [0, 0], ["gene"])):
            frame = h.create_group(name)
            frame.attrs.update({"encoding-type": "dataframe", "encoding-version": "0.1.0", "_index": "_index",
                                "column-order": np.array([column], dtype=object)})
            frame.create_dataset("_index", data=np.array(index, dtype=object), dtype=string)
            cats = frame.create_group("__categories").create_dataset(
                column, data=np.array(categories, dtype=object), dtype=string)
            frame.create_dataset(column, data=np.array(codes, dtype="i1")).attrs["categories"] = cats.ref
        h.create_dataset("X", data=np.array([[1, 0], [0, 2], [3, 0]], dtype="f4"))
    assert_true(refusal(legacy) is None, "guard: the anndata 0.7 layout is not refused")
    extract = parse_file(legacy)
    assert_true("anndata 0.7" in str(extract["container"].get("legacy_anndata_layout")),
                f"legacy: the extract names the anndata 0.7 layout (got {extract['container']!r})")
    donors = extract.get("obs", {}).get("columns", {}).get("donor_id", {})
    assert_true(donors.get("distinct_values") == ["d1", "d2"] and str(donors.get("dtype")).startswith("categorical"),
                f"legacy: anndata 0.7 categories read as values, not codes (got {donors!r})")
    biotypes = extract.get("var", {}).get("columns", {}).get("feature_biotype", {}).get("per_feature_values")
    assert_true(biotypes == ["gene", "gene"], f"legacy: anndata 0.7 var categories read (got {biotypes!r})")

    compound = tmp / "guard_compound.h5ad"
    with h5py.File(compound, "w") as h:
        h.create_dataset("obs", data=np.array([("c0", 1), ("c1", 0)], dtype=[("index", string), ("donor_id", "i1")]))
        h.create_dataset("var", data=np.array([("ENSG00000000001",)], dtype=[("index", string)]))
        h.create_dataset("uns/donor_id_categories", data=np.array(["d1", "d2"], dtype=object), dtype=string)
        sparse = h.create_group("X")  # anndata < 0.7 sparse encoding
        sparse.attrs["h5sparse_format"] = "csr"
        sparse.attrs["h5sparse_shape"] = np.array([2, 1])
        sparse.create_dataset("data", data=np.array([4.0], dtype="f4"))
        sparse.create_dataset("indices", data=np.array([0], dtype="i4"))
        sparse.create_dataset("indptr", data=np.array([0, 1, 1], dtype="i4"))
    assert_true(refusal(compound) is None, "guard: the anndata < 0.7 layout is not refused")
    extract = parse_file(compound)
    assert_true("anndata < 0.7" in str(extract["container"].get("legacy_anndata_layout")),
                f"legacy: the extract names the anndata < 0.7 layout (got {extract['container']!r})")
    donors = extract.get("obs", {}).get("columns", {}).get("donor_id", {}).get("distinct_values")
    assert_true(sorted(donors or []) == ["d1", "d2"], f"legacy: categories taken from uns (got {donors!r})")
    assert_true(extract.get("matrices", {}).get("X", {}).get("encoding") == "csr_matrix",
                f"legacy: the h5sparse X is read as a csr_matrix (got {extract.get('matrices', {}).get('X')!r})")
    assert_true("donor_id_categories" not in (extract.get("file_inventory", {}).get("uns", {}).get("top_level_keys") or []),
                "legacy: uns loses the anndata < 0.7 <column>_categories entries")
    assert_true(extract["container"].get("anndata_version") == "<0.7",
                f"legacy: anndata_version <0.7 (got {extract['container']!r})")
    assert_true(parse_file(legacy)["container"].get("anndata_version") == "0.7", "legacy: anndata_version 0.7")
    current = parse_file(anndata_file("guard_current.h5ad"))
    assert_true("legacy_anndata_layout" not in current["container"],
                "legacy: a file in the current layout has no legacy_anndata_layout")
    assert_true(current["container"].get("anndata_version") == ">=0.8",
                f"legacy: anndata_version >=0.8 with the root encoding-type (got {current['container']!r})")
    unmarked = parse_file(anndata_file("guard_unmarked.h5ad", lambda h: h.attrs.__delitem__("encoding-type")))["container"]
    assert_true("anndata_version" in unmarked and unmarked["anndata_version"] is None,
                f"legacy: anndata_version null without a root encoding-type (got {unmarked!r})")
    assert_true(refusal(tmp / "guard_compound.loom") is None, "guard: a missing file is left to the reader")

    # main_safe: the refusal reaches stderr as one marked line, without the server path.
    stderr = io.StringIO()
    argv = sys.argv
    sys.argv = ["parser", str(anndata_file("guard_main.h5ad", external_storage)), "--output", str(tmp / "out.json")]
    try:
        with contextlib.redirect_stderr(stderr):
            code = main_safe()
    finally:
        sys.argv = argv
    lines = stderr.getvalue().strip().splitlines()
    assert_true(code == EXIT_REFUSED and len(lines) == 1 and lines[0].startswith(REFUSED_MARKER),
                f"guard: main_safe reports a refusal (exit {code}, {lines!r})")
    assert_true(not (tmp / "out.json").exists(), "guard: no extract is written for a refused file")
    assert_true(scrub_paths(f"Unable to open {tmp}/x/y.h5ad, see https://doi.org/10.1/a") ==
                "Unable to open <path>, see https://doi.org/10.1/a", "guard: server paths scrubbed, URLs kept")
    assert_true(scrub_paths("object /obs/donor_id is missing") == "object /obs/donor_id is missing",
                "guard: paths inside the file are kept")

    # Zarr: metadata written by hand into ZIP_STORED archives (no zarr needed).
    def zarr_zip(name: str, entries: dict[str, Any]) -> Path:
        out = tmp / name
        with zipfile.ZipFile(out, "w", zipfile.ZIP_STORED) as archive:
            for entry, content in entries.items():
                archive.writestr(entry, content if isinstance(content, bytes) else json.dumps(content))
        return out

    def v2_array(compressor: Any, filters: Any = None, dtype: str = "<f4") -> dict[str, Any]:
        return {"zarr_format": 2, "shape": [2], "chunks": [2], "dtype": dtype, "compressor": compressor,
                "filters": filters, "fill_value": None, "order": "C"}

    group_v2 = {".zgroup": {"zarr_format": 2}, ".zattrs": {"encoding-type": "anndata"}}
    ok = zarr_zip("guard_ok.zarr.zip", {
        **group_v2,
        "X/.zarray": v2_array({"id": "blosc", "cname": "lz4", "clevel": 5, "shuffle": 1, "blocksize": 0}),
        "X/0": b"\x00" * 8,
        "obs/_index/.zarray": v2_array({"id": "zstd", "level": 3}, [{"id": "vlen-utf8"}], dtype="|O"),
    })
    assert_true(refusal(ok) is None, "guard: blosc, zstd and vlen-utf8 (Zarr 2) are accepted")
    message = refusal(zarr_zip("guard_pickle.zarr.zip", {
        **group_v2, "uns/x/.zarray": v2_array(None, [{"id": "pickle", "protocol": 5}], dtype="|O"),
    }))
    assert_true(message is not None and "'pickle' (in uns/x/.zarray)" in message,
                f"guard: the pickle filter is refused (got {message!r})")
    message = refusal(zarr_zip("guard_consolidated.zarr.zip", {
        **group_v2, ".zmetadata": {"zarr_consolidated_format": 1,
                                   "metadata": {"a/.zarray": v2_array({"id": "msgpack2"}, dtype="|O")}},
    }))
    assert_true(message is not None and "msgpack2" in message, f"guard: consolidated metadata is read (got {message!r})")
    v3_ok = {"zarr_format": 3, "node_type": "array", "shape": [4], "data_type": "float32",
             "chunk_grid": {"name": "regular", "configuration": {"chunk_shape": [4]}},
             "codecs": [{"name": "sharding_indexed", "configuration": {
                 "chunk_shape": [2], "codecs": [{"name": "bytes", "configuration": {"endian": "little"}},
                                                {"name": "zstd", "configuration": {"level": 0}}],
                 "index_codecs": [{"name": "bytes"}, {"name": "crc32c"}]}}]}
    root_v3 = {"zarr_format": 3, "node_type": "group", "attributes": {"encoding-type": "anndata"}}
    assert_true(refusal(zarr_zip("guard_v3.zarr.zip", {"zarr.json": root_v3, "X/zarr.json": v3_ok})) is None,
                "guard: Zarr 3 sharding, bytes, zstd and crc32c are accepted")
    bad_inner = json.loads(json.dumps(v3_ok))
    bad_inner["codecs"][0]["configuration"]["codecs"].append({"name": "numcodecs.pickle"})
    message = refusal(zarr_zip("guard_v3_bad.zarr.zip", {"zarr.json": root_v3, "X/zarr.json": bad_inner}))
    assert_true(message is not None and "numcodecs.pickle" in message,
                f"guard: a codec inside sharding is checked (got {message!r})")
    consolidated_v3 = dict(root_v3, consolidated_metadata={"kind": "inline", "must_understand": False,
                                                           "metadata": {"X": bad_inner}})
    assert_true(refusal(zarr_zip("guard_v3_cons.zarr.zip", {"zarr.json": consolidated_v3})) is not None,
                "guard: Zarr 3 consolidated metadata is checked")
    assert_true(refusal(zarr_zip("guard_badjson.zarr.zip", {**group_v2, "X/.zarray": b"{not json"})) is not None,
                "guard: unreadable Zarr metadata is refused")
    store = tmp / "guard_dir.zarr"
    (store / "X").mkdir(parents=True)
    (store / ".zgroup").write_text(json.dumps({"zarr_format": 2}))
    (store / "X" / ".zarray").write_text(json.dumps(v2_array({"id": "gzip", "level": 1})))
    assert_true(refusal(store) is None, "guard: a .zarr directory with allowed codecs is accepted")
    (store / "X" / "0").symlink_to(secret)
    message = refusal(store)
    assert_true(message is not None and "symbolic link" in message, f"guard: a symlink in a .zarr directory is refused ({message!r})")


def write_test_anndata(root: Any, string_dataset: Any, array_dataset: Any = None) -> None:
    """A small AnnData layout written through h5py or zarr: obs with a categorical and an index, var,
    CSR X, uns scalars and a string list. array_dataset(group, key, value) writes a numeric array or scalar
    (default: group.create_dataset, as h5py and zarr 2 take it)."""
    put = array_dataset or (lambda group, key, value: group.create_dataset(key, data=value))
    root.attrs["encoding-type"] = "anndata"
    root.attrs["encoding-version"] = "0.1.0"
    obs = root.create_group("obs")
    obs.attrs.update({"encoding-type": "dataframe", "_index": "_index", "column-order": ["assay_ontology_term_id", "donor_id"]})
    string_dataset(obs, "_index", ["c1", "c2", "c3"])
    assay = obs.create_group("assay_ontology_term_id")
    assay.attrs["encoding-type"] = "categorical"
    string_dataset(assay, "categories", ["EFO:0920126"])
    put(assay, "codes", np.array([0, 0, 0], dtype=np.int8))
    string_dataset(obs, "donor_id", ["d1", "d1", "d2"])
    var = root.create_group("var")
    var.attrs.update({"encoding-type": "dataframe", "_index": "_index", "column-order": ["feature_is_filtered"]})
    string_dataset(var, "_index", ["ENSG00000000001", "ENSG00000000002"])
    put(var, "feature_is_filtered", np.array([False, False]))
    x = root.create_group("X")
    x.attrs.update({"encoding-type": "csr_matrix", "shape": [3, 2]})
    put(x, "data", np.array([1, 2, 5], dtype=np.float32))
    put(x, "indices", np.array([0, 1, 1], dtype=np.int32))
    put(x, "indptr", np.array([0, 1, 2, 3], dtype=np.int64))
    uns = root.create_group("uns")
    string_dataset(uns, "title", "A title")
    put(uns, "ensembl_release", np.int64(110))
    string_dataset(uns, "batch_condition", ["donor_id"])


def run_zarr_self_tests(tmp: Path, assert_true: Any) -> None:
    """AnnData-Zarr stores read like .h5ad files; store layout facts for the file format rules."""
    try:
        zarr = zarr_module()
    except RuntimeError:
        print("Skipping AnnData-Zarr tests (zarr not installed)")
        return
    import zipfile  # noqa: PLC0415

    def h5_strings(group: Any, key: str, values: Any) -> None:
        group.create_dataset(key, data=np.array(values, dtype=object), dtype=h5py.string_dtype())

    zarr3 = int(str(zarr.__version__).split(".")[0]) >= 3

    def zarr_strings(group: Any, key: str, values: Any) -> None:
        if zarr3:  # zarr 3: Group.create_dataset needs a shape and takes no object_codec
            value = np.array(values, dtype=object)
            group.create_array(key, shape=value.shape, dtype=str)[...] = value
        elif isinstance(values, str):
            group.create_dataset(key, data=np.array(values), shape=())
        else:
            group.create_dataset(key, data=np.array(values, dtype=object), dtype=object, object_codec=zarr_codec_vlen())

    def zarr_arrays(group: Any, key: str, values: Any) -> None:
        value = np.asarray(values)
        if zarr3:
            group.create_array(key, shape=value.shape, dtype=value.dtype)[...] = value
        else:
            group.create_dataset(key, data=value)

    def zarr_group_v2(path: Path) -> Any:  # the Zarr format 2 layout anndata writes by default
        return zarr.open_group(str(path), mode="w", zarr_format=2) if zarr3 else zarr.open_group(str(path), mode="w")

    def zarr_codec_vlen() -> Any:
        import numcodecs  # noqa: PLC0415

        return numcodecs.VLenUTF8()

    h5_path = tmp / "same.h5ad"
    with h5py.File(h5_path, "w") as h:
        write_test_anndata(h, h5_strings)
    zarr_path = tmp / "same.zarr"
    write_test_anndata(zarr_group_v2(zarr_path), zarr_strings, zarr_arrays)
    from_h5 = parse_file(h5_path)
    from_zarr = parse_file(zarr_path)
    keep = lambda ex: {k: v for k, v in ex.items() if k not in ("source_url", "extracted_at", "container")}  # noqa: E731
    assert_true(keep(from_h5) == keep(from_zarr), "AnnData-Zarr store extracts like the same .h5ad")
    assert_true(from_zarr["format"] == "h5ad", "AnnData-Zarr validated with AnnData paths")
    assert_true(
        from_zarr["container"] == {"type": "zarr", "packaging": "directory", "zarr_format": 2, "consolidated": False,
                                   "root_encoding_type": "anndata", "anndata_version": ">=0.8", "spatialdata": False},
        "Zarr directory layout recorded",
    )
    zarr.consolidate_metadata(str(zarr_path))
    assert_true(parse_file(zarr_path)["container"]["consolidated"], "consolidated metadata detected")

    def zip_store(name: str, compression: int, prefix: str = "") -> Path:
        out = tmp / name
        with zipfile.ZipFile(out, "w", compression) as archive:
            for path in sorted(zarr_path.rglob("*")):
                if path.is_file():
                    archive.write(path, prefix + str(path.relative_to(zarr_path)))
        return out

    stored = parse_file(zip_store("same.zarr.zip", zipfile.ZIP_STORED))
    assert_true(keep(stored) == keep(from_h5), ".zarr.zip extracts like the same .h5ad")
    assert_true(stored["container"]["zip"]["n_compressed_entries"] == 0 and stored["container"]["zip"]["root_is_store"],
                "uncompressed .zarr.zip rooted at the store")
    deflated = parse_file(zip_store("deflated.zarr.zip", zipfile.ZIP_DEFLATED))
    assert_true(deflated["container"]["zip"]["n_compressed_entries"] > 0, "compressed .zarr.zip entries counted")
    nested = parse_file(zip_store("nested.zarr.zip", zipfile.ZIP_STORED, prefix="same.zarr/"))
    assert_true(not nested["container"]["zip"]["root_is_store"] and nested["file_inventory"]["matrix"]["n_obs"] is None,
                ".zarr.zip with the store in a sub-folder is not read")

    sdata_path = tmp / "sdata.zarr"
    sdata = zarr_group_v2(sdata_path)
    sdata.attrs["spatialdata_attrs"] = {"version": "0.2"}
    write_test_anndata(sdata.create_group("tables/table"), zarr_strings, zarr_arrays)
    sdata.create_group("shapes")
    from_sdata = parse_file(sdata_path)
    assert_true(from_sdata["container"]["spatialdata"] and from_sdata["container"]["root_encoding_type"] is None,
                "SpatialData store detected")

    v3_path = tmp / "v3.zarr"
    v3_path.mkdir()
    (v3_path / "zarr.json").write_text(json.dumps({"zarr_format": 3, "node_type": "group", "attributes": {}}))
    assert_true(zarr_store_layout(v3_path, "directory")["zarr_format"] == 3, "Zarr format 3 detected")
    if int(str(zarr.__version__).split(".")[0]) < 3:
        try:
            parse_file(v3_path)
            assert_true(False, "Zarr format 3 needs zarr-python 3")
        except RuntimeError as exc:
            assert_true("zarr-python 3" in str(exc), "Zarr format 3 with zarr 2 raises a clear error")


def run_h5mu_self_tests(tmp: Path, assert_true: Any) -> None:
    """A .h5mu file: global obs/uns/obsm, var and X of mod['rna'], per-modality summary."""

    def h5_strings(group: Any, key: str, values: Any) -> None:
        group.create_dataset(key, data=np.array(values, dtype=object), dtype=h5py.string_dtype())

    path = tmp / "multiome.h5mu"
    with h5py.File(path, "w") as h:
        h.attrs["encoding-type"] = "MuData"
        write_test_anndata(h.create_group("mod/rna"), h5_strings)
        write_test_anndata(h.create_group("mod/atac"), h5_strings)
        del h["mod/atac/var/_index"]
        h5_strings(h["mod/atac/var"], "_index", ["1:100-200", "1:300-450"])
        h5_strings(h["mod/atac/uns"], "X_approximate_distribution", "count")
        h["mod/atac/obs/_index"][1] = "other"
        # Colors of a modality obs column: a categorical column (unused category counted) and a string column.
        peaks = h["mod/atac/obs"].create_group("peak_cluster")
        peaks.attrs["encoding-type"] = "categorical"
        h5_strings(peaks, "categories", ["p1", "p2", "p3"])
        peaks.create_dataset("codes", data=np.array([0, 1, 1], dtype=np.int8))
        h5_strings(h["mod/atac/obs"], "batch", ["b1", "b2", "b1"])
        h["mod/atac/obs"].attrs["column-order"] = list(h["mod/atac/obs"].attrs["column-order"]) + ["peak_cluster", "batch"]
        h5_strings(h["mod/atac/uns"], "peak_cluster_colors", ["red", "blue"])
        h5_strings(h["mod/atac/uns"], "batch_colors", ["#ff0000", "#0000ff"])
        obs = h.create_group("obs")
        obs.attrs.update({"encoding-type": "dataframe", "_index": "_index", "column-order": ["donor_id"]})
        h5_strings(obs, "_index", ["c1", "c2", "c3"])
        h5_strings(obs, "donor_id", ["d1", "d1", "d2"])
        h5_strings(h.create_group("uns"), "title", "Multiome")
        h.create_dataset("obsm/rna", data=np.array([True, True, True]))
        h.create_dataset("obsm/X_wnn_umap", data=np.zeros((3, 2), dtype=np.float32))
    ex = parse_file(path)
    multiome = ex["multiome"]
    assert_true(ex["format"] == "h5ad" and ex["container"] == {"type": "h5mu", "root_encoding_type": "MuData",
                                                         "anndata_version": ">=0.8"}, "h5mu container")
    assert_true(multiome["modalities"] == ["atac", "rna"] and multiome["n_obs"] == 3, "h5mu modalities")
    assert_true(multiome["modality"]["rna"]["obs_index_matches"] and not multiome["modality"]["atac"]["obs_index_matches"],
                "modality obs index compared with the global one")
    assert_true(multiome["modality"]["rna"]["obs_column_names"] == ["assay_ontology_term_id", "donor_id"], "modality obs columns")
    assert_true(multiome["modality"]["atac"]["uns"]["X_approximate_distribution"]["value"] == "count", "modality uns values")
    atac = multiome["modality"]["atac"]
    assert_true(atac["uns_entries"] == {
        "batch_colors": {"kind": "array", "size": 2, "shape": [2], "dtype": "object", "values": ["#ff0000", "#0000ff"]},
        "peak_cluster_colors": {"kind": "array", "size": 2, "shape": [2], "dtype": "object", "values": ["red", "blue"]}},
        f"modality {{column}}_colors entries: {atac['uns_entries']}")
    assert_true(atac["obs_category_counts"] == {"peak_cluster": {"n_categories": 3, "categorical": True},
                                                "batch": {"n_categories": 2, "categorical": False}},
                f"modality colors category counts: {atac['obs_category_counts']}")
    assert_true(multiome["modality"]["rna"]["uns_entries"] == {} and multiome["modality"]["rna"]["obs_category_counts"] == {},
                "no modality colors")
    assert_true(multiome["modality"]["atac"]["var"]["index"]["per_feature_values"] == ["1:100-200", "1:300-450"], "atac var index")
    assert_true("var" not in multiome["modality"]["rna"], "rna var is the extract var")
    assert_true(ex["var"]["index"]["per_feature_values"] == ["ENSG00000000001", "ENSG00000000002"], "extract var from mod['rna']")
    assert_true(ex["file_inventory"]["matrix"] == {"n_obs": 3, "n_vars": 2, "encoding": "csr_matrix", "obs_index_length": 3,
                                                   "var_index_length": 2}, f"matrix from mod['rna']: {ex['file_inventory']['matrix']}")
    assert_true(ex["file_inventory"]["obs"]["column_names"] == ["donor_id"] and ex["uns"]["title"]["value"] == "Multiome",
                "global obs and uns")
    assert_true(list(ex["obsm"]) == ["X_wnn_umap"] and multiome["obsm_modality_masks"] == ["rna"], "MuData masks left out of obsm")
    assert_true(ex["file_inventory"]["structure"]["groups_present"] == ["mod", "obs", "obsm", "uns"], "h5mu groups")
    assert_true(list(ex["matrices"]) == ["X"] and ex["matrices"]["X"]["n_stored"] == 3, "matrices of mod['rna']")
    atac_x = multiome["modality"]["atac"]["matrices"]["X"]
    assert_true(atac_x["raw_counts"] and atac_x["n_empty_rows"] == 0 and atac_x["empty_row_examples"] == [], "matrices of mod['atac']")


def run_matrix_self_tests(tmp: Path, assert_true: Any) -> None:
    """Matrix summaries: the same counts and row hashes from CSR, CSC and dense storage, across blocks."""
    global MATRIX_BLOCK_VALUES
    counts = np.array([
        [1, 0, 2, 0],
        [0, 0, 0, 0],   # empty
        [3, 0, 0, 1],
        [1, 0, 2, 0],   # same as row 0
        [0, 2.5, 0, -1],  # non-integer, negative
        [0, 0, 0, 0],   # empty, same as row 1
        [0, 4, 0, 0],
    ], dtype=np.float32)
    n_rows, n_cols = counts.shape
    path = tmp / "matrices.h5"
    with h5py.File(path, "w") as h:
        h.create_dataset("dense", data=counts)
        rows, cols = np.nonzero(counts)
        csr = h.create_group("csr")
        csr.attrs.update({"encoding-type": "csr_matrix", "shape": [n_rows, n_cols]})
        csr["data"], csr["indices"] = counts[rows, cols], cols
        csr["indptr"] = np.concatenate(([0], np.cumsum(np.bincount(rows, minlength=n_rows))))
        order = np.lexsort((rows, cols))
        csc = h.create_group("csc")
        csc.attrs.update({"encoding-type": "csc_matrix", "shape": [n_rows, n_cols]})
        csc["data"], csc["indices"] = counts[rows[order], cols[order]], rows[order]
        csc["indptr"] = np.concatenate(([0], np.cumsum(np.bincount(cols, minlength=n_cols))))
        explicit = h.create_group("explicit")  # row 0 stores an explicit zero
        explicit.attrs.update({"encoding-type": "csr_matrix", "shape": [1, 3]})
        explicit["data"], explicit["indices"], explicit["indptr"] = np.array([1.0, 0.0], dtype=np.float32), [0, 2], [0, 2]
        h.create_dataset("ints", data=np.array([[1, 0], [0, 3]], dtype=np.int32))
        h.create_dataset("vector", data=np.zeros(3))
    saved = MATRIX_BLOCK_VALUES
    try:
        with h5py.File(path, "r") as h:
            groups = {"in_tissue=1": np.array([True, True, True, True, False, False, False]),
                      "in_tissue=0": np.array([False, False, False, False, True, True, True])}
            summaries = {}
            for block in (saved, 3, 1):
                MATRIX_BLOCK_VALUES = block
                for key in ("dense", "csr", "csc"):
                    summaries[(key, block)] = summarize_matrix(h[key], True, groups, lambda: [f"c{i}" for i in range(n_rows)])
            explicit = summarize_matrix(h["explicit"], True)
            ints = summarize_matrix(h["ints"], True)
            vector = summarize_matrix(h["vector"], True)
            light = summarize_matrix(h["csr"], False)
    finally:
        MATRIX_BLOCK_VALUES = saved
    reference = summaries[("csr", saved)]
    assert_true(reference["encoding"] == "csr_matrix" and reference["dtype"] == "float32" and reference["n_stored"] == 9,
                "matrix encoding, dtype, stored values")
    assert_true(reference["n_values"] == 28 and reference["n_zeros"] == 19 and reference["n_explicit_zeros"] == 0, "matrix zeros")
    assert_true(reference["n_negative"] == 1 and reference["n_non_integer"] == 1 and reference["non_integer_examples"] == [2.5],
                "matrix counts rules")
    assert_true(reference["n_empty_rows"] == 2 and reference["empty_row_examples"] == ["c1", "c5"], "empty rows")
    assert_true(reference["n_duplicate_rows"] == 2
                and sorted(reference["duplicate_examples"]) == [["c0", "c3"], ["c1", "c5"]], "duplicate rows")
    tissue = reference["row_groups"]
    assert_true(tissue["in_tissue=1"]["n_rows"] == 4 and tissue["in_tissue=1"]["n_empty_rows"] == 1
                and tissue["in_tissue=1"]["n_duplicate_rows"] == 1, "in_tissue=1 rows")
    assert_true(tissue["in_tissue=0"]["n_empty_rows"] == 1 and tissue["in_tissue=0"]["n_duplicate_rows"] == 0, "in_tissue=0 rows")
    comparable = ("n_values", "n_zeros", "n_negative", "n_non_integer", "n_empty_rows", "n_duplicate_rows",
                  "empty_row_examples", "duplicate_examples", "row_groups")
    for (key, block), summary in summaries.items():
        assert_true({k: summary[k] for k in comparable} == {k: reference[k] for k in comparable},
                    f"{key} matrix read in blocks of {block} values gives the CSR summary")
    assert_true(summaries[("dense", saved)]["encoding"] == "array" and "n_explicit_zeros" not in summaries[("dense", saved)],
                "dense matrix")
    assert_true(explicit["n_explicit_zeros"] == 1 and explicit["n_zeros"] == 2 and explicit["n_empty_rows"] == 0, "explicit zeros")
    assert_true(ints["dtype"] == "int32" and ints["n_non_integer"] == 0 and ints["n_empty_rows"] == 0, "integer matrix")
    assert_true(vector["readable"] is False, "a 1-D array is not a matrix")
    assert_true("n_empty_rows" not in light and light["n_zeros"] == 19, "summary without the counts rules")
    groups = in_tissue_groups({"in_tissue": ["1", "0", "1.0", None]})
    assert_true(groups is not None and groups["in_tissue=1"].tolist() == [True, False, True, False], "in_tissue groups")

    adata_path = tmp / "matrices.h5ad"
    with h5py.File(adata_path, "w") as h:
        write_test_anndata(h, lambda group, key, values: group.create_dataset(
            key, data=np.array(values, dtype=object), dtype=h5py.string_dtype()))
        h.create_dataset("layers/dense", data=np.ones((3, 2), dtype=np.float32))
    ex = parse_file(adata_path)
    matrices = ex["matrices"]
    assert_true(sorted(matrices) == ["X", "layers/dense"], "matrices of an .h5ad file")
    assert_true(matrices["X"]["raw_counts"] and not matrices["layers/dense"]["raw_counts"], "X is the raw matrix without raw.X")
    run_loom_matrix_self_tests(tmp, assert_true, counts, reference, comparable)


def run_loom_matrix_self_tests(tmp: Path, assert_true: Any, counts: np.ndarray, reference: dict[str, Any],
                               comparable: tuple[str, ...]) -> None:
    """Loom matrices (genes x cells, chunked or contiguous): the same counts summary as the CSR reference, read in
    chunk-aligned tiles of any size; the AnnData roles from /attrs/anndata_mapping or the Loom convention."""
    global MATRIX_BLOCK_VALUES
    n_cells, n_genes = counts.shape

    def h5_strings(group: Any, key: str, values: Any) -> None:
        group.create_dataset(key, data=np.array(values, dtype=object), dtype=h5py.string_dtype())

    def write_loom(name: str, chunks: Any, mapping: dict[str, Any] | None = None) -> Path:
        path = tmp / name
        with h5py.File(path, "w") as h:
            h.create_dataset("matrix", data=counts.T, chunks=chunks)
            h.create_dataset("layers/X", data=np.log1p(np.abs(counts.T)), chunks=chunks)
            h.create_dataset("layers/spliced", data=counts.T, chunks=chunks)
            h5_strings(h.create_group("col_attrs"), "CellID", [f"c{i}" for i in range(n_cells)])
            h["col_attrs"].create_dataset("in_tissue", data=np.array([1, 1, 1, 1, 0, 0, 0], dtype=np.float64))
            h5_strings(h.create_group("row_attrs"), "Accession", [f"ENSG{i:011d}" for i in range(n_genes)])
            h5_strings(h.create_group("attrs"), "LOOM_SPEC_VERSION", "3.0.0")
            if mapping is not None:
                h5_strings(h["attrs"], "anndata_mapping", json.dumps(mapping))
        return path

    in_tissue = {"in_tissue": ["1.0"] * 4 + ["0.0"] * 3}
    plain = write_loom("plain.loom", (2, 3))
    contiguous = write_loom("contiguous.loom", None)
    saved = MATRIX_BLOCK_VALUES
    summaries = {}
    try:
        for block in (saved, 6, 1):
            MATRIX_BLOCK_VALUES = block
            for path in (plain, contiguous):
                with h5py.File(path, "r") as h:
                    summaries[(path.name, block)] = summarize_loom_matrices(h, in_tissue)
                    if path == plain:
                        assert_true(loom_tile_shape(h["matrix"]) == ((4, 7) if block == saved else (2, 3)), "chunk-aligned tiles")
                    else:
                        assert_true(loom_tile_shape(h["matrix"]) == ((4, 7) if block == saved else (1, 7)), "contiguous: gene rows")
    finally:
        MATRIX_BLOCK_VALUES = saved
    for (name, block), matrices in summaries.items():
        assert_true(sorted(matrices) == ["X", "layers/X", "layers/spliced"], f"{name}: Loom convention without a mapping")
        x = matrices["X"]
        assert_true({k: x[k] for k in comparable} == {k: reference[k] for k in comparable},
                    f"{name} read in tiles of {block} values gives the CSR summary: {x}")
        assert_true(x["shape"] == [n_cells, n_genes] and x["loom_path"] == "/matrix" and x["raw_counts"]
                    and x["dtype"] == "float32" and x["orientation"] == "genes_x_cells", f"{name}: X is /matrix, in AnnData orientation")
        layer = matrices["layers/X"]
        assert_true(not layer["raw_counts"] and layer["shape"] == [n_cells, n_genes] and "n_zeros" not in layer,
                    f"{name}: a layer that is not the raw matrix is not read")
        assert_true("zero_feature_indices" not in x, f"{name}: without raw.X, the all-zero genes are not listed")

    mapped = write_loom("mapped.loom", (2, 3), {"x_path": "/layers/X", "raw_x_path": "/matrix", "obs_index_key": "CellID",
                                                "layers": {"X": "/layers/X", "spliced": "/layers/spliced"}})
    matrices = parse_file(mapped)["matrices"]
    assert_true(sorted(matrices) == ["X", "layers/spliced", "raw/X"], f"anndata_mapping roles: {sorted(matrices)}")
    assert_true(matrices["X"]["loom_path"] == "/layers/X" and not matrices["X"]["raw_counts"], "X from x_path")
    raw = matrices["raw/X"]
    assert_true(raw["loom_path"] == "/matrix" and raw["raw_counts"] and raw["n_duplicate_rows"] == 2
                and raw["empty_row_examples"] == ["c1", "c5"] and raw["row_groups"]["in_tissue=1"]["n_rows"] == 4,
                "raw.X from raw_x_path, with the counts rules, obs names and in_tissue groups")
    # feature_is_filtered rules: with raw.X, X and raw.X list their all-zero genes (a layer does not).
    zero_genes = np.flatnonzero(~counts.any(axis=0)).tolist()
    assert_true(matrices["X"]["zero_feature_indices"] == zero_genes and raw["zero_feature_indices"] == zero_genes
                and "zero_feature_indices" not in matrices["layers/spliced"],
                f"all-zero genes of X and raw.X: {matrices['X'].get('zero_feature_indices')}, {raw.get('zero_feature_indices')}")
    with h5py.File(mapped, "a") as h:
        h["layers/X"][1, :] = 0
    saved = MATRIX_BLOCK_VALUES
    try:
        MATRIX_BLOCK_VALUES = 1
        matrices = parse_file(mapped)["matrices"]
    finally:
        MATRIX_BLOCK_VALUES = saved
    assert_true(matrices["X"]["zero_feature_indices"] == sorted(set(zero_genes) | {1})
                and matrices["raw/X"]["zero_feature_indices"] == zero_genes,
                f"a gene zeroed in X only, read in tiles: {matrices['X'].get('zero_feature_indices')}")
    broken = write_loom("broken.loom", (2, 3), {"x_path": "matrix", "raw_x_path": "/layers/absent"})
    matrices = parse_file(broken)["matrices"]
    assert_true(matrices["X"]["loom_path"] == "/matrix" and not matrices["X"]["raw_counts"], "relative x_path")
    assert_true(matrices["raw/X"]["readable"] is False and "not found" in matrices["raw/X"]["error"], "missing raw_x_path dataset")
    assert_true("layers/X" not in matrices, "a mapping without layers maps none")

    # Without a mapping, a layer named raw_X, raw.X or raw is raw.X (AnndataMappingBuilder::RAW_LAYER_NAMES).
    named = write_loom("named_raw.loom", (2, 3))
    with h5py.File(named, "a") as h:
        h.create_dataset("layers/raw", data=counts.T, chunks=(2, 3))
        h["matrix"][...] = np.log1p(np.abs(counts.T))
    matrices = parse_file(named)["matrices"]
    assert_true(sorted(matrices) == ["X", "layers/X", "layers/spliced", "raw/X"], f"named raw layer roles: {sorted(matrices)}")
    assert_true(matrices["raw/X"]["loom_path"] == "/layers/raw" and matrices["raw/X"]["raw_counts"]
                and matrices["raw/X"]["n_duplicate_rows"] == 2, "a layer named raw is raw.X, with the counts rules")
    assert_true(matrices["X"]["loom_path"] == "/matrix" and not matrices["X"]["raw_counts"], "/matrix is X when a raw layer exists")


def run_segmentation_self_tests(tmp: Path, assert_true: Any) -> None:
    """Segmentation summaries: a valid Polygon and MultiPolygon layout, and each broken rule."""

    def h5_string(group: Any, key: str, value: Any) -> None:
        group.create_dataset(key, data=np.array(value, dtype=object), dtype=h5py.string_dtype())

    square = [[0, 0], [10, 0], [10, 10], [0, 10], [0, 0]]
    hole = [[2, 2], [4, 2], [4, 4], [2, 2]]
    small = [[20, 20], [21, 20], [21, 21], [20, 20]]

    def write(group: Any, geometry_type: str, rings: list, offsets: dict, ids: list, metadata: dict | None) -> None:
        h5_string(group, "geometry_type", geometry_type)
        h5_string(group, "segment_id", ids)
        group.create_dataset("coords", data=np.array([v for ring in rings for v in ring], dtype=np.float32))
        ring_offsets = np.concatenate(([0], np.cumsum([len(r) for r in rings])))
        group.create_dataset("ring_offsets", data=ring_offsets.astype(np.int32))
        for key, values in offsets.items():
            group.create_dataset(key, data=np.array(values, dtype=np.int64))
        if metadata is not None:
            meta = group.create_group("metadata")
            for key, value in metadata.items():
                h5_string(meta, key, value)

    path = tmp / "segmentation.h5"
    meta = {"method": "Cellpose", "software": "cellpose", "software_version": "3.1.1", "parameters": '{"diameter": 30}'}
    with h5py.File(path, "w") as h:
        lib = h.create_group("uns/spatial/lib1/segmentation")
        # Polygon: cell a with a hole, cell b without.
        write(lib.create_group("cell"), "Polygon", [square, hole, small], {"geometry_offsets": [0, 2, 3]}, ["a", "b"], meta)
        # MultiPolygon: segment a = two polygons (square, small), segment b = square with a hole bigger than it.
        big_hole = [[-5, -5], [50, -5], [50, 50], [-5, -5]]
        write(lib.create_group("nucleus"), "MultiPolygon", [square, small, square, big_hole],
              {"polygon_offsets": [0, 1, 2, 4], "geometry_offsets": [0, 2, 3]}, ["a", "b"], meta)
        # Extra keys (allowed, maintainer decision 10): an array in the compartment, a str and a dict in metadata.
        lib["nucleus"].create_dataset("area", data=np.array([100.0, 1.0]))
        h5_string(lib["nucleus/metadata"], "model", "cyto3")
        lib["nucleus/metadata"].create_group("extra").create_dataset("gpu", data=np.array(True))
        # Open ring, short ring, duplicated and "na" segment ids, a non-finite vertex, no metadata method.
        write(lib.create_group("membrane"), "Polygon", [square[:-1] + [[0, 1]], [[0, 0], [1, 1], [0, 0]], square],
              {"geometry_offsets": [0, 1, 2, 3]}, ["a", "a", "na"], {"software": "x", "parameters": "{bad"})
        h["uns/spatial/lib1/segmentation/membrane/coords"][0, 0] = np.nan
        # Offsets that are not half-open ranges ending at the array length.
        write(lib.create_group("cytoplasm"), "Polygon", [square], {"geometry_offsets": [0, 2]}, ["a"], meta)
        del lib["cytoplasm/ring_offsets"]
        lib["cytoplasm"].create_dataset("ring_offsets", data=np.array([1, 5], dtype=np.int32))
        h.create_group("uns/spatial/lib1/segmentation/organelle")
        h.create_dataset("uns/spatial/lib2/segmentation", data=np.zeros(2))
    with h5py.File(path, "r") as h:
        summary = summarize_segmentations(h, "uns/spatial")
    cell = summary["lib1"]["compartments"]["cell"]
    assert_true(cell["geometry_type"] == "Polygon" and cell["keys"] == sorted(
        ["coords", "geometry_offsets", "geometry_type", "metadata", "ring_offsets", "segment_id"]), "segmentation keys")
    assert_true(cell["coords"] == {"shape": [13, 2], "dtype": "float32", "n_nonfinite": 0}, "segmentation coords")
    assert_true(cell["ring_offsets"] == {"ndim": 1, "dtype": "int32", "length": 4, "first": 0, "last": 13, "non_decreasing": True},
                "segmentation ring offsets")
    assert_true(cell["segment_id"]["length"] == 2 and cell["segment_id"]["n_duplicated"] == 0 and cell["segment_id"]["is_string"],
                "segmentation segment ids")
    assert_true(cell["rings"] == {"n_rings": 3, "n_short": 0, "short_examples": [], "n_open": 0, "open_examples": [],
                                  "n_exterior_not_largest": 0, "exterior_examples": []}, "valid Polygon rings")
    assert_true(cell["metadata"]["values"]["method"] == "Cellpose" and cell["metadata"]["parameters_json"], "segmentation metadata")
    nucleus = summary["lib1"]["compartments"]["nucleus"]
    assert_true(nucleus["rings"]["n_exterior_not_largest"] == 1 and nucleus["rings"]["exterior_examples"] == ["b"],
                "MultiPolygon hole larger than its exterior ring")
    assert_true(nucleus["rings"]["n_open"] == 0 and nucleus["polygon_offsets"]["last"] == 4, "MultiPolygon offsets")
    assert_true("area" in nucleus["keys"] and {"extra", "model"} <= set(nucleus["metadata"]["keys"])
                and set(nucleus["metadata"]["values"]) == {"method", "software", "software_version", "parameters"},
                "extra compartment and metadata keys listed, their values not read")
    membrane = summary["lib1"]["compartments"]["membrane"]
    assert_true(membrane["rings"]["n_open"] == 1 and membrane["rings"]["open_examples"] == ["a"], "open ring")
    assert_true(membrane["rings"]["n_short"] == 1 and membrane["rings"]["short_examples"] == ["a"], "ring with 3 vertices")
    assert_true(membrane["segment_id"]["n_duplicated"] == 1 and membrane["segment_id"]["n_na"] == 1, "duplicated and na segment ids")
    assert_true(membrane["coords"]["n_nonfinite"] == 1, "non-finite coordinates")
    assert_true("method" not in membrane["metadata"]["values"] and membrane["metadata"]["parameters_json"] is False,
                "metadata without method, parameters not JSON")
    cytoplasm = summary["lib1"]["compartments"]["cytoplasm"]
    assert_true(cytoplasm["ring_offsets"]["first"] == 1 and cytoplasm["rings"] is None, "invalid offsets: rings not read")
    assert_true(summary["lib1"]["compartments"]["organelle"]["keys"] == [], "empty compartment")
    assert_true(summary["lib2"] == {"is_group": False}, "segmentation that is not a dict")


def run_obs_dtype_self_tests(tmp: Path, assert_true: Any) -> None:
    """Storage dtype of the int-typed spatial obs columns."""
    path = tmp / "obs_dtypes.h5ad"
    with h5py.File(path, "w") as h:
        write_test_anndata(h, lambda group, key, values: group.create_dataset(
            key, data=np.array(values, dtype=object), dtype=h5py.string_dtype()))
        obs = h["obs"]
        obs.attrs["column-order"] = list(obs.attrs["column-order"]) + ["array_row", "array_col", "in_tissue"]
        obs.create_dataset("array_row", data=np.array([0, 1, 2], dtype=np.int64))
        obs.create_dataset("array_col", data=np.array([0.0, 2.0, 4.0]))
        in_tissue = obs.create_group("in_tissue")
        in_tissue.attrs["encoding-type"] = "categorical"
        in_tissue.create_dataset("categories", data=np.array([0, 1], dtype=np.int64))
        in_tissue.create_dataset("codes", data=np.array([1, 1, 0], dtype=np.int8))
    columns = parse_file(path)["obs"]["columns"]
    assert_true(columns["array_row"]["dtype"] == "int64" and columns["array_row"]["distinct_values"] == ["0", "1", "2"],
                "int obs column dtype")
    assert_true(columns["array_col"]["dtype"] == "float64", "float obs column dtype")
    assert_true(columns["in_tissue"]["dtype"] == "categorical[int64]", "categorical obs column dtype")
    assert_true(columns["donor_id"]["dtype"] in ("str", "categorical[str]"), f"dtype recorded for every schema column: {columns['donor_id']}")


def run_raw_var_self_tests(tmp: Path, assert_true: Any) -> None:
    """raw.var schema columns against var: equal columns marked, differing values kept (rows or whole column)."""

    def h5_strings(group: Any, key: str, values: Any) -> None:
        group.create_dataset(key, data=np.array(values, dtype=object), dtype=h5py.string_dtype())

    def categorical(group: Any, key: str, categories: list[str], codes: list[int]) -> None:
        node = group.create_group(key)
        node.attrs["encoding-type"] = "categorical"
        h5_strings(node, "categories", categories)
        node.create_dataset("codes", data=np.array(codes, dtype=np.int8))

    def write(name: str, raw_index: list[str]) -> Path:
        path = tmp / name
        with h5py.File(path, "w") as h:
            write_test_anndata(h, h5_strings)
            var = h["var"]
            del var["_index"]
            h5_strings(var, "_index", ["G1", "G2", "G3", "G4"])
            del var["feature_is_filtered"]
            var.create_dataset("feature_is_filtered", data=np.array([False] * 4))
            categorical(var, "feature_biotype", ["gene"], [0, 0, 0, 0])
            h5_strings(var, "feature_name", ["A", "B", "C", "D"])
            var.create_dataset("feature_length", data=np.array([10, 20, 30, 40], dtype=np.int64))
            var.attrs["column-order"] = ["feature_is_filtered", "feature_biotype", "feature_name", "feature_length"]
            raw_var = h.create_group("raw/var")
            raw_var.attrs.update({"encoding-type": "dataframe", "_index": "_index"})
            h5_strings(raw_var, "_index", raw_index)
            # Same values as var under other categories and storage: equal.
            categorical(raw_var, "feature_biotype", ["spike-in", "gene"], [1, 1, 1, 1])
            h5_strings(raw_var, "feature_name", ["A", "B", "X", "D"])
            raw_var.create_dataset("feature_length", data=np.array([11, 21, 31, 40], dtype=np.int32))
            h5_strings(raw_var, "feature_chromosome", ["1", "1", "2", "MT"])
            raw_var.create_dataset("feature_is_filtered", data=np.array([False] * 4))
            h5_strings(raw_var, "gene_ids", ["g1", "g2", "g3", "g4"])
            raw_var.attrs["column-order"] = ["feature_biotype", "feature_name", "feature_length", "feature_chromosome",
                                             "feature_is_filtered", "gene_ids"]
            h["raw"].create_dataset("X", data=np.ones((3, 4), dtype=np.float32))
        return path

    columns = parse_file(write("raw_values.h5ad", ["G1", "G2", "G3", "G4"]))["raw"]["var"]["columns"]
    assert_true(sorted(columns) == ["feature_biotype", "feature_chromosome", "feature_length", "feature_name"],
                f"raw.var schema columns other than feature_is_filtered: {sorted(columns)}")
    assert_true(columns["feature_biotype"] == {"equal_to_var": True, "dtype": "categorical[str]"},
                f"raw.var column equal to var's: {columns['feature_biotype']}")
    assert_true(columns["feature_name"] == {"equal_to_var": False, "diff_rows": [2], "diff_values": ["X"], "dtype": "str"},
                f"raw.var rows that differ from var: {columns['feature_name']}")
    assert_true(columns["feature_length"] == {"equal_to_var": False, "per_feature_values": ["11", "21", "31", "40"],
                                              "dtype": "int32"},
                f"raw.var column differing on most rows: {columns['feature_length']}")
    assert_true(columns["feature_chromosome"] == {"equal_to_var": False, "per_feature_values": ["1", "1", "2", "MT"],
                                                  "dtype": "str"},
                "raw.var column var lacks")
    raw = parse_file(write("raw_other_index.h5ad", ["G1", "G2", "G4", "G3"]))["raw"]["var"]
    assert_true(raw["index_matches_var"] is False and "columns" not in raw, "raw.var values not compared with another index")
    assert_true(raw_var_column(["a", "b"], None) == {"equal_to_var": False, "per_feature_values": ["a", "b"]},
                "raw.var column without var values")
    assert_true(raw_var_column([], ["a"]) == {"equal_to_var": False, "per_feature_values": []}, "unreadable raw.var column")

    # .h5mu: the raw.var of mod['atac'] against mod['atac'].var.
    path = tmp / "raw_values.h5mu"
    with h5py.File(path, "w") as h:
        h.attrs["encoding-type"] = "MuData"
        write_test_anndata(h.create_group("mod/rna"), h5_strings)
        atac = h.create_group("mod/atac")
        write_test_anndata(atac, h5_strings)
        del atac["var/_index"]
        h5_strings(atac["var"], "_index", ["1:100-200", "1:300-450"])
        h5_strings(atac["var"], "feature_biotype", ["peak", "peak"])
        atac["var"].attrs["column-order"] = ["feature_is_filtered", "feature_biotype"]
        raw_var = atac.create_group("raw/var")
        raw_var.attrs.update({"encoding-type": "dataframe", "_index": "_index", "column-order": ["feature_biotype"]})
        h5_strings(raw_var, "_index", ["1:100-200", "1:300-450"])
        h5_strings(raw_var, "feature_biotype", ["peak", "gene"])
        atac["raw"].create_dataset("X", data=np.ones((3, 2), dtype=np.float32))
        obs = h.create_group("obs")
        obs.attrs.update({"encoding-type": "dataframe", "_index": "_index", "column-order": []})
        h5_strings(obs, "_index", ["c1", "c2", "c3"])
    ex = parse_file(path)
    atac_raw = ex["multiome"]["modality"]["atac"]["raw"]["var"]
    assert_true(atac_raw["columns"] == {"feature_biotype": {"equal_to_var": False, "diff_rows": [1], "diff_values": ["gene"],
                                                            "dtype": "str"}},
                f"mod['atac'] raw.var against mod['atac'].var: {atac_raw}")
    assert_true(ex["raw"] == {"present": False}, "mod['rna'] without raw")


def run_obs_values_self_tests(tmp: Path, assert_true: Any) -> None:
    """Missing values, storage dtypes, the obs index, length checks, matrix shapes, all-zero features, obsm/obsp
    entries and truncated combination groups (release review B1, B2, B4, B5, B6, B10, A4)."""
    global MAX_COMBINATION_ROWS

    def h5_strings(group: Any, key: str, values: Any) -> None:
        group.create_dataset(key, data=np.array(values, dtype=object), dtype=h5py.string_dtype())

    def categorical(group: Any, key: str, categories: list[str], codes: list[int]) -> None:
        node = group.create_group(key)
        node.attrs["encoding-type"] = "categorical"
        h5_strings(node, "categories", categories)
        node.create_dataset("codes", data=np.array(codes, dtype=np.int8))

    path = tmp / "obs_values.h5ad"
    with h5py.File(path, "w") as h:
        write_test_anndata(h, h5_strings)
        obs = h["obs"]
        # The index lives in "cell_id" (the _index attribute names it); "_index" holds other values.
        obs.attrs["_index"] = "cell_id"
        h5_strings(obs, "cell_id", ["a", "b", "a"])
        categorical(obs, "cell_type_ontology_term_id", ["CL:0000236", "CL:0000084", "CL:0000057"], [0, 1, -1])
        categorical(obs, "cell_type", ["B cell", "T cell"], [0, -1, -1])
        h5_strings(obs, "tissue_type", ["tissue", "  ", ""])
        obs.create_dataset("suspension_type", data=np.array([np.nan, 1.0, 2.0]))
        nullable = obs.create_group("is_primary_data")
        nullable.attrs["encoding-type"] = "nullable-boolean"
        nullable.create_dataset("values", data=np.array([True, False, True]))
        nullable.create_dataset("mask", data=np.array([False, False, True]))
        h5_strings(obs, "sex_ontology_term_id", ["PATO:0000383", "PATO:0000384"])  # 2 values for 3 cells
        obs.create_dataset("n_genes", data=np.arange(5))  # not a schema column, wrong length: never read
        obs.attrs["column-order"] = list(obs.attrs["column-order"]) + [
            "cell_type_ontology_term_id", "cell_type", "tissue_type", "suspension_type", "is_primary_data",
            "sex_ontology_term_id", "n_genes"]
        # X declares 3 x 2 (matches); raw.X differs from X on the second feature, which X has all-zero.
        del h["X"]
        x = h.create_group("X")
        x.attrs.update({"encoding-type": "csr_matrix", "shape": [3, 2]})
        x.create_dataset("data", data=np.array([1, 2, 5], dtype=np.float32))
        x.create_dataset("indices", data=np.array([0, 0, 0], dtype=np.int32))
        x.create_dataset("indptr", data=np.array([0, 1, 2, 3], dtype=np.int64))
        h5_strings(h.create_group("raw/var"), "_index", ["ENSG00000000001", "ENSG00000000002"])
        h["raw"].create_dataset("X", data=np.array([[1, 0], [2, 3], [5, 0]], dtype=np.float32))
        h.create_dataset("obsm/X_umap", data=np.full((3, 2), np.nan))
        h.create_dataset("obsm/X_pca", data=np.array([[0.0, 1.0], [np.nan, 2.0], [3.0, np.inf]]))
        sparse = h.create_group("obsm/X_sparse")
        sparse.attrs.update({"encoding-type": "csr_matrix", "shape": [3, 2]})
        h.create_dataset("obsp/distances", data=np.zeros((0, 0)))
        connectivities = h.create_group("obsp/connectivities")
        connectivities.attrs.update({"encoding-type": "csr_matrix", "shape": [3, 3]})
        connectivities.create_dataset("data", data=np.ones(4))
        h.create_dataset("varm/PCs", data=np.ones((2, 2)))
    ex = parse_file(path)
    columns = ex["obs"]["columns"]
    assert_true(columns["tissue_type"]["n_missing"] == 2 and columns["tissue_type"]["missing_examples"] == ["b", "a"],
                f"empty and whitespace-only values are missing, named by the obs index: {columns['tissue_type']}")
    assert_true(columns["suspension_type"]["n_missing"] == 1 and columns["suspension_type"]["dtype"] == "float64",
                f"NaN is missing: {columns['suspension_type']}")
    assert_true(columns["is_primary_data"]["dtype"] == "nullable-boolean" and columns["is_primary_data"]["n_missing"] == 1,
                f"nullable-boolean recorded with its masked value: {columns['is_primary_data']}")
    ct = columns["cell_type_ontology_term_id"]
    assert_true(ct["distinct_values"] == ["CL:0000236", "CL:0000084"] and ct["n_missing"] == 1
                and ct["dtype"] == "categorical[str]" and ct["unused_categories"] == ["CL:0000057"],
                f"IDs read whatever their labels; code -1 missing; unused categories listed: {ct}")
    assert_true(columns["cell_type"]["n_missing"] == 2 and columns["cell_type"]["distinct_values"] == ["B cell"],
                f"label column with missing values: {columns['cell_type']}")
    assert_true(ex["paired_fields"]["obs"]["cell_type_ontology_term_id"]["pairs"]
                == [{"id": "CL:0000236", "label": "B cell", "n_cells": 1}], "pairs keep cells with both values")
    assert_true(ex["file_inventory"]["obs"]["length_mismatches"] == {"sex_ontology_term_id": 2}
                and "sex_ontology_term_id" not in columns or "distinct_values" not in columns.get("sex_ontology_term_id", {}),
                f"a column of the wrong length is not read: {ex['file_inventory']['obs'].get('length_mismatches')}")
    assert_true("n_genes" not in ex["file_inventory"]["obs"].get("length_mismatches", {}), "non-schema columns are not read")
    assert_true(ex["obs"]["index"] == {"n": 3, "n_missing": 0, "n_duplicated": 1, "n_duplicated_values": 1,
                                       "duplicated_examples": ["a"]}, f"obs index from the _index attribute: {ex['obs']['index']}")
    assert_true(ex["var"]["columns"]["feature_is_filtered"]["dtype"] == "bool", "var column dtype")
    assert_true(ex["matrices"]["X"]["zero_feature_indices"] == [1] and ex["matrices"]["raw/X"]["zero_feature_indices"] == [],
                f"all-zero features of X and raw.X: {ex['matrices']['X'].get('zero_feature_indices')}")
    obsm = ex["obsm"]
    assert_true(obsm["X_umap"]["all_nan"] and obsm["X_umap"]["dtype_kind"] == "f", f"all-NaN embedding: {obsm['X_umap']}")
    assert_true(obsm["X_pca"]["has_nan"] and obsm["X_pca"]["has_inf"] and not obsm["X_pca"]["all_nan"], "NaN and inf flags")
    assert_true(obsm["X_sparse"] == {"type": "csr_matrix", "shape": [3, 2]}, f"a sparse obsm value is kept: {obsm['X_sparse']}")
    assert_true(ex["obsp"] == {"distances": {"type": "array", "shape": [0, 0], "size": 0, "dtype": "float64"},
                               "connectivities": {"type": "csr_matrix", "shape": [3, 3], "size": 4}}
                or ex["obsp"] == {"connectivities": {"type": "csr_matrix", "shape": [3, 3], "size": 4},
                                  "distances": {"type": "array", "shape": [0, 0], "size": 0, "dtype": "float64"}},
                f"obsp entries with their size: {ex['obsp']}")
    assert_true(ex["varm"]["PCs"]["size"] == 4 and ex["varp"] is None, "varm described, varp absent")

    # A shape that the file does not back (repro make_shape_bomb.py) makes the matrix unreadable, before any
    # array is sized from it.
    bomb = tmp / "shape_bomb.h5ad"
    with h5py.File(bomb, "w") as h:
        write_test_anndata(h, h5_strings)
        h["X"].attrs["shape"] = [10 ** 12, 2]
    x = parse_file(bomb)["matrices"]["X"]
    assert_true(x["readable"] is False and "does not match the file" in x["error"] and "indptr has 4 values" in x["error"],
                f"declared shape checked: {x}")
    rows = tmp / "rows.h5ad"
    with h5py.File(rows, "w") as h:
        write_test_anndata(h, h5_strings)
        del h["obs/_index"]
        h5_strings(h["obs"], "_index", ["c1", "c2"])
        del h["obs/donor_id"]
        h5_strings(h["obs"], "donor_id", ["d1", "d2"])
        del h["obs/assay_ontology_term_id"]
        h["obs"].attrs["column-order"] = ["donor_id"]
    x = parse_file(rows)["matrices"]["X"]
    assert_true(x["readable"] is False and "3 rows for 2 observations" in x["error"], f"X rows against the obs index: {x}")

    saved = MAX_COMBINATION_ROWS
    try:
        MAX_COMBINATION_ROWS = 2
        combos = build_obs_combinations({"assay_ontology_term_id": ["a", "b", "c", "a"], "suspension_type": ["x"] * 4},
                                        ["assay_ontology_term_id", "suspension_type"])
    finally:
        MAX_COMBINATION_ROWS = saved
    group = combos["assay_suspension"]
    assert_true(group["truncated"] and group["n_rows_total"] == 3 and group["n_cells_not_listed"] == 1
                and group["rows"] == [["a", "x", 2], ["b", "x", 1]], f"truncated combination group: {group}")
    assert_true(summarize_obs_index(ObsColumn.from_values(["a", None, "b"])) == {
        "n": 3, "n_missing": 1, "n_duplicated": 0, "n_duplicated_values": 0, "duplicated_examples": []},
        "obs index with a missing name")


def run_self_tests(fixture_path: Path | None = None) -> None:
    print("Running scfair_loom_h5ad_extract_parser self-tests...")
    errors: list[str] = []

    def assert_true(cond: bool, msg: str) -> None:
        if not cond:
            errors.append(msg)

    fixture = fixture_path
    if fixture is None:
        for candidate in (
            Path("/data/asap2_test/tmp/cxg_example.h5ad"),
            Path("tmp/cxg_example.h5ad"),
        ):
            if candidate.exists():
                fixture = candidate
                break

    if fixture is None or not fixture.exists():
        print("Skipping file parse tests (fixture not found)")
    else:
        ex = parse_file(fixture)
        assert_true(ex["format"] == "h5ad", "detects h5ad format")
        assay_pairs = ex.get("paired_fields", {}).get("obs", {}).get("assay_ontology_term_id", {}).get("pairs", [])
        assert_true(bool(assay_pairs and assay_pairs[0].get("id")), "structured paired_fields")
        assert_true((ex.get("file_inventory", {}).get("matrix", {}).get("n_obs") or 0) > 0, "reads n_obs")
        assert_true(len(ex.get("obs", {}).get("columns", {})) > 0, "reads obs columns")
        assert_true("missing_for_full_compliance" not in ex, "extract must not include compliance diagnostics")

    assert_true(uns_scalar("x")["type"] == "string", "uns_scalar helper")
    assert_true(uns_scalar(np.int64(51))["value"] == 51, "uns_scalar converts numpy integers")
    assert_true(isinstance(uns_scalar(np.int64(51))["value"], int), "uns_scalar value is native int")
    assert_true(bool(paired_block("a", [{"id": "1", "label": "2"}])["pairs"]), "paired_block helper")
    assert_true(
        value_counts(["cell", "nucleus", "cell", None, ""]) == [
            {"value": "cell", "n_cells": 2},
            {"value": "nucleus", "n_cells": 1},
        ],
        "value_counts helper",
    )
    cols = build_obs_columns({"suspension_type": ["cell", "cell"]}, ["suspension_type"], {})
    assert_true(
        cols["suspension_type"].get("value_counts") == [{"value": "cell", "n_cells": 2}],
        "suspension_type gets value_counts",
    )
    plain = {
        "tissue_type": ["tissue", "tissue", "organoid"],
        "donor_id": ["d1", "d2", "d1"],
        "is_primary_data": ["True", "True", "False"],
        "array_row": ["1", "2", "3"],
    }
    cols = build_obs_columns(plain, list(plain), {})
    assert_true(
        cols["tissue_type"].get("value_counts") == [{"value": "tissue", "n_cells": 2}, {"value": "organoid", "n_cells": 1}],
        "tissue_type gets value_counts",
    )
    assert_true(
        cols["donor_id"].get("value_counts") == [{"value": "d1", "n_cells": 2}, {"value": "d2", "n_cells": 1}],
        "donor_id gets value_counts",
    )
    assert_true(
        cols["is_primary_data"].get("value_counts") == [{"value": "True", "n_cells": 2}, {"value": "False", "n_cells": 1}],
        "is_primary_data gets value_counts",
    )
    assert_true("value_counts" not in cols["array_row"], "spatial coordinates are not counted")
    obs = {
        "cell_type_ontology_term_id": ["CL:0000236", "CL:0000236", "CL:0000084", None],
        "cell_type": ["B cell", "", None, "T cell"],
        "organism_ontology_term_id": ["NCBITaxon:9606"] * 4,
        "organism": ["Homo sapiens"] * 4,
    }
    cols = list(obs)
    paired = build_paired_obs(obs, cols)
    assert_true(
        paired["cell_type_ontology_term_id"]["pairs"] == [{"id": "CL:0000236", "label": "B cell", "n_cells": 1}],
        "paired_fields keep only rows with both ID and label",
    )
    assert_true("organism_ontology_term_id" not in paired, "obs organism stays out of paired_fields")
    fp = build_facet_pairs(obs, cols, {"organism_ontology_term_id": "NCBITaxon:9606"}, {})
    assert_true(
        fp["obs"]["cell_type_ontology_term_id"]["pairs"] == [
            {"id": "CL:0000236", "label": None, "n_cells": 1},
            {"id": "CL:0000084", "label": None, "n_cells": 1},
        ],
        "facet_pairs keep ID-only rows",
    )
    assert_true(
        fp["obs"]["organism_ontology_term_id"]["pairs"]
        == [{"id": "NCBITaxon:9606", "label": "Homo sapiens", "n_cells": 4}],
        "facet_pairs carry obs organism",
    )
    assert_true(
        fp["uns"]["organism_ontology_term_id"]["pairs"] == [{"id": "NCBITaxon:9606", "label": None}],
        "facet_pairs keep uns organism ID without a label",
    )
    cond = {
        "experimental_condition_ontology_term_id": ["CHEBI:16412", "CHEBI:16412", "na"],
        "experimental_condition": ["lipopolysaccharide", "lipopolysaccharide", "na"],
    }
    cond_fp = build_facet_pairs(cond, list(cond), {}, {})
    assert_true(
        cond_fp["obs"]["experimental_condition_ontology_term_id"]["pairs"] == [
            {"id": "CHEBI:16412", "label": "lipopolysaccharide", "n_cells": 2},
            {"id": "na", "label": "na", "n_cells": 1},
        ],
        "facet_pairs count experimental_condition",
    )
    no_label_col = build_facet_pairs({"tissue_ontology_term_id": ["UBERON:0002048"] * 2}, ["tissue_ontology_term_id"], {}, {})
    assert_true(
        no_label_col["obs"]["tissue_ontology_term_id"]["pairs"]
        == [{"id": "UBERON:0002048", "label": None, "n_cells": 2}],
        "facet_pairs cover a missing label column",
    )
    combo_obs = {
        "assay_ontology_term_id": ["EFO:0009899", "EFO:0009899", "EFO:0008931", "EFO:0009899"],
        "suspension_type": ["cell", "cell", "nucleus", None],
        "tissue_type": ["tissue"] * 4,
    }
    combos = build_obs_combinations(combo_obs, list(combo_obs))
    assert_true(
        combos["assay_suspension"] == {
            "columns": ["assay_ontology_term_id", "suspension_type"],
            "rows": [["EFO:0009899", "cell", 2], ["EFO:0008931", "nucleus", 1], ["EFO:0009899", None, 1]],
        },
        "obs combinations keep per-cell tuples with counts",
    )
    assert_true("tissue_context" not in combos, "combination groups need at least two present columns")
    many, cut = truncate_unique([str(i) for i in range(5)] + ["0"], max_n=3)
    assert_true(many == ["0", "1", "2"] and cut, "truncate_unique flags a cut list")
    few, cut = truncate_unique(["a", "b", "a"], max_n=3)
    assert_true(few == ["a", "b"] and not cut, "truncate_unique keeps short lists whole")
    import tempfile
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / "uns_raw.h5ad"
        with h5py.File(path, "w") as h:
            uns_g = h.create_group("uns")
            uns_g.create_dataset("batch_condition", data=np.array(["donor_id", "batch"], dtype=object), dtype=h5py.string_dtype())
            uns_g.create_dataset("title", data="A title")
            uns_g.create_dataset("citation", data="")
            uns_g.create_dataset("cell_type_colors", data=np.array([b"#ff0000", b"blue"]))
            uns_g.create_group("empty_group")
            obs_g = h.create_group("obs")
            cat = obs_g.create_group("cell_type")
            cat.attrs["encoding-type"] = "categorical"
            cat.create_dataset("categories", data=np.array(["B cell", "T cell", "NK cell"], dtype=object), dtype=h5py.string_dtype())
            cat.create_dataset("codes", data=np.array([0, 1, 0], dtype=np.int8))
            h.create_dataset("var/_index", data=np.array(["G1", "G2"], dtype=object), dtype=h5py.string_dtype())
            h.create_dataset("raw/var/_index", data=np.array(["G1", "G2"], dtype=object), dtype=h5py.string_dtype())
            h.create_dataset("raw/var/feature_is_filtered", data=np.array([False, False]))
        with h5py.File(path, "r") as h:
            entries = describe_uns_entries(h["uns"])
            assert_true(entries["batch_condition"] == {"kind": "array", "size": 2, "shape": [2], "dtype": "object", "values": ["donor_id", "batch"]}, "uns string list keeps values")
            assert_true(entries["title"] == {"kind": "scalar", "size": 1, "utf8": True}, "uns scalar entry")
            assert_true(entries["citation"]["size"] == 0, "blank uns scalar has size 0")
            assert_true(entries["empty_group"] == {"kind": "group", "size": 0}, "empty uns group")
            assert_true(entries["cell_type_colors"]["values"] == ["#ff0000", "blue"], "fixed-width strings decoded")
            counts = build_obs_category_counts(h["obs"], {"cell_type": ["B cell", "T cell", "B cell"]}, list(entries))
            assert_true(counts == {"cell_type": {"n_categories": 3, "categorical": True}}, "category count includes unused categories")
            raw = describe_raw(h, ["G1", "G2"])
            assert_true(raw["var"]["index_matches_var"] and raw["var"]["column_names"] == ["feature_is_filtered"], "raw.var described")
            assert_true(not raw["x_present"], "raw without X")
            assert_true(describe_raw(h, ["G1", "G3"])["var"]["index_matches_var"] is False, "raw index mismatch detected")
        run_raw_var_self_tests(Path(tmp), assert_true)
        # uns scalars keep their stored type ("integer" / "string"); for ensembl_release the validator accepts a
        # release number as an int or a digit str, and a genebuild date as a str. ASAP's parse writes Loom
        # /attrs/ensembl_release as an int64 scalar and older fixes wrote a length-1 str dataset.
        typed_loom = Path(tmp) / "typed.loom"
        with h5py.File(typed_loom, "w") as h:
            h.create_dataset("matrix", data=np.zeros((2, 3), dtype=np.float32))
            h.create_dataset("attrs/ensembl_release", data=np.int64(115))
            h.create_dataset("attrs/ensembl_assembly", data=np.array(["GRCh38.p14"], dtype=object), dtype=h5py.string_dtype())
        loom_uns = parse_file(typed_loom)["uns"]
        assert_true(loom_uns["ensembl_release"] == {"type": "integer", "value": 115}, f"Loom int attr typed: {loom_uns}")
        assert_true(loom_uns["ensembl_assembly"] == {"type": "string", "value": "GRCh38.p14"}, "Loom str attr typed")
        typed_h5ad = Path(tmp) / "typed.h5ad"
        with h5py.File(typed_h5ad, "w") as h:
            h.create_dataset("uns/ensembl_release", data="115", dtype=h5py.string_dtype())
            h.create_dataset("uns/genebuild", data="2023_03", dtype=h5py.string_dtype())
        h5ad_uns = parse_file(typed_h5ad)["uns"]
        assert_true(h5ad_uns["ensembl_release"] == {"type": "string", "value": "115"}, "a str release stays a str")
        assert_true(h5ad_uns["genebuild"]["type"] == "string", "a genebuild date is a str")
        # analysis_pipeline must be UTF-8 (schema_analysis_json.md); values are decoded leniently, so the stored
        # bytes are checked strictly and recorded in the uns entry, for .h5ad uns and Loom /attrs alike.
        bad_json = b'{"schema_version": "7.1.0", "pipeline": "caf\xe9"}'
        for suffix, group_name in ((".h5ad", "uns"), (".loom", "attrs")):
            utf8_path = Path(tmp) / f"utf8{suffix}"
            with h5py.File(utf8_path, "w") as h:
                if suffix == ".loom":
                    h.create_dataset("matrix", data=np.zeros((2, 3), dtype=np.float32))
                grp = h.create_group(group_name)
                grp.create_dataset("analysis_pipeline", data=bad_json, dtype=h5py.string_dtype())
                grp.create_dataset("title", data="Caf\u00e9 cells", dtype=h5py.string_dtype())
                grp.create_dataset("citation", data=np.array([b"\xff"]))
                grp.create_dataset("ensembl_release", data=np.int64(115))
            entries = parse_file(utf8_path)["file_inventory"]["uns"]["entries"]
            assert_true(entries["analysis_pipeline"]["utf8"] is False, f"invalid UTF-8 recorded ({suffix}): {entries}")
            assert_true(entries["title"]["utf8"] is True, f"valid UTF-8 recorded ({suffix})")
            assert_true(entries["citation"]["utf8"] is False, f"fixed-width bytes checked ({suffix})")
            assert_true("utf8" not in entries["ensembl_release"], f"no utf8 flag for a number ({suffix})")
        assert_true(utf8_valid("\udcff") is False and utf8_valid("ok") is True, "lone surrogates are not UTF-8")
        assert_true(utf8_valid(np.array([b"a", b"b"])) is None and utf8_valid(np.int64(1)) is None, "utf8 only for one string")
        spatial_path = Path(tmp) / "spatial.h5ad"
        with h5py.File(spatial_path, "w") as h:
            sp = h.create_group("uns/spatial")
            sp.create_dataset("is_single", data=False)
            sp.create_dataset("coordinate_unit", data="micrometer")
            sp.create_group("libA")
            cell = sp.create_group("libB/segmentation/cell")
            cell.create_dataset("segment_id", data=np.array(["s1", "s2"], dtype=object), dtype=h5py.string_dtype())
            cell.create_group("metadata").create_dataset("method", data="Cellpose")
        with h5py.File(spatial_path, "r") as h:
            ext = build_nested_extension(h, "uns/spatial", include_groups=True)
            assert_true(
                ext["groups"] == ["libA", "libB", "libB/segmentation", "libB/segmentation/cell", "libB/segmentation/cell/metadata"],
                "spatial extension lists nested groups (empty libraries included)",
            )
            assert_true("groups" not in (build_nested_extension(h, "uns/spatial") or {}), "groups only on request")
            summary = summarize_segment_ids(h, "uns/spatial", {
                "spatial_library_id": ["libA", "libA", "libB", "libB", "libB", "libB"],
                "segment_id": ["na", "x1", "s1", "s1", "s3", "na"],
            })
            assert_true(
                summary["libraries"]["libA"] == {
                    "n_obs": 2, "n_na": 1, "n_duplicated": 0, "duplicated_examples": [],
                    "n_unknown": 1, "unknown_examples": ["x1"], "segmentation": False,
                },
                "segment_id outside a segmented library is unknown",
            )
            assert_true(
                summary["libraries"]["libB"] == {
                    "n_obs": 4, "n_na": 1, "n_duplicated": 1, "duplicated_examples": ["s1"],
                    "n_unknown": 1, "unknown_examples": ["s3"], "segmentation": True,
                },
                "segment_id duplicates and unknown values per library",
            )
            assert_true(summarize_segment_ids(h, "uns/spatial", {"segment_id": ["na"]}) is None, "segment summary needs both columns")
        run_input_guard_self_tests(Path(tmp), assert_true)
        run_zarr_self_tests(Path(tmp), assert_true)
        run_h5mu_self_tests(Path(tmp), assert_true)
        run_matrix_self_tests(Path(tmp), assert_true)
        run_segmentation_self_tests(Path(tmp), assert_true)
        run_obs_dtype_self_tests(Path(tmp), assert_true)
        run_obs_values_self_tests(Path(tmp), assert_true)
    assert_true(normalize_hwc_shape((1820, 2000, 3)) == (1820, 2000, 3), "preserves HWC image shape")
    assert_true(normalize_hwc_shape((3, 1820, 2000)) == (1820, 2000, 3), "converts CHW image shape to HWC")

    if errors:
        print("FAILED:")
        for err in errors:
            print(f"  {err}")
        sys.exit(1)
    print("All self-tests passed.")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("input", nargs="?", help="Input .h5ad or .loom file, or 'test'")
    parser.add_argument("fixture", nargs="?", help="Optional fixture path when input is 'test'")
    parser.add_argument("--output", "-o", dest="output", help="Output JSON path")
    args = parser.parse_args()

    if args.input == "test":
        fixture = Path(args.fixture) if args.fixture else None
        run_self_tests(fixture)
        return 0

    if not args.input:
        parser.error("Usage: python3 scfair_loom_h5ad_extract_parser.py <file> [--output path.json]")

    input_path = Path(args.input)
    if not input_path.exists():
        print(f"File not found: {input_path}", file=sys.stderr)
        return 1

    output_path = input_path.with_name(input_path.stem + "_extract.json")
    if args.output:
        output_path = Path(args.output)

    extract = to_json_safe(parse_file(input_path))
    output_path.parent.mkdir(parents=True, exist_ok=True)
    with output_path.open("w") as fh:
        json.dump(extract, fh, indent=2)
        fh.write("\n")
    print(f"Wrote {output_path}")
    return 0


if __name__ == "__main__":
    sys.exit(main_safe())
