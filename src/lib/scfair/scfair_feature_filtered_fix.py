#!/usr/bin/env python3
"""Computes var feature_is_filtered of an ASAP project loom from its matrices and writes it (compliance fix form,
"Compute from X and raw.X"; ComplianceComputedFixJob runs it in the asap_run container).

schema.md feature_is_filtered, with raw.X: a feature flagged True MUST have only zeros in X, and a feature with only
zeros in X but not in raw.X MUST be flagged True; without raw.X every feature MUST be False. A feature with only zeros
in both matrices may be either: it keeps its current flag. So, per gene of the loom (row of /row_attrs):

    new = zero in X and (not zero in raw.X or currently True)      with raw.X
    new = False                                                     without raw.X

X and raw.X are the Loom datasets that take those AnnData roles (/attrs/anndata_mapping, or the Loom convention:
/matrix is X and there is no raw.X), as for the compliance check: the all-zero genes come from the extractor
(scfair_loom_h5ad_extract_parser.py, next to this script), streamed in chunk-aligned tiles. ASAP's H5AD export copies
/row_attrs/feature_is_filtered to var unchanged.

The matrices are read without the HDF5 file lock (minutes for a large file; reads cannot damage it). The flags are
written afterwards in one short write with the lock (and the --lock-file flock): the current dataset is first moved to --archive-to when given
(the previous Annot kept as .bkp.N), then replaced by "True" / "False" strings, as the other fix form writes.

usage: scfair_feature_filtered_fix.py <file.loom> --field row_attrs/feature_is_filtered --output summary.json
                                      [--archive-to row_attrs/feature_is_filtered.bkp.1] [--lock-file path]
                                      [--dry-run]
       scfair_feature_filtered_fix.py test
"""
from __future__ import annotations

import argparse
import contextlib
import fcntl
import json
import sys
import tempfile
import time
from pathlib import Path
from typing import Any

import h5py
import numpy as np

ERROR_MARKER = "SCFAIR_ERROR: "
# The write waits for an HDF5 file lock held by an ASAP compute run on the same loom (BlockingIOError on open).
WRITE_OPEN_ATTEMPTS = 24
WRITE_OPEN_WAIT_SECONDS = 5
TRUE_VALUES = {"true", "1", "t", "yes"}  # Scfair::SpatialAssayHelper.truthy?
EXAMPLE_LIMIT = 5
INDEX_KEYS = ("Accession", "Gene", "index", "_index")


def extractor_module() -> Any:
    """The metadata extractor, next to this script (ComplianceComputedFixJob installs both)."""
    here = str(Path(__file__).resolve().parent)
    if here not in sys.path:
        sys.path.insert(0, here)
    import scfair_loom_h5ad_extract_parser as extractor  # noqa: PLC0415

    return extractor


def decode(value: Any) -> str:
    return value.decode("utf-8", "replace") if isinstance(value, (bytes, np.bytes_)) else str(value)


def gene_labels(f: h5py.File, n_genes: int) -> list[str] | None:
    rows = f["row_attrs"] if "row_attrs" in f else None
    for key in INDEX_KEYS:
        if rows is not None and key in rows and rows[key].shape == (n_genes,):
            return [decode(v) for v in rows[key][()]]
    return None


def zero_genes(extractor: Any, f: h5py.File, path: str, role: str) -> np.ndarray:
    info = extractor.summarize_loom_matrix(f, path, content=False, features=True)
    if info.get("readable") is False or "zero_feature_indices" not in info:
        raise ValueError(f"{role} ({path}) could not be read: {info.get('error') or 'no summary'}")
    return np.asarray(info["zero_feature_indices"], dtype=np.int64)


def compute(f: h5py.File, field: str) -> dict[str, Any]:
    """The new flags and what changed; reads only."""
    extractor = extractor_module()
    mapping = extractor.read_loom_mapping(f)
    x_path, raw_path, _layers = extractor.loom_matrix_roles(f, mapping)
    if x_path not in f or not extractor.is_array(f[x_path]) or f[x_path].ndim != 2:
        raise ValueError(f"X ({x_path}) is not a 2-D dataset of the loom")
    n_genes = int(f[x_path].shape[0])

    if field in f:
        current_ds = f[field]
        if current_ds.shape != (n_genes,):
            raise ValueError(f"{field} has shape {current_ds.shape}, expected ({n_genes},) (one value per gene)")
        current = np.array([decode(v).strip().lower() in TRUE_VALUES for v in current_ds[()]], dtype=bool)
    else:
        current = np.zeros(n_genes, dtype=bool)

    if raw_path is None:
        new = np.zeros(n_genes, dtype=bool)
        n_zero_x = n_zero_raw = None
    else:
        in_x = np.zeros(n_genes, dtype=bool)
        in_x[zero_genes(extractor, f, x_path, "X")] = True
        in_raw = np.zeros(n_genes, dtype=bool)
        raw_zero = zero_genes(extractor, f, raw_path, "raw.X")
        if f[raw_path].shape[0] != n_genes:
            raise ValueError(f"raw.X ({raw_path}) has {f[raw_path].shape[0]} genes, X has {n_genes}")
        in_raw[raw_zero] = True
        new = in_x & (~in_raw | current)
        n_zero_x, n_zero_raw = int(in_x.sum()), int(in_raw.sum())

    labels = gene_labels(f, n_genes)

    def examples(mask: np.ndarray) -> list[str]:
        rows = np.flatnonzero(mask)[:EXAMPLE_LIMIT]
        return [labels[r] if labels else f"gene {r}" for r in rows]

    set_true = new & ~current
    set_false = current & ~new
    n_true = int(new.sum())
    return {
        "flags": new,
        "summary": {
            "field": field,
            "x_path": x_path,
            "raw_x_path": raw_path,
            "n_genes": n_genes,
            "field_present": field in f,
            "n_zero_x": n_zero_x,
            "n_zero_raw_x": n_zero_raw,
            "n_true_before": int(current.sum()),
            "n_true": n_true,
            "n_set_true": int(set_true.sum()),
            "n_set_false": int(set_false.sum()),
            "set_true_examples": examples(set_true),
            "set_false_examples": examples(set_false),
            # Category counts of the written column (Annot categories_json, as the fix form's read_categories)
            "categories": {k: v for k, v in (("False", n_genes - n_true), ("True", n_true)) if v},
        },
    }


@contextlib.contextmanager
def loom_write_lock(lock_file: Path | None):
    """The flock of ASAP's web-side loom writers (H5DataService.with_loom_write_lock: <loom>.asap_h5_lock), held
    only while the flags are written."""
    if lock_file is None:
        yield
        return
    with open(lock_file, "a+") as handle:
        fcntl.flock(handle, fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(handle, fcntl.LOCK_UN)


def open_for_write(path: Path) -> h5py.File:
    for attempt in range(WRITE_OPEN_ATTEMPTS):
        try:
            return h5py.File(path, "r+")
        except BlockingIOError:
            if attempt == WRITE_OPEN_ATTEMPTS - 1:
                raise RuntimeError("the loom file stays locked by another ASAP process; try again later") from None
            time.sleep(WRITE_OPEN_WAIT_SECONDS)
    raise AssertionError("unreachable")


def write_flags(path: Path, field: str, flags: np.ndarray, archive_to: str | None, lock_file: Path | None = None) -> None:
    with loom_write_lock(lock_file), open_for_write(path) as f:
        if field in f and f[field].shape != flags.shape:
            raise ValueError(f"{field} changed shape while the matrices were read")
        if archive_to and field in f:
            if archive_to in f:
                del f[archive_to]
            f.move(field, archive_to)
        if field in f:
            del f[field]
        values = np.array(["True" if v else "False" for v in flags], dtype=object)
        f.create_dataset(field, data=values, dtype=h5py.string_dtype())


def run(path: Path, field: str, archive_to: str | None, dry_run: bool, lock_file: Path | None = None) -> dict[str, Any]:
    with h5py.File(path, "r", locking=False) as f:
        result = compute(f, field)
    summary = result["summary"]
    summary["archived_to"] = archive_to if archive_to and summary["field_present"] and not dry_run else None
    summary["written"] = not dry_run
    if not dry_run:
        write_flags(path, field, result["flags"], archive_to, lock_file)
    return summary


# ── self-tests ──

def run_self_tests() -> None:
    failures = []

    def check(condition: bool, message: str) -> None:
        if not condition:
            failures.append(message)

    def strings(values: list[str]) -> np.ndarray:
        return np.array(values, dtype=object)

    # 4 genes x 3 cells. raw.X: g0 non-zero, g1 non-zero, g2 zero, g3 non-zero. X: g0 non-zero, g1 zero, g2 zero,
    # g3 zero. Current flags: g0 True (wrong: non-zero in X), g1 False (wrong: zero in X only), g2 True (zero in
    # both: kept), g3 True (right).
    raw = np.array([[1, 0, 2], [0, 3, 0], [0, 0, 0], [5, 0, 0]], dtype=np.float32)
    x = np.array([[0.5, 0, 0.1], [0, 0, 0], [0, 0, 0], [0, 0, 0]], dtype=np.float32)
    mapping = {"x_path": "/layers/X", "raw_x_path": "/matrix", "layers": {}}
    with tempfile.TemporaryDirectory() as tmp:
        def make(name: str, with_mapping: bool = True, flags: list[str] | None = None) -> Path:
            path = Path(tmp) / name
            with h5py.File(path, "w") as h:
                h.create_dataset("matrix", data=raw, chunks=(2, 2))
                h.create_dataset("layers/X", data=x, chunks=(2, 2))
                h.create_group("col_attrs").create_dataset("CellID", data=strings(["c0", "c1", "c2"]),
                                                          dtype=h5py.string_dtype())
                rows = h.create_group("row_attrs")
                rows.create_dataset("Accession", data=strings([f"G{i}" for i in range(4)]), dtype=h5py.string_dtype())
                if flags is not None:
                    rows.create_dataset("feature_is_filtered", data=strings(flags), dtype=h5py.string_dtype())
                attrs = h.create_group("attrs")
                if with_mapping:
                    attrs.create_dataset("anndata_mapping", data=strings([json.dumps(mapping)]),
                                         dtype=h5py.string_dtype())
            return path

        field = "row_attrs/feature_is_filtered"
        path = make("fix.loom", flags=["True", "False", "True", "True"])
        dry = run(path, field, "row_attrs/feature_is_filtered.bkp.1", dry_run=True)
        check(dry["n_set_true"] == 1 and dry["set_true_examples"] == ["G1"], f"zero in X only is set True: {dry}")
        check(dry["n_set_false"] == 1 and dry["set_false_examples"] == ["G0"], f"non-zero in X is set False: {dry}")
        check(dry["n_true"] == 3 and dry["categories"] == {"False": 1, "True": 3}, f"zero in both keeps True: {dry}")
        check(not dry["written"] and dry["archived_to"] is None, "dry run writes nothing")
        with h5py.File(path, "r") as h:
            check([decode(v) for v in h[field][()]] == ["True", "False", "True", "True"], "dry run leaves the file")

        done = run(path, field, "row_attrs/feature_is_filtered.bkp.1", dry_run=False,
                   lock_file=Path(tmp) / "fix.loom.asap_h5_lock")
        with h5py.File(path, "r") as h:
            check([decode(v) for v in h[field][()]] == ["False", "True", "True", "True"],
                  f"flags written: {[decode(v) for v in h[field][()]]}")
            check([decode(v) for v in h["row_attrs/feature_is_filtered.bkp.1"][()]] == ["True", "False", "True", "True"],
                  "previous column kept under --archive-to")
        check(done["written"] and done["archived_to"] == "row_attrs/feature_is_filtered.bkp.1", f"summary: {done}")
        again = run(path, field, None, dry_run=True)
        check(again["n_set_true"] == 0 and again["n_set_false"] == 0, f"a second run changes nothing: {again}")

        # Absent column: every gene starts False; zero in both stays False.
        absent = run(make("absent.loom"), field, "row_attrs/feature_is_filtered.bkp.1", dry_run=False)
        check(absent["n_true"] == 2 and absent["set_true_examples"] == ["G1", "G3"] and absent["archived_to"] is None,
              f"absent column computed: {absent}")

        # No raw.X (no mapping: /matrix is X): every gene False.
        no_raw = run(make("no_raw.loom", with_mapping=False, flags=["True", "False", "True", "False"]), field, None,
                     dry_run=True)
        check(no_raw["raw_x_path"] is None and no_raw["n_true"] == 0 and no_raw["n_set_false"] == 2,
              f"without raw.X every gene is False: {no_raw}")

        # A column of the wrong length is refused, the file left as it was.
        bad = make("bad.loom", flags=["True", "False"])
        try:
            run(bad, field, None, dry_run=False)
            check(False, "a column of the wrong length is refused")
        except ValueError as exc:
            check("expected (4,)" in str(exc), f"wrong length message: {exc}")

    if failures:
        for message in failures:
            print(f"FAIL: {message}", file=sys.stderr)
        raise SystemExit(1)
    print("All self-tests passed.")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("loom", help="Project loom file, or 'test'")
    parser.add_argument("--field", default="row_attrs/feature_is_filtered", help="HDF5 path of the flags")
    parser.add_argument("--archive-to", help="HDF5 path the current flags are moved to before writing")
    parser.add_argument("--output", "-o", help="Output JSON path (default: stdout)")
    parser.add_argument("--dry-run", action="store_true", help="Compute and report, write nothing")
    parser.add_argument("--lock-file", help="flock taken while writing (ASAP: <loom>.asap_h5_lock)")
    args = parser.parse_args()

    if args.loom == "test":
        run_self_tests()
        return 0

    path = Path(args.loom)
    if not path.is_file():
        raise FileNotFoundError(f"loom file not found: {path.name}")
    field = args.field.strip("/")
    if not field.startswith("row_attrs/"):
        raise ValueError("--field must be a /row_attrs dataset")
    archive_to = args.archive_to.strip("/") if args.archive_to else None
    if archive_to and not archive_to.startswith("row_attrs/"):
        raise ValueError("--archive-to must be a /row_attrs dataset")

    summary = run(path, field, archive_to, args.dry_run, Path(args.lock_file) if args.lock_file else None)
    text = json.dumps(summary)
    if args.output:
        Path(args.output).write_text(text)
    else:
        print(text)
    return 0


def main_safe() -> int:
    """main() with failures reported for ComplianceComputedFixJob: a memory error prints "SCFAIR_ERROR: ..."
    (exit 4), any other error its traceback then "SCFAIR_ERROR: <error>" (exit 1)."""
    try:
        return main()
    except MemoryError:
        print(f"{ERROR_MARKER}the file needs more memory than the computation allows", file=sys.stderr)
        return 4
    except Exception as exc:  # noqa: BLE001 (reported to the caller)
        import traceback  # noqa: PLC0415

        traceback.print_exc()
        print(f"{ERROR_MARKER}{type(exc).__name__}: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main_safe())
