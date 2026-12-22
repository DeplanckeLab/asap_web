# Pending Dev Updates

What to run on the dev instance (`/srv/asap2_test`) before a release is promoted to
production. Production then receives the results through `./deploy_production.sh`; what is
left to run on production itself is in [PENDING_PRODUCTION_MIGRATION.md](PENDING_PRODUCTION_MIGRATION.md).

Run each step from `/srv/asap2_test` with `docker compose exec website bin/rake ...`.

Last updated: 2026-12-22

---

## Why most data changes are made on dev only

The `sync` phase of `deploy_production.sh` (`reference_data:steps_std_methods:sync_from_dev`)
copies these tables from dev to production, matching rows by id:

`steps`, `std_methods`, `versions`, `docker_images` (with the asap_run pin `runtime_tag`),
`docker_builds`, `speeds`, `news_items`, `cell_ontologies` (production-only rows are deleted
with their terms), `ontology_term_types`, `upload_types`, `project_types`,
`compliance_schemas`, `statuses`, `tool_types`, `tools`, and the external catalog.

So:

- A task or hand edit that writes only to these tables is run **on dev only**.
- Never edit these tables on production: the next deploy overwrites the rows with dev's.
- Data in other tables (projects, runs, annots, compliance mappings, ontology terms...) is
  not synced: each instance runs its own tasks for it.

## Shared with production

Dev and production run on the same host and share:

| What | Consequence |
|------|-------------|
| The Docker daemon | Rebuilding an asap_run tag production uses changes production at once. Production runs `v8.11` or `v8.12` (one image since 18 December 2026): build new tags only (`v8.13`). |
| The asap_run checkout `/srv/asap_run_new` (`LOCAL_ASAP_RUN_DIR` of both) | Pulling it changes production too: the doublet and H5AD export scripts mounted over the image (`Basic.asap_run_script_overlay_mount_args`) and the `ASAP.jar` that runs ModuleScore in the website container. |
| `/mnt/asap_data/ensembl` | Genome sequence lists loaded from one instance serve both. |

---

## Status on 2026-12-21

| Item | Dev |
|------|-----|
| Migrations, gems | done |
| Steps 1-12 and 14-19 of the production list (February and December) | done, or nothing to do on dev |
| D1 asap_run checkout | done (18 December) |
| D2 asap_run v8.11 image | done (rebuilt 18 December, 15:17 UTC) |
| D3 method definitions | done (18 December; database dumped first to `/data/asap2_test/dumps/asap2_development_20261218_111712.dump`, task output in `d3_reference_data_20261218_114733.log` there) |
| D4 form fixes | done (18 December, `reference_data:module_score_ge_v8_fixes`); edgeR TMM (285) bulk only: done (same task) |
| D5 RAM units and prediction models | units converted (18 December); models: rebuilt from production after its deploy (shared folder) |
| D6 genome sequence lists | one list per assembly: latest of each organism loaded 18 December (1,032 lists), older assemblies loading (log `/data/asap2_test/dumps/d6_genome_sequences_per_assembly_20261218_125441.log`) |
| D8 asap_run v8.12, D9 predictions code | done (18 December, deployed to both instances 23:14) |
| D10-D19 (January release) | to do |

---

## D1 -- Pull the asap_run checkout

```bash
cd /srv/asap_run_new && git pull
```

Brings the asap_run commits of 11-18 December 2026: scaling `--features` (Scanpy), DE
`--log-transform`, PCA and HVG fixes, the doublet threshold, power-law prediction models
(`prediction.tool.2.R`), and `ModuleScore -m mean -indexes_file` in the jar.

This checkout is production's too (see above). The gene-set scores of the visualization run
`java -jar $LOCAL_ASAP_RUN_DIR/ASAP.jar -T ModuleScore` in the website container: the scores
of the project's own gene sets (local collections and manual sets) now call
`ModuleScore -m mean -indexes_file` instead of `ExtractRow` in the asap_run container, and
with an older jar they fail with "The entered model, mean, does not exist". ModuleScore now
runs on 1 million cells (it ran out of memory there).

---

## D2 -- Rebuild asap_run v8.11

```bash
cd /srv/asap2_test && ./build_asap_run.sh 8.11
```

It builds `fabdavid/asap_run:v8.11` from `Dockerfile.v8.11` in `ASAP_RUN_DIR` (default
`/srv/asap_run_new`), pushes that tag, registers the DockerBuild in the development
database and pins dev to it. It never touches production nor the `:v8` / `:latest` tags.
The tag already exists: the script asks before overwriting it and before replacing its
DockerBuild row (`FORCE=1` skips both questions). If production ever runs `v8.11` itself,
it uses the rebuilt image as soon as the build ends, before any test on dev.

The image holds:

- zarr-python 3 outside site-packages, in `/opt/zarr3` (`ASAP_ZARR_PATH`). The scFAIR
  extractor (`lib/scfair/scfair_loom_h5ad_extract_parser.py`) needs it to read
  AnnData-Zarr stores (`.zarr.zip` uploads and file checks), and so do
  preparsing/parsing of `.zarr.zip` uploads.
- openTSNE 1.0.4, for t-SNE from 100,000 cells.
- glmGamPoi 1.22.0 (Bioconductor 3.22), the model fit SCTransform v2 expects. Without
  it, sctransform fitted each gene with MASS, slower, and the runs showed "iteration
  limit reached", "alternation limit reached" and "NaNs produced". SCTransform results
  change very slightly (tested on 120,000 cells: 2,947 of the 3,000 variable genes
  unchanged, per-gene correlation at least 0.9998). Its install line sits after the
  Python packages, so the rebuild does not reinstall the other R packages.
- The scripts that run the v8 single-cell methods on up to about 1 million cells
  (tested on 1,074,610 cells x 30,000 genes).

---

## D3 -- Method definitions (synced to production)

After D2: `scaling_v8_std_methods` adds `--features` to Scaling [Scanpy], and
`de_preview_v8_std_methods` and `markers_v8_std_methods` add `--log-transform` to DE; an
image built before 18 December 2026 rejects both options ("unrecognized arguments").

```bash
docker compose exec website bin/rake reference_data:hvg_v8_std_methods
docker compose exec website bin/rake reference_data:clustering_v8_std_methods
docker compose exec website bin/rake reference_data:tsne_umap_v8_std_methods
docker compose exec website bin/rake reference_data:seurat_tsne_umap_v8_std_methods
docker compose exec website bin/rake reference_data:doublet_v8_std_methods
docker compose exec website bin/rake reference_data:normalization_v8_std_methods
docker compose exec website bin/rake reference_data:pca_v8_std_methods
docker compose exec website bin/rake reference_data:heatmap_v8_std_methods
docker compose exec website bin/rake reference_data:markers_v8_std_methods
docker compose exec website bin/rake reference_data:scaling_v8_std_methods
docker compose exec website bin/rake reference_data:de_preview_v8_std_methods
docker compose exec website bin/rake reference_data:export_h5ad_v8_std_methods
docker compose exec website bin/rake asap:large_dataset_ok_v8_flags
```

`reference_data:export_h5ad_v8_std_methods` gives `loom_to_h5ad` (std_method 385, step 131
`export_h5ad`) the `--dburl` and `--scfair_genes` options of the scFAIR-compliant H5AD export
(asap_web 34b4c81c, asap_run ce62739). Without them the "Save and export scFAIR H5AD" button of
the compliance page stores the gene choice but refuses to start the export. It was missing on
dev until 20 December 2026, so `sync_from_dev` kept copying the old row to production; it was
run on dev and on production that day (`updated: loom_to_h5ad`). Run again, it expects
`unchanged: loom_to_h5ad`.

`reference_data:normalization_v8_std_methods` is run by hand only (no script, deploy step
or other task calls it). Run it in this release: dev's SCTransform row (`seurat_sct`,
std_method 358) does not have the three new parameters yet (18 December 2026). The task only
adds the SCTransform parameters below to that row and keeps everything else; it creates a
method only when no row of that name exists in the v8 normalization step (on dev, all five
exist: `seurat` is the obsolete row 313, which stays obsolete). It expects the output
`created: (none)` and `updated: seurat_sct`.

What the tasks change:

- The tasks also mark the parameters usually left at their defaults (seeds,
  distance metrics, solver options, fit spans...) as `"advanced"`: the forms fold them
  under "More parameters", closed by default. A method's own fields can be flagged the
  same way from the admin std_methods page (`"advanced": true` in `attrs_json`).
- `hvg`: the Seurat vst options Loess span and Clip max now reach Seurat (Clip max
  defaults to `auto`, Seurat's own default); dispersion no longer shows the cutoffs,
  which it ignores, and mvp no longer shows the number of bins. mvp shows its mean and
  dispersion cutoffs unfolded: they decide which genes it keeps. The three Scanpy methods
  get a "Number of top genes" field (`--n_top_genes`, default 2,000) and now pass `-o`:
  without it `hvg.v8.py` prints `output.json` to stdout and writes its plots next to the
  input Loom. Seurat v3 [Scanpy], which models raw counts, takes its input from the count
  matrices (parsing, cell filtering, gene filtering) instead of normalization outputs.
- `clustering`: the Seurat methods no longer offer the Pearson metric, which Annoy
  does not have. The help of "Number of PCs from PCA to use" no longer says "(NULL = all)"
  (same in `tsne_umap`).
- `tsne_umap` / `seurat_tsne_umap`: t-SNE allows at most 3 dimensions, and 2 from
  100,000 cells (FFT t-SNE). "Number of dimensions" moves from the input card to the
  parameters card, folded.
- `doublet`: new field "Sample (capture)" (`--sample_meta`), a cell metadata naming the
  10x channel of each cell; the form requires it from 100,000 cells in the input matrix,
  as the scripts do. The cluster-label and sample fields list only cell metadata. The
  "Variable features metadata" field is gone (no script ever accepted `--features`);
  scrublet's expected doublet rate is now passed as `--doublet_rate`, the option the
  script reads.
- `normalization`: SCTransform gets a Parameters card: number of variable genes
  (`--variable_features_n`, default 3,000) and, folded, cells used to fit the model
  (`--n_cells`; empty lets the script choose: every cell below 100,000 cells, 5,000
  from 100,000 on) and the random seed (`--seed_use`). The task now only patches: it adds
  these three fields, options and card to the existing SCTransform row and keeps
  everything else, including the command lines set by hand in the database (fixed output
  paths such as `/layers/norm_seurat_sct`, `--output_dir`). The other four methods are not
  touched; a method missing from the database is still created from the seed.
- `scaling`: when the only normalization output is SCTransform's (excluded by the step's
  `excluded_source_methods`), the lock reason now says so and points to PCA, instead of
  only "Missing inputs".
- `scaling_v8_std_methods` (new; the Scaling methods exist only in the database, so the
  task only adds to their rows): both methods get "Variable features metadata"
  (`--features`), pre-selected with the HVG output of the input matrix's lineage as in
  PCA. Only those genes are scaled, as Seurat's ScaleData does by default; the other genes
  are 0 and take no space (PBMC 1k: the Loom grew from 32.7 to 60.1 MB when every gene was
  scaled). Scanpy's Zero center and Max value are folded.
- `de_preview_v8_std_methods` / `markers_v8_std_methods`: DE passes the input's log
  transformation (`--log-transform #{input_matrix_log_transform}`, from
  `annots.data_transformation_id`; omitted when unknown). The scripts no longer warn "Data
  is assumed to be logged" on a natural-log layer, and say so precisely for log2, log10
  or non-log input. The two preview fields are folded.
- `pca`: "Variable features metadata" is pre-selected with the latest HVG output computed
  on the chosen input matrix or one of its parent runs (`preselect_from_input_lineage`,
  set by `reference_data:pca_v8_std_methods`); nothing after SCTransform, whose layer
  only has residuals for its own variable genes. The task also marks RunPCA [Seurat] as
  the step's recommended method (`default_std_method` in the step's `attrs_json`; PCA had
  none), unless one is already set.
- `large_dataset_ok_v8_flags` marks the methods tested at 1 million cells (list and
  timings in `lib/large_dataset_ok_v8_flags.rb`), module scores included. DESeq2 and
  the legacy R gene filtering methods (`R/filtering.R`: Brennecke `hvg`, `m3drop`) stay
  closed above 100,000 cells; if those two are no longer used, they can be marked
  `obsolete`. Integration (a new project from several, Parsing method `integration`) has
  no size gate: `integration.v8.R` refuses CCA and RPCA above 200,000 cells itself (from
  v8.13, D17: it runs them on a sketch above 50,000 cells).
  The task prints `missing:` for a step or method it does not find: check that list.

---

## D4 -- Module score and Gene enrichment form fixes (synced to production)

The first three items are applied by a patch-only task (it sets these keys in the steps'
`method_attrs_json` and keeps everything else; idempotent):

```bash
docker compose exec website bin/rake reference_data:module_score_ge_v8_fixes
```

The fourth item is a decision, not a fix: change those rows by hand only if wanted.
Production gets all of them with the next deploy.

- Module score [Seurat]: its input matrix recommends the scaled layer, but AddModuleScore
  scores normalized data (`java/src/module_score/ModuleScore.java` says the same). Add
  `"preferred_source_steps": ["normalization"]` to the `input_matrix` attr (in the method's
  `attrs_json`, or in the step's `method_attrs_json` if `input_matrix` is defined there), as
  the heatmap seed does.
- Gene enrichment step, `method_attrs_json`, `adj_method`: description "Statitical
  adjustment method for multiple comparison" -> "Statistical adjustment method for multiple
  comparisons", and `"not_null": true` (keep the list fdr, bonferroni, none and the default
  fdr).
- Folds under "More parameters" (`"advanced": true` on the attr, wherever it is defined:
  the method's `attrs_json` or the step's `method_attrs_json`): Gene enrichment `adj_method`,
  `min` and `max` (pathway size); Module score [Seurat] `n_bins`, `n_background_genes` and
  `seed`.
- Normalization, edgeR TMM (std_method 285): a bulk method, but its `obj_attrs_json` has no
  `project_types`, so it is also offered in single-cell projects. The fix is
  `"project_types": ["bulk"]`, as Voom (286), DESeq2 Log (289) and DESeq2 VST (311) have.
  Those three are in use in the bulk pipeline: they are only absent from the dropdown of
  single-cell projects. Do not mark them `obsolete`. Also on 285: its description ends
  "[Robinson et al. 2010" with no closing bracket, and its form has no "Input data" heading
  (its `attr_layout_json` puts `input_matrix` in no titled card).

---

## D5 -- RAM units and prediction models (dev's own runs)

`runs.max_ram` has been stored in MB since e016b22e (17 December 2025; GNU time's KB
before), but the models and every reader of a prediction use KB, so forms showed "812KB"
for about 812 MB, and SLURM jobs could get `--mem` 1024 times too small.
`Basic.get_run_stats` now gives the models KB, `prediction.tool.2.R` (asap_run) fits a power
law, log(y) ~ log(cells) + log(genes), which cannot go below 0 (the linear fit went negative
for small inputs, shown as "0s" / "0 B"), and a zero prediction shows "?". Models built
before keep working (read as linear) until rebuilt.

`runs` is not synced: dev and production each convert their own runs.

**No date cutoff.** KB values were written until September 2026: only SLURM runs stored MB
(the SLURM monitor), every other run GNU time %M in KB, also after e016b22e. A SLURM run has
its SLURM job id in `pid` (on production, 2,824 of 2,824), the other runs since 2025-12-17
have no `pid`; `del_runs` has `pid` but no `slurm_job_id`. So:

- MB (kept): created on or after 2025-12-17 with a `pid`;
- KB (divided by 1024): every other non-null value.

A rule by value (MB below 30,000) is not enough: production has SLURM runs above 30 GB
(31 `runs`, 32 `del_runs` on 18 December). Count first, then convert in one transaction
committed only if the counts are the ones counted:

```sql
SELECT count(*) FILTER (WHERE NOT (created_at >= '2025-12-17' AND coalesce(pid, 0) > 0))
FROM runs WHERE max_ram IS NOT NULL;      -- same for del_runs
UPDATE runs     SET max_ram = max_ram / 1024.0
WHERE max_ram IS NOT NULL AND NOT (created_at >= '2025-12-17' AND coalesce(pid, 0) > 0);
UPDATE del_runs SET max_ram = max_ram / 1024.0
WHERE max_ram IS NOT NULL AND NOT (created_at >= '2025-12-17' AND coalesce(pid, 0) > 0);
```

The code that reads `max_ram` must be the version that expects MB everywhere (deployed with
the conversion): `Run#max_ram_mb` returns the stored value (it used to divide runs created
before 2025-12-17 by 1024, which would now convert them twice), and the run pages display
`display_mem(max_ram * 1024 * 1024)` (they used `* 1000`, showing MB values as KB).

Done on dev on 18 December with the value rule (MB: created since 2025-12-17 and below
30,000): 40,660 `runs` and 518,815 `del_runs` rows converted, 214 and 60 kept (log in
`/data/asap2_test/dumps/d5_max_ram_*.log`). On dev it keeps the same rows as the `pid` rule (the
214 `runs` are its SLURM runs; at most one `del_runs` row differs).

**Prediction models: do not rebuild from dev.** Both instances read them from
`PROD_DATA_DIR/pred_models` (`/data/asap/pred_models`, `PROD_DATA_DIR=/data/asap` in both
`.env`): `build_pred_models` on dev would replace production's models with models of dev's
runs, in the new power-law format, while production still runs the old code. Rebuild them once,
from production, after its deploy and its own conversion (production step 13). Until then dev
uses the current models (read as linear).

---

## D6 -- Optional: Ensembl genome sequence lists

Step 20 of the production list. The folder is shared, so loading them once, from dev,
serves both instances. The task reaches Ensembl through the egress proxy
(`OUTBOUND_PROXY_URL`): the containers have no direct internet access, and before
18 December the task counted every organism as `not_found` in a fraction of a second.

**One list per assembly.** Sequence names and lengths belong to the assembly, not to the
release, so the checks use the list of the declared release if it is loaded, otherwise the list
of the same assembly loaded at another release (`Scfair::EnsemblReferenceLookup`: the declared
`ensembl_assembly`, else the assembly ASAP records for that release in asap_data `assemblies`;
"GRCh38.p13" and "GRCh38.p14" are one assembly). So the task loads the latest release of each
assembly of each organism (`ENSEMBL_PER_ASSEMBLY=true`: about 1,600 lists for the vertebrates,
metazoa and plants divisions; lists already stored are skipped, so it can be stopped and run
again, which also retries failed downloads), detached so it survives the session:

```bash
docker compose exec -d -e ENSEMBL_PER_ASSEMBLY=true website sh -c "bin/rake asap_data:load_genome_sequences > /data/asap2_test/dumps/d6_genome_sequences_per_assembly_\$(date +%Y%m%d_%H%M%S).log 2>&1"
```

Assemblies retired before the first release with a `dna_index` (Ensembl 89, Ensembl Genomes 36),
such as human GRCh37 (last in release 75), have no index: their datasets stay "not verified",
unless their list is built from the whole FASTA (`ALLOW_FASTA_DOWNLOAD=true` with
`ENSEMBL_RELEASES` and `ENSEMBL_DB_NAME`, about 1 GB streamed per mammal genome).

Other options: `ENSEMBL_LATEST_ONLY=true` (only each organism's latest release); none of the two
(every release from the first with a `dna_index`, up to 28 per organism, several hours).

Or only some organisms and releases:

```bash
docker compose exec -e ENSEMBL_DB_NAME=homo_sapiens,mus_musculus -e ENSEMBL_RELEASES=110,115 website bin/rake asap_data:load_genome_sequences
```

---

## D7 -- Restart and test

```bash
docker compose restart website jobs
```

Then test on dev, in particular the code-only changes below, before running
`./deploy_production.sh`.

### Code-only changes of this release (nothing to run)

Doublet calling: DoubletFinder results now record their threshold (the lowest pANN of the
called cells) and Scrublet with a set doublet rate the lowest called score. The page showed
"Threshold used 0.0000" and drew every cell as a doublet; for earlier runs it now derives
the threshold from the number of called cells, and the calling method reads "top_n"
(DoubletFinder) instead of "auto".

Forms: an optional select no longer gets a blank "None" first entry when it has a default
or its list already has a none entry (Gene enrichment listed "None, FDR, Bonferroni, None",
and the blank one ran FDR). The gene set collection defaults to PanglaoDB in Heatmap and to
GO Biological Processes (then Reactome, KEGG) in Gene enrichment, instead of DrugBank, the
first alphabetically. A step locked because an allow-list (`source_methods`) refuses the
outputs present now says, e.g., "PCA uses Normalization output only from SCTransform
[Seurat]: run Scaling first".

PCA results show a "Number of PCs to use" card: the standard deviation of each PC with
a suggested range, from the findPC elbow of the first 30 PCs to the last PC above the
Marchenko-Pastur noise level (`lib/pca_dimension_suggestion.rb`). Computed from
`output.json`, so it also appears for earlier PCA runs.

DE results: the REFERENCE GROUP column of v8 runs (`/attrs/_de_<num>_<method>`) is the
run's `group_ref`; it showed the first category of the group metadata ("0") for every run.
The Markers tab reads each run's `de/<run>/annot_<id>/output.txt` and builds the missing
ones on open (it read the old `de/<run>/output.txt` and said "No marker genes found"). Run
pages draw Plotly figure outputs with the new `projects/_plotly_plot` partial ("Partial
'plotly_plot' not found"), including the base64 arrays plotly.py 6 writes. The sidebar
badge uses the same words everywhere (Pending / Running / Success / Failed/Stopped), and
the DE table and the Markers picker show parameter labels and hide empty values instead of
raw keys such as `all_against_compl:true`. The DE text tables are now built by a background
job (`DeOutputTxtBuildJob`, Solid Queue `default` queue, one at a time per project) when a
DE run finishes: built on the first visit of the DE tab, they kept its counts on
"Refreshing" for 25 s or more. Runs finished before the deploy still get theirs on the
first visit.

Forms and run pages: run pages' Parameters card also lists the parameters left at their
default, after the others, in grey with a dashed border (t-SNE listed only its PCA
matrix); compact run lists still hide them. The Gene enrichment form says which DE cutoffs
it uses (the project's DE filter, e.g. "FDR ≤ 0.05 and |FC| ≥ 2"), and its gene set details
highlight the enriched genes again for v8 DE runs (it read the old `de/<run>/output.txt`).
`/col_attrs/_StableID` and `/row_attrs/_StableID` (row indexes) are no longer offered as
inputs (Scaling offered "Parsing - _StableID" as a covariate).

Wilcoxon DE now uses tie correction: new runs give smaller p-values than earlier runs
(more genes at FDR < 0.05); fold-changes and averages are unchanged.

The cell filtering page now keeps its QC file (`parsing/compressed_zip_annot.json`) and
rebuilds it only when `parsing/output.loom` is newer; above 20,000 cells it used to be
rebuilt at every visit. Files written by earlier versions are rebuilt once, at the first
visit, in the new format (depth no longer wraps above 65,535).

Standalone file checks: a download from a URL cut mid-file resumes with an HTTP Range
request instead of failing, also after a worker restart (partial file and
`<task>.download.resume.json` in `isolated_compliance_uploads`).

---

# Next release (after the 18 December 2026 deploy)

## D8 -- asap_run: wait up to 4 hours for the file lock (v8.12)

The v8 scripts waited 10 minutes for another job's lock on the project Loom. At 1 million
cells, normalization keeps the file open for writing longer than that, so a doublet calling
started meanwhile failed with "Could not open '.../parsing/output.loom' in mode 'r+' after
600s ... unable to lock file". Writes now wait up to 4 hours. And reads no longer hold the
lock: HDF5 keeps a shared lock for as long as a file is open for reading, so a cell filtering
reading the matrix for over an hour kept doublet calling and scaling from writing. A read now
waits until no job writes, then reads without the lock (h5py `locking=False`; the R scripts load
`loom_lock.R`, which uses `flock`). A file that cannot be read fails at once.

The same image copies matrices on 16 threads in cell and gene filtering (`filter.v8.py`): 100,000
cells went from 349 s to 19 s (the count matrix alone took 33 min at 1.07M cells), same output.

1. `cd /srv/asap_run_new && git pull`. This alone fixes doublet scoring and calling on
   **both instances**: their scripts are mounted from this checkout over the image
   (`Basic.asap_run_script_overlay_mount_args`).
2. The other steps need a new image. Production runs v8.11, so build a new tag (never
   rebuild v8.11): `./build_asap_run.sh 8.12` (`Dockerfile.v8.12` in asap_run, same content
   as v8.11). The sync then moves production's pin.

## D9 -- Resource predictions without a container, benchmark points

Code-only on dev; the models are rebuilt from production (D5: the folder is shared).

- Predictions come from JSON models read by the website (`RunResourcePrediction`,
  `<PROD_DATA_DIR>/pred_models/<version>/model_<std_method_id>.<t|m>.json`) instead of an R
  container per request (several seconds, during which the form could be submitted). A method
  without a JSON model falls back to the R models.
- `build_pred_models` writes the JSON models before the R ones. It now uses successful runs
  only (failed runs taught short times), only runs from the v8.11 image on for the methods
  flagged `large_dataset_ok` (older images loaded the whole matrix: Module score was predicted
  at 128 GB at 1 million cells, it uses 3-4 GB), and the benchmark points of
  `lib/pred_benchmarks.json` (each v8 method measured from 5,000 to 1,000,000 cells on the
  v8.11 image), so a method has a prediction before it has runs.
- From 100,000 cells, a method not flagged `large_dataset_ok` is offered when its model
  covers the size (data up to at least half the input) and predicts under 100 GB and 2 days;
  DESeq2 stays closed. At any size a method predicted above the limits is greyed
  out with its prediction, and the server refuses it at submission too. Predictions beyond
  twice the largest input of a model are shown as "≈ ...".

After production's deploy: `docker compose exec website bin/rake build_pred_models` from
production (production step 26). Until then both instances keep the R models and the
size rule of 18 December.

Done on 18 December 2026: D8 (checkout pulled, `v8.12` built; `v8.11` was then rebuilt as the
same image, digest `a4b9be974e57`), and the D9 code was deployed to both instances. Left:
production step 26, once the D12 benchmark file is deployed.

---

# Next release (January 2027)

## D10 -- asap_run v8.13: faster PCA [Scanpy], H5AD export waits for the lock

- PCA [Scanpy] reads the scaled layer, stored in 64 x 64 chunks of about 800 bytes each. Its 16
  reader threads spent their time waiting for each other on h5py's lock: 43 minutes at 1 million
  cells. It now reads such small chunks on 2 threads: 7 minutes at 1 million cells on the
  benchmark (2,585 s -> 419 s; 100,000 cells: 205 s -> 50 s), same embeddings (differences below
  3e-7, the float32 rounding of the stored coordinates).
- The H5AD export opened the project Loom without waiting: an export started while a step was
  writing the Loom failed at once with "unable to lock file". It now waits up to 4 hours, like
  the steps.

1. `cd /srv/asap_run_new && git pull`. This alone fixes the H5AD export on **both instances**
   (mounted from this checkout over the image).
2. PCA needs the new image. Production uses `v8.11`/`v8.12`, so build a new tag (never rebuild
   a tag production uses): `./build_asap_run.sh 8.13` (`Dockerfile.v8.13` in asap_run, same
   content as v8.12). The sync then moves production's pin.

## D11 -- LogNormalize [Seurat], SLM [Seurat] and marker enrichment offered from 100,000 cells

- On both instances the LogNormalize [Seurat] method is `seurat_log` (id 343); the row named
  `seurat` (313) is obsolete. SLM [Seurat] has two rows named `seurat_slm`: 369 (live) and 372
  (obsolete). `large_dataset_ok_v8_flags` flagged only the first row it found for a name, and on
  both instances that was the obsolete one (313, 372). So from 100,000 cells the forms did not
  offer LogNormalize [Seurat] (seen on production, 21 December 2026, project of 1,462,702 cells)
  or SLM [Seurat]. The task now flags every row with the method's name or an alias.
- Marker enrichment (step `marker_enrich`, id 125) reads only the marker tables of a Find markers
  run and the gene sets in the database, never the cell matrix, like gene enrichment (`ge`),
  which was already flagged. It is now flagged as well.

Run on dev (synced to production by the deploy):

```bash
docker compose exec website bin/rake asap:large_dataset_ok_v8_flags
```

It should print `updated: step:marker_enrich#125, std_method:seurat_log#343, std_method:seurat_slm#369`.

## D12 -- Benchmark points, SLURM memory (code only)

- `src/lib/pred_benchmarks.json`: every v8 method measured from 5,000 to 1,000,000 cells (16
  CPUs, 7 sizes, 316 records with those of D16-D18: Find markers on Wilcoxon, the DE tests from a
  cold cache, CCA / RPCA on a sketch, scVI, JackStraw; asap_run `bench/pred`). The models of
  production step 26 use these points. A point now also reaches a method whose name the benchmark cannot know by
  the command it runs: cell filtering is `qc_plots` (`filter.v8.py -T FilterCols`). Checked
  against the method list of production: every measured method gets its points; gene filtering
  (`filter.v8.py -T FilterRows` is run by no method) and integration have none. Integration
  runs as the Parsing method `integration`, and its Harmony / CCA / RPCA / scVI / Uncorrected
  choice is a project attribute, so its runs get no prediction: SLURM gets no `--mem` and the
  24 h time limit (at 1 million cells: Harmony 77 min, 10.7 GB; scVI 92 min, 6.5 GB).
- SLURM `--mem` was the predicted RAM. One power law per method predicts down to 0.65x the
  measured peak on the benchmark, and a job above its `--mem` can be killed: jobs now request
  1.5x the prediction, at least 1 GB more, capped at the largest node (`SlurmService.memory_request_mb`).

## D13 -- One H5AD export per loom, gene choice at export

The compliance page made a second export, `output.scfair.h5ad`, next to the `output.h5ad` of the
downloads window. The two drifted apart (scFAIR checks the `output.h5ad` URL), so there is now one
`output.h5ad` per loom. When a loom has genes sharing an Ensembl ID or not found in Ensembl, the
export asks how to handle them (keep the most expressed row, sum, keep the first row, or keep every
row, which is not scFAIR-compliant). It asks in the downloads window, the H5AD export box of the
compliance page and next to the publication switch. Keeping every row is never offered for a
public project or for publication. A visitor's export uses the saved choice, else keep the most
expressed row. Every export of a project that went through compliance is validated against scFAIR.

After the deploy, fold the existing `*.scfair.h5ad` files into `output.h5ad` (keeps the file made
with the saved choice, else the newer one; archived projects are only listed):

    docker compose exec website bin/rake h5ad:merge_scfair_exports           # dry run
    docker compose exec website env APPLY=1 bin/rake h5ad:merge_scfair_exports

On 2026-12-21 production had three such files (dz2k1m, 5snkpq, 17qtec); dev had none.

## D14 -- Automatic compliance fixes of public projects

Two compliance errors can be fixed from the data itself, as the fix form does: a label column
that no longer matches the names of its ontology IDs (an ontology release renamed a term, e.g.
CL:1000334 is now "villus tip enterocyte"), rewritten from the IDs; and `feature_is_filtered`
False for genes all-zero in X but not in raw.X, computed from X and raw.X.
`compliance:autofix_public` does it for every public project (v4+) that went through compliance:
it restores an archived project (after an S3 copy `<key>.bak-autofix`), validates, fixes, validates
again, re-exports the H5AD only when the loom was fixed, and archives the project again. Previous
values stay in the loom as `.bkp.N`. IDs ASAP cannot resolve keep their label. Even a dry run
saves a fresh validation report on each project (its compliance page then shows the current
ontologies). The fix form's write path moved from `ComplianceController` to `ComplianceFixApply`,
shared by both.

After the deploy, on production (in its own container, so a website restart does not stop it):

    docker compose run -d --rm --name asap_autofix -e DRY_RUN=1 -e LIVE_ONLY=1 website bash -lc \
      'bin/rake compliance:autofix_public >> log/compliance_autofix_public_dry.log 2>&1'
    docker compose run -d --rm --name asap_autofix website bash -lc \
      'bin/rake compliance:autofix_public >> log/compliance_autofix_public.log 2>&1'

On 2026-12-21: 38 such projects on production (8 v8 and 2 v5 live, 28 v8 archived); dev's two
public projects have no scFAIR metadata, so nothing to fix there.

Spike-ins: parse.v8.py writes `feature_chromosome = "spike-in"` for ERCC features where the
schema wants `"na"` (le9sfu on production: its 92 ERCC rows). The fix form did not show the
error: the var annotation checks (`var.cross_field.feature_type` / `feature_chromosome`) were
not tied to their field groups. Those groups now get the error and offer "Set spike-in values"
(rules.yaml `compute_action: spike_ins`, `Scfair::SpikeInValues`): only the rows whose
`feature_biotype` is `spike-in` get `na` / `synthetic`, on every loom of the project, the
previous column kept as `.bkp.N`. `ComplianceAutoFix` does the same when the check fails. To
fix le9sfu after the deploy (a new state file: it is marked done in the first run's):

    docker compose run -d --rm --name asap_autofix -e ONLY=le9sfu -e STATE_NAME=autofix_le9sfu \
      website bash -lc 'bin/rake compliance:autofix_public >> log/compliance_autofix_le9sfu.log 2>&1'

The parser change (`"na"` at the source) is for asap_run.

Options to choose the projects: `INCLUDE_UNVALIDATED=1` also takes the public projects that never
went through compliance (their first validation is made by the task: on production 86 more, v4 to
v7, 19 of them live), `VERSIONS=5,6` keeps these version_ids, and
`SKIP_VALIDATED_SINCE=2026-12-21` leaves out the projects validated at or after that time (in the
application time zone). With `LIVE_ONLY=1` and `ONLY=<key>`, they can be combined, e.g.

    docker compose run -d --rm --name asap_autofix -e DRY_RUN=1 -e LIVE_ONLY=1 \
      -e INCLUDE_UNVALIDATED=1 -e SKIP_VALIDATED_SINCE=2026-12-21 -e STATE_NAME=autofix_unvalidated_dry \
      website bash -lc 'bin/rake compliance:autofix_public >> log/compliance_autofix_unvalidated_dry.log 2>&1'

## D15 -- Method scalability page, nightly model refresh (code only)

- New public page `/std_methods/scalability` (linked from the std_methods list), and the same plot on each method's
  page: run time and peak memory against the number of cells, from `run_stats/<version>.json` and the JSON models.
  Dev shows production's files (the folder is shared).
- A Solid Queue task (`refresh_pred_models`, production section of `src/config/recurring.yml`) rebuilds these files
  every night when `ASAP_PRED_MODELS_REFRESH=1`. **Never set this flag on dev**: dev would overwrite production's
  models with models of dev's runs. It is set on production only (production step 27).

## D16 -- Find markers runs Wilcoxon; the approximate t-test is obsolete

- Find markers (step `markers`, method `asap_markers`) ran `de_approx.v8.py --method t_test_approx`.
  It now runs `de.v8.py --method wilcoxon` (Seurat FindAllMarkers' default test), which reads the
  same gene-chunked copy of large looms. Same `cat_N.tsv` files, columns and `output.json`. At
  1 million cells x 12 clusters: 87 s / 3.8 GB instead of 289 s / 5.6 GB (copy already built).
- The DE method "Approximate t-test (Welch)" (`t_test_approx`) is marked obsolete: the forms no
  longer offer it, and its past runs keep their method. The t-test computes the same Welch test,
  through the same copy: at 1 million cells, 55 s against 254 s (Wilcoxon, the default: 71 s).

Run on dev (synced to production by the deploy), after D10 (the new commands need the v8.13 image
pinned on dev):

```bash
docker compose exec website bin/rake reference_data:markers_v8_std_methods
docker compose exec website bin/rake reference_data:de_t_test_approx_v8_std_methods
```

The first should print `updated:   step:markers#<id>, std_method:asap_markers#<id>`; the second a
summary with `updated: ["std_method:t_test_approx#<id>"]`.

## D17 -- Integration: scVI, CCA and RPCA on large projects (code and image only)

- The integrate-projects form offers scVI (scvi-tools 1.5.3, CPU PyTorch). It needs raw counts. On
  the benchmark (16 CPUs) the whole integration run takes 25 min at 100,000 cells and 92 min /
  6.5 GB at 1 million (Harmony: 8 min and 77 min / 10.7 GB); training itself takes 13 to 19 min
  over that range, because the number of epochs shrinks as cells grow (80 at 100,000, 8 at 1 million).
- CCA and RPCA ran out of time on large projects (exact CCA: 57 min at 50,000 cells) and were
  refused above 200,000 cells. Above 50,000 cells they now integrate a sketch of 5,000 cells per
  batch (Seurat v5 `SketchData` / `ProjectIntegration`) and project the other cells onto it; the
  run's warnings say so. At 50,000 cells the sketch took 9 min / 3.0 GB (CCA) and 8 min / 3.3 GB
  (RPCA), against 57 min / 13.3 GB and 12.5 min / 11.8 GB exact, with the same cell-type
  separation and as good or better batch mixing. At 100,000 cells: sketch 11 min / 2.9 GB (CCA)
  and 11 min / 3.4 GB (RPCA); exact 3.8 h / 36 GB and 32 min / 23 GB. At 1 million cells the
  sketch runs take 70 min / 4.3 GB (CCA) and 73 min / 4.9 GB (RPCA).
- Both come with the v8.13 image of D10 (`Dockerfile.v8.13` adds a separate Python environment,
  `/opt/scvi_env`, for scVI: about 1.8 GB more). Nothing else to run.

## D18 -- JackStraw step

- New step "JackStraw", right after PCA, for single-cell projects. It tests which principal
  components of a PCA run carry more signal than chance, as Seurat's `JackStraw` and
  `ScoreJackStraw` do (Chung & Storey 2015): 1% of the genes are permuted 100 times in the scaled
  matrix the PCA used. It runs `jackstraw.v8.py` from asap_run v8.13. The form picks a PCA run
  and the number of PCs to test (default and maximum: the PCs that PCA computed); replicates
  (100), fraction permuted (0.01), score threshold (1e-5), PC p-value threshold (0.05) and seed
  (42) are advanced options. The scaled matrix and the variable genes come from the PCA run's own
  command line (all genes when the PCA used all genes).
- PCA runs on SCTransform data (Seurat refuses JackStraw there too), PCA runs whose input is not
  the layer of a Scaling run, and imported PCAs are not offered: the form lists them under
  "Not offered:" with the reason. A run submitted on one anyway fails with the same reason.
- Run page: the JackStraw plot (Seurat's `JackStrawPlot`: sorted gene p-values of each PC
  against the uniform distribution) and the p-value of each PC (-log10, line at 0.05), with the
  number of significant PCs above them. Significant PCs are blue (solid line, filled circle), the
  others orange (dashed line, open triangle).
- UMAP, t-SNE and clustering: the default number of PCs is now the leading significant PCs of
  the latest successful JackStraw run on the chosen PCA (at most that PCA's PCs), else 50 as
  before. The form expressions accept a fallback for this (`#input_matrix.jackstraw_nber_pcs|min?50`).
- Offered at any size (`large_dataset_ok`): at 1,000,000 cells, 2,000 variable genes, 100
  replicates and 16 CPUs it takes 1 min and 20 GB for 50 PCs (benchmark point), 84 s for 200 PCs.
- The step takes the rank after PCA. When a step already has that rank, the steps after PCA move
  down by one (their order is kept).

Run on dev (synced to production by the deploy), after D10. First check that the v8.13 image
pinned on dev contains the script:

```bash
docker run --rm --entrypoint ls fabdavid/asap_run:v8.13 /srv/jackstraw.v8.py
docker compose exec website bin/rake reference_data:jackstraw_v8_std_methods
docker compose exec website bin/rake reference_data:clustering_v8_std_methods
docker compose exec website bin/rake reference_data:tsne_umap_v8_std_methods
docker compose exec website bin/rake reference_data:seurat_tsne_umap_v8_std_methods
docker compose exec website bin/rake asap:large_dataset_ok_v8_flags
```

- `ls` prints `/srv/jackstraw.v8.py` (if it fails, the image was built without the script: rebuild
  v8.13 before going on).
- The JackStraw task prints `created:   step:jackstraw#<id>, std_method:jackstraw`, and, when the
  rank after PCA was taken, `ranks moved down to make room after PCA: step:<name>#<id> 7->8, ...`.
  Run again, it prints `unchanged:` for both.
- The clustering, t-SNE / UMAP and Seurat t-SNE / UMAP tasks list their methods under `updated:`
  (new default and help text of the number of PCs).
- The flags task prints `updated: std_method:jackstraw#<id>`.

## D19 -- Fixes from the 22 December dev retest

A full pipeline on a fresh dev sandbox (PBMC 1k, parsing to module score, after the 18 December
deploy) found three problems:

- PCA: neither method was marked "Recommended". `reference_data:pca_v8_std_methods` (D3) keeps a
  `default_std_method` already set in the step's `attrs_json`, even one naming no PCA method
  (dev's Scanpy row is `scanpy`, not `pca`), which the form resolves to nothing. The task now
  replaces such a value with RunPCA [Seurat]; a value naming an existing method is still kept.
- Gene enrichment, gene set details: the genes kept from the DE input were never marked
  "Enriched in related DE". The GE run writes them to `tmp/<run user_id>_<de run>_<fc>_<fdr>_filtered_ids.json`;
  the details looked for `tmp/u<viewer id>_...` (or `g<crc>_...` for a guest). They now read
  the run's file, else apply the same FDR / fold-change rule to the DE table.
- Forms with an input matrix: after switching to a method whose recommended input differs (HVG
  Seurat v3 [Scanpy] takes counts, the others the normalized matrix), nothing was selected, for
  that method and every method chosen after it, including vst [Seurat]. The form now selects
  the recommended input when the value carried over from the previous method fits none of the
  new method's options; a value that fits is kept, as before.

Run on dev (synced to production by the deploy):

```bash
docker compose exec website bin/rake reference_data:pca_v8_std_methods
```

It should print `recommended method set: seurat`. `(kept the existing one)` means the step
already names an existing PCA method: then open the PCA form of a project and check which one is
marked "Recommended". The two other fixes are code only.

### Code-only changes (nothing to run)

Cell filtering: the five QC values are read in parallel, and on production some reads fail
at random (a 959,629-cell project got a different subset at each visit). The page cached the
QC file only when all five were read, and drew nothing without the depth: an empty grey box.
Now each value read is kept in the file, a failed one is retried once on its own, the next
visit reads only the missing ones, the plots that have their data are drawn, and Submit is
disabled, with the reason, while a threshold is set on a value that could not be read.

Forms: Submit stays disabled until the resource prediction of the selected method has
arrived.
