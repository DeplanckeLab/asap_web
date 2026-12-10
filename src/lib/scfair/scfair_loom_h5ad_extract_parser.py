#!/usr/bin/env python3
"""Parse H5AD or Loom files into minimal extract JSON (extraction only, no checks).

Output matches src/config/scfair/minimal_extract_spec.json.

Usage:
  python3 scripts/scfair_loom_h5ad_extract_parser.py path/to/file.h5ad
  python3 scripts/scfair_loom_h5ad_extract_parser.py path/to/file.loom --output tmp/extract.json
  python3 scripts/scfair_loom_h5ad_extract_parser.py test [path/to/fixture.h5ad]
"""

from __future__ import annotations

import argparse
import json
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
]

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


def is_string_dtype(dtype: np.dtype) -> bool:
    return h5py.check_string_dtype(dtype) is not None or dtype.kind in ("S", "U")


def decode_attr(value: Any) -> Any:
    if isinstance(value, bytes):
        return value.decode("utf-8", "replace")
    if isinstance(value, np.ndarray):
        return [decode_attr(v) for v in value.tolist()]
    return value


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
    counts: dict[str, int] = {}
    for raw in values:
        if raw is None:
            continue
        val = str(raw).strip()
        if val:
            counts[val] = counts.get(val, 0) + 1
    return [{"value": val, "n_cells": n} for val, n in counts.items()]


def var_column(per_feature_values: list[str]) -> dict[str, Any]:
    return {"per_feature_values": per_feature_values}


def paired_block(label_field: str, pairs: list[dict[str, str]]) -> dict[str, Any]:
    return {"label_field": label_field, "pairs": pairs}


def array_meta(shape: tuple | list, dtype: str, has_inf: bool = False, has_nan: bool = False) -> dict[str, Any]:
    return {
        "type": "array",
        "shape": [int(s) for s in shape],
        "dtype": dtype,
        "has_inf": bool(has_inf),
        "has_nan": bool(has_nan),
    }


def normalize_hwc_shape(shape: tuple[int, ...]) -> tuple[int, ...]:
    """Return height x width x channels for 3D image arrays.

    H5AD spatial images are stored as HWC. Only transpose channels-first CHW arrays.
    """
    if len(shape) == 3 and shape[0] in (3, 4):
        return (shape[1], shape[2], shape[0])
    return shape


def truncate_unique(values: list[str | None], max_n: int = MAX_DISTINCT) -> tuple[list[str], bool]:
    """Distinct non-blank values in first-seen order, and whether max_n cut the list short."""
    seen: set[str] = set()
    out: list[str] = []
    for raw in values:
        if raw is None:
            continue
        val = str(raw).strip()
        if not val or val in seen:
            continue
        if len(out) >= max_n:
            return out, True
        seen.add(val)
        out.append(val)
    return out, False


def build_obs_combinations(obs_series: dict[str, list[str | None]], obs_cols: list[str]) -> dict[str, Any]:
    """Distinct per-cell tuples for each OBS_COMBINATIONS group with at least two present columns.

    Rows are [value_1, ..., value_n, n_cells] in the order of "columns"; a blank or missing cell
    value is null. Rows are sorted by decreasing n_cells.
    """
    out: dict[str, Any] = {}
    for name, wanted in OBS_COMBINATIONS.items():
        columns = [col for col in wanted if col in obs_cols and obs_series.get(col)]
        if len(columns) < 2:
            continue
        series = [obs_series[col] for col in columns]
        n = min(len(values) for values in series)
        counts: dict[tuple, int] = {}
        truncated = False
        for i in range(n):
            key = tuple(
                (str(values[i]).strip() or None) if values[i] is not None else None
                for values in series
            )
            if key not in counts and len(counts) >= MAX_COMBINATION_ROWS:
                truncated = True
                continue
            counts[key] = counts.get(key, 0) + 1
        if not counts:
            continue
        rows = [list(key) + [n_cells] for key, n_cells in sorted(counts.items(), key=lambda kv: -kv[1])]
        block: dict[str, Any] = {"columns": columns, "rows": rows}
        if truncated:
            block["truncated"] = True
        out[name] = block
    return out


def read_h5py_raw_items(node: h5py.Dataset | h5py.Group) -> list[Any] | None:
    if isinstance(node, h5py.Dataset):
        raw = node[()]
    elif isinstance(node, h5py.Group):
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
    if isinstance(categories_node, h5py.Dataset):
        raw = categories_node[()]
        if isinstance(raw, np.ndarray):
            items = raw.tolist()
        elif isinstance(raw, (list, tuple)):
            items = list(raw)
        else:
            items = [raw]
        return [decode_obs_value(v) for v in items]

    if isinstance(categories_node, h5py.Group):
        enc = decode_attr(categories_node.attrs.get("encoding-type", ""))
        if enc in STRING_ARRAY_ENCODINGS and "values" in categories_node:
            return read_h5py_encoded_string_series(categories_node, enc)
    return []


def read_string_series(group: h5py.Group, key: str) -> list[str | None]:
    if key not in group:
        return []
    node = group[key]
    if isinstance(node, h5py.Dataset):
        raw = node[()]
        if isinstance(raw, np.ndarray):
            items = raw.tolist()
        elif isinstance(raw, (list, tuple)):
            items = list(raw)
        else:
            items = [raw]
        return [decode_obs_value(v) for v in items]

    if isinstance(node, h5py.Group):
        enc = decode_attr(node.attrs.get("encoding-type", ""))
        if enc == "categorical" and "codes" in node and "categories" in node:
            codes = node["codes"][()]
            cats = read_h5py_category_values(node["categories"])
            code_list = codes.tolist() if isinstance(codes, np.ndarray) else list(codes)
            out: list[str | None] = []
            for code in code_list:
                if code is None or code < 0 or code >= len(cats):
                    out.append(None)
                    continue
                out.append(cats[code])
            return out
        if enc in STRING_ARRAY_ENCODINGS and "values" in node:
            return read_h5py_encoded_string_series(node, enc)
    return []


def read_dataset_scalar(group: h5py.Group, key: str) -> Any | None:
    if key not in group:
        return None
    node = group[key]
    if not isinstance(node, h5py.Dataset):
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
    datasets count as scalars, as ASAP stores many Loom global attributes that way.
    """
    out: dict[str, Any] = {}
    for key in list_group_columns(group):
        node = group[key]
        if isinstance(node, h5py.Group):
            enc = decode_attr(node.attrs.get("encoding-type", ""))
            if enc in STRING_ARRAY_ENCODINGS and "values" in node:
                values = read_h5py_encoded_string_series(node, enc)
                entry: dict[str, Any] = {"kind": "array", "size": len(values), "dtype": "str"}
                if len(values) <= MAX_UNS_LIST_VALUES:
                    entry["values"] = [v or "" for v in values]
            else:
                entry = {"kind": "group", "size": len(node.keys())}
        elif isinstance(node, h5py.Dataset):
            if node.ndim == 0 or node.size == 1:
                val = read_dataset_scalar(group, key)
                blank = val is None or (isinstance(val, str) and not val.strip())
                entry = {"kind": "scalar", "size": 0 if blank else 1}
            else:
                entry = {"kind": "array", "size": int(node.size), "shape": [int(x) for x in node.shape], "dtype": str(node.dtype)}
                if node.ndim == 1 and node.size <= MAX_UNS_LIST_VALUES and is_string_dtype(node.dtype):
                    entry["values"] = [decode_obs_value(v) or "" for v in node[()].tolist()]
        else:
            continue
        out[key] = entry
    return out


def obs_category_count(group: h5py.Group, key: str, series: list[str | None] | None) -> dict[str, Any] | None:
    """Number of categories of an obs column (anndata cat.categories.size), for {column}_colors.

    Categorical columns report their declared categories, unused ones included; other columns
    (e.g. Loom col_attrs) report their distinct non-blank values.
    """
    if key not in group:
        return None
    node = group[key]
    if isinstance(node, h5py.Group) and decode_attr(node.attrs.get("encoding-type", "")) == "categorical" and "categories" in node:
        return {"n_categories": len(read_h5py_category_values(node["categories"])), "categorical": True}
    if series is None:
        return None
    return {"n_categories": len({v for v in series if v is not None and str(v).strip()}), "categorical": False}


def build_obs_category_counts(
    group: h5py.Group | None,
    obs_series: dict[str, list[str | None]],
    uns_keys: list[str],
) -> dict[str, Any]:
    out: dict[str, Any] = {}
    if group is None:
        return out
    for key in uns_keys:
        if not key.endswith(COLORS_SUFFIX):
            continue
        column = key[: -len(COLORS_SUFFIX)]
        info = obs_category_count(group, column, obs_series.get(column))
        if info is not None:
            out[column] = info
    return out


def describe_raw(f: h5py.File, var_index: list[str] | None) -> dict[str, Any]:
    """AnnData raw: whether it exists, raw.var columns, and whether its index equals var's."""
    if "raw" not in f or not isinstance(f["raw"], h5py.Group):
        return {"present": False}
    raw = f["raw"]
    out: dict[str, Any] = {"present": True, "x_present": "X" in raw}
    if "var" in raw and isinstance(raw["var"], h5py.Group):
        raw_index = resolve_var_index_series(raw["var"])
        out["var"] = {
            "column_names": dataframe_stored_column_names(raw["var"]),
            "n_vars": len(raw_index) if raw_index is not None else None,
            "index_matches_var": raw_index is not None and var_index is not None and raw_index == var_index,
        }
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

    if isinstance(x, h5py.Dataset) and len(x.shape) >= 2:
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


def read_obsm_array_meta(obsm_group: h5py.Group, key: str) -> dict[str, Any] | None:
    if key not in obsm_group:
        return None
    node = obsm_group[key]
    if isinstance(node, h5py.Group):
        enc = decode_attr(node.attrs.get("encoding-type", ""))
        if enc in ("array", "dense_array") and "data" in node:
            data = np.asarray(node["data"][()])
            has_inf, has_nan = array_stats(data)
            return array_meta(data.shape, str(data.dtype), has_inf, has_nan)
        return None
    if isinstance(node, h5py.Dataset):
        data = np.asarray(node[()])
        has_inf, has_nan = array_stats(data)
        return array_meta(data.shape, str(data.dtype), has_inf, has_nan)
    return None


def read_col_embedding_meta(f: h5py.File, path: str) -> dict[str, Any] | None:
    if path not in f:
        return None
    node = f[path]
    if not isinstance(node, h5py.Dataset):
        return None
    data = np.asarray(node[()])
    if data.ndim == 0:
        return None
    has_inf, has_nan = array_stats(data)
    return array_meta(data.shape, str(data.dtype), has_inf, has_nan)


def walk_nested_extension(
    group: h5py.Group, prefix_parts: list[str], scalars: dict, arrays: dict, groups: list | None = None
) -> None:
    for key in group.keys():
        node = group[key]
        rel = "/".join(prefix_parts + [key])
        if isinstance(node, h5py.Group):
            if groups is not None:
                groups.append(rel)
            walk_nested_extension(node, prefix_parts + [key], scalars, arrays, groups)
            continue
        if not isinstance(node, h5py.Dataset):
            continue
        if node.ndim == 0:
            val = node[()]
            if isinstance(val, bytes):
                val = val.decode("utf-8", "replace")
            scalars[rel] = uns_scalar(val)
        else:
            shape = normalize_hwc_shape(tuple(int(s) for s in node.shape))
            has_inf = has_nan = False
            if node.size > 0 and np.issubdtype(node.dtype, np.floating):
                sample = np.asarray(node[()])
                has_inf, has_nan = array_stats(sample)
            meta = array_meta(shape, str(node.dtype), has_inf, has_nan)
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
    if not isinstance(root, h5py.Group):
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
    if spatial_root not in f or not isinstance(f[spatial_root], h5py.Group):
        return out
    for library_id, node in f[spatial_root].items():
        if not isinstance(node, h5py.Group) or "segmentation" not in node:
            continue
        segmentation = node["segmentation"]
        ids: set[str] = set()
        if isinstance(segmentation, h5py.Group):
            for compartment in segmentation.values():
                if isinstance(compartment, h5py.Group):
                    ids.update(v for v in read_string_series(compartment, "segment_id") if v is not None)
        out[library_id] = ids
    return out


def summarize_segment_ids(
    f: h5py.File, spatial_root: str, obs_series: dict[str, list[str | None]]
) -> dict[str, Any] | None:
    """obs['segment_id'] per obs['spatial_library_id'] value, against the segment_id arrays of that
    library's segmentation: duplicated values (other than "na") and values that are not a segment
    of the library (a library without segmentation allows only "na"). Uncapped counts, a few
    examples. None unless both obs columns are present."""
    libraries = obs_series.get("spatial_library_id")
    segments = obs_series.get("segment_id")
    if not libraries or not segments or len(libraries) != len(segments):
        return None
    known = read_segmentation_ids(f, spatial_root)
    per_library: dict[str, dict[str, Any]] = {}
    seen: dict[tuple[str, str], int] = {}
    for library_raw, segment_raw in zip(libraries, segments):
        library_id = library_raw or ""
        segment = (segment_raw or "").strip()
        entry = per_library.setdefault(library_id, {
            "n_obs": 0, "n_na": 0, "n_duplicated": 0, "duplicated_examples": [],
            "n_unknown": 0, "unknown_examples": [], "segmentation": library_id in known,
        })
        entry["n_obs"] += 1
        if segment == "na":
            entry["n_na"] += 1
            continue
        key = (library_id, segment)
        seen[key] = seen.get(key, 0) + 1
        if seen[key] == 2:
            entry["n_duplicated"] += 1
            if len(entry["duplicated_examples"]) < SEGMENT_ID_EXAMPLES:
                entry["duplicated_examples"].append(segment)
        if seen[key] == 1 and segment not in known.get(library_id, ()):
            entry["n_unknown"] += 1
            if len(entry["unknown_examples"]) < SEGMENT_ID_EXAMPLES:
                entry["unknown_examples"].append(segment)
    return {"libraries": per_library}


def store_obs_label_pairs(
    obs_series: dict[str, list[str | None]],
    id_field: str,
    label_field: str,
) -> dict[str, Any] | None:
    """Return every distinct {id, label} pair with the number of cells carrying it.

    Not capped: these are the ontology facets (cell type, tissue, ...) that downstream
    catalogs index, and large atlases can carry well over a few hundred values.
    """
    ids = obs_series.get(id_field)
    labels = obs_series.get(label_field)
    if not ids or not labels or len(ids) != len(labels):
        return None
    counts: dict[tuple[str, str], int] = {}
    for id_val, label_val in zip(ids, labels):
        if not id_val or not label_val:
            continue
        key = (str(id_val), str(label_val))
        counts[key] = counts.get(key, 0) + 1
    if not counts:
        return None
    pairs = [{"id": id_val, "label": label_val, "n_cells": n} for (id_val, label_val), n in counts.items()]
    return paired_block(label_field, pairs)


def paired_obs_column_names(paired_obs: dict[str, Any]) -> set[str]:
    names: set[str] = set()
    for id_field, block in paired_obs.items():
        names.add(id_field)
        names.add(block["label_field"])
    return names


def build_paired_obs(obs_series: dict[str, list[str | None]], obs_cols: list[str]) -> dict[str, Any]:
    paired: dict[str, Any] = {}
    for id_field, label_field in LABEL_PAIRS_OBS.items():
        if id_field not in obs_cols or label_field not in obs_cols:
            continue
        block = store_obs_label_pairs(obs_series, id_field, label_field)
        if block:
            paired[id_field] = block
    return paired


def build_obs_columns(
    obs_series: dict[str, list[str | None]],
    obs_cols: list[str],
    paired_obs: dict[str, Any],
) -> dict[str, Any]:
    skip = paired_obs_column_names(paired_obs)
    columns: dict[str, Any] = {}
    for col in obs_cols:
        if col in skip or col not in SCHEMA_OBS_FIELDS:
            continue
        series = obs_series.get(col)
        if not series:
            continue
        distinct, truncated = truncate_unique(series)
        if distinct:
            columns[col] = obs_column(distinct)
            if truncated:
                columns[col]["truncated"] = True
            if col in COUNTED_OBS_FIELDS:
                columns[col]["value_counts"] = value_counts(series)
    return columns


def build_var_columns(var_series: dict[str, list[str | None]], var_cols: list[str]) -> dict[str, Any]:
    columns: dict[str, Any] = {}
    for col in var_cols:
        if col not in SCHEMA_VAR_FIELDS:
            continue
        series = var_series.get(col)
        if not series:
            continue
        columns[col] = var_column([str(v) if v is not None else "" for v in series])
    return columns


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
    obs_series: dict[str, list[str | None]],
    id_field: str,
    label_field: str,
    id_only: bool,
) -> list[dict[str, Any]]:
    """Count {id, label} pairs per cell. With id_only, keep only rows that have an ID but no
    label (label None); otherwise keep every row with an ID. Rows without an ID are dropped."""
    ids = obs_series.get(id_field)
    if not ids:
        return []
    labels = obs_series.get(label_field)
    if labels is not None and len(labels) != len(ids):
        labels = None
    counts: dict[tuple[str, str | None], int] = {}
    for i, id_val in enumerate(ids):
        id_str = str(id_val).strip() if id_val is not None else ""
        if not id_str:
            continue
        label_val = labels[i] if labels is not None else None
        label_str = (str(label_val).strip() if label_val is not None else "") or None
        if id_only and label_str is not None:
            continue
        key = (id_str, label_str)
        counts[key] = counts.get(key, 0) + 1
    return [{"id": i, "label": l, "n_cells": n} for (i, l), n in counts.items()]


def build_facet_pairs(
    obs_series: dict[str, list[str | None]],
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


def resolve_var_index_series(var_group: h5py.Group) -> list[str] | None:
    for idx_key in ("_index", "index"):
        if idx_key not in var_group:
            continue
        series = read_string_series(var_group, idx_key)
        if series:
            return [str(v) if v is not None else "" for v in series]

    index_attr = var_group.attrs.get("_index")
    if index_attr is not None:
        if isinstance(index_attr, bytes):
            index_attr = index_attr.decode("utf-8", "replace")
        col_name = str(index_attr)
        if col_name in var_group:
            series = read_string_series(var_group, col_name)
            if series:
                return [str(v) if v is not None else "" for v in series]
    return None


def assemble_extract(parsed: dict[str, Any]) -> dict[str, Any]:
    doc = {
        "specification": SPEC_REFERENCE,
        "source_url": parsed["source_url"],
        "format": parsed["format"],
        "extracted_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    }
    rest = {k: v for k, v in parsed.items() if k not in {"source_url", "format"}}
    return {**doc, **rest}


def parse_h5ad(file_path: Path) -> dict[str, Any]:
    with h5py.File(file_path, "r") as f:
        obs_cols = dataframe_stored_column_names(f["obs"]) if "obs" in f else []
        var_cols = dataframe_stored_column_names(f["var"]) if "var" in f else []
        uns_keys = list_group_columns(f["uns"]) if "uns" in f else []

        dims = read_matrix_dims_h5ad(f)
        n_obs = dims["n_obs"]
        n_vars = dims["n_vars"]
        matrix_encoding = dims["encoding"]
        declared_obs = read_obs_declared_columns(f)
        groups_present = top_level_groups(f, ["obs", "var", "X", "uns", "obsm"])

        obs_series: dict[str, list[str | None]] = {}
        if "obs" in f:
            for col in obs_cols:
                series = read_string_series(f["obs"], col)
                if series:
                    obs_series[col] = series

        paired_obs = build_paired_obs(obs_series, obs_cols)
        obs_columns = build_obs_columns(obs_series, obs_cols, paired_obs)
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
        obs_category_counts = build_obs_category_counts(f["obs"] if "obs" in f else None, obs_series, uns_keys)

        var_series: dict[str, list[str | None]] = {}
        if "var" in f:
            for col in var_cols:
                series = read_string_series(f["var"], col)
                if series:
                    var_series[col] = series
        var_columns = build_var_columns(var_series, var_cols)

        var_index = None
        var_index_series = None
        if "var" in f:
            var_index_series = resolve_var_index_series(f["var"])
            if var_index_series:
                var_index = var_column(var_index_series)
        raw_doc = describe_raw(f, var_index_series)

        obsm_keys = list(f["obsm"].keys()) if "obsm" in f else []
        obsm: dict[str, Any] = {}
        if "obsm" in f:
            for key in obsm_keys:
                meta = read_obsm_array_meta(f["obsm"], key)
                if meta:
                    obsm[key] = meta

        extensions: dict[str, Any] = {}
        spatial = build_nested_extension(f, "uns/spatial", include_groups=True)
        if spatial:
            extensions["spatial"] = spatial
        segment_ids = summarize_segment_ids(f, "uns/spatial", obs_series)
        perturb = build_nested_extension(f, "uns/genetic_perturbations")
        if perturb:
            extensions["genetic_perturbations"] = perturb

        matrix_inventory: dict[str, Any] = {"n_obs": n_obs, "n_vars": n_vars}
        if matrix_encoding:
            matrix_inventory["encoding"] = str(matrix_encoding)

        obs_inventory: dict[str, Any] = {"column_names": obs_cols}
        if declared_obs:
            obs_inventory["declared_column_names"] = declared_obs
        if obs_category_counts:
            obs_inventory["category_counts"] = obs_category_counts

        var_doc: dict[str, Any] = {"columns": var_columns}
        if var_index is not None:
            var_doc["index"] = var_index

        return {
            "source_url": str(file_path.resolve()),
            "format": "h5ad",
            "file_inventory": {
                "matrix": matrix_inventory,
                "structure": {"groups_present": groups_present},
                "obs": obs_inventory,
                "var": {"column_names": var_cols},
                "uns": {"top_level_keys": uns_keys, "entries": uns_entries},
                "obsm": {"keys": obsm_keys},
            },
            "raw": raw_doc,
            "uns": uns,
            "paired_fields": {"obs": paired_obs, "uns": paired_uns},
            "facet_pairs": facet_pairs,
            "obs": {
                "columns": obs_columns,
                "combinations": obs_combinations,
                **({"segment_ids": segment_ids} if segment_ids else {}),
            },
            "var": var_doc,
            "extensions": extensions or None,
            "obsm": obsm or None,
        }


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

        obs_series: dict[str, list[str | None]] = {}
        if "col_attrs" in f:
            for col in col_attrs:
                series = read_string_series(f["col_attrs"], col)
                if series:
                    obs_series[col] = series

        paired_obs = build_paired_obs(obs_series, col_attrs)
        obs_columns = build_obs_columns(obs_series, col_attrs, paired_obs)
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
        segment_ids = summarize_segment_ids(f, "attrs/spatial", obs_series)
        perturb_ext = build_nested_extension(f, "attrs/genetic_perturbations")
        if perturb_ext:
            extensions["genetic_perturbations"] = perturb_ext

        var_series: dict[str, list[str | None]] = {}
        if "row_attrs" in f:
            for col in row_attrs:
                series = read_string_series(f["row_attrs"], col)
                if series:
                    var_series[col] = series
        var_columns = build_var_columns(var_series, row_attrs)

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

        return {
            "source_url": str(file_path.resolve()),
            "format": "loom",
            "file_inventory": {
                "matrix": {"n_obs": n_obs, "n_vars": n_vars},
                "structure": {
                    "groups_present": groups_present,
                    "anndata_mapping_present": bool(anndata_mapping_present),
                },
                "obs": {"column_names": col_attrs, **({"category_counts": obs_category_counts} if obs_category_counts else {})},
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
                **({"segment_ids": segment_ids} if segment_ids else {}),
            },
            "var": var_doc,
            "extensions": extensions or None,
            "obsm": None,
            "col_embeddings": col_embeddings or None,
        }


def parse_file(file_path: Path) -> dict[str, Any]:
    ext = file_path.suffix.lower()
    if ext == ".h5ad":
        parsed = parse_h5ad(file_path)
    elif ext == ".loom":
        parsed = parse_loom(file_path)
    else:
        raise ValueError(f"Unsupported extension: {ext} (expected .h5ad or .loom)")
    return assemble_extract(parsed)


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
            assert_true(entries["title"] == {"kind": "scalar", "size": 1}, "uns scalar entry")
            assert_true(entries["citation"]["size"] == 0, "blank uns scalar has size 0")
            assert_true(entries["empty_group"] == {"kind": "group", "size": 0}, "empty uns group")
            assert_true(entries["cell_type_colors"]["values"] == ["#ff0000", "blue"], "fixed-width strings decoded")
            counts = build_obs_category_counts(h["obs"], {"cell_type": ["B cell", "T cell", "B cell"]}, list(entries))
            assert_true(counts == {"cell_type": {"n_categories": 3, "categorical": True}}, "category count includes unused categories")
            raw = describe_raw(h, ["G1", "G2"])
            assert_true(raw["var"]["index_matches_var"] and raw["var"]["column_names"] == ["feature_is_filtered"], "raw.var described")
            assert_true(not raw["x_present"], "raw without X")
            assert_true(describe_raw(h, ["G1", "G3"])["var"]["index_matches_var"] is False, "raw index mismatch detected")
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
    sys.exit(main())
