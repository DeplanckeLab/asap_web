# Pending Database Migration Steps

All database schema and data changes to apply on production, in order.

Run each step from the host with `docker-compose exec website bin/rake ...`.

Last updated: 2026-12-11 (steps 13-25, December 2026; steps 1-12 date from 2026-02-20)

---

## Step 1 -- Schema migrations

A single `db:migrate` applies all pending migrations in chronological order:

```bash
docker-compose exec website bin/rake db:migrate
```

Migrations included (oldest first):

| Timestamp | File | What it does |
|-----------|------|-------------|
| 20250111000000 | add_slurm_job_id_to_runs | Adds `slurm_job_id` column to `runs` |
| 20260106044755 | add_row_label_and_col_label_to_project_types | Adds `row_label`, `col_label` to `project_types` |
| 20260115080259 | set_multiple_runs_false_for_v8_steps | Sets `multiple_runs = false` on v8 steps (rank 6-16) |
| 20260128181623 | set_cell_scatter_steps_hidden | Sets `hidden = true` on `cell_scatter` steps |
| 20260204000000 | populate_status_icons | Populates `icon_class` on `statuses` |
| 20260204000001 | add_status_icon_styles | Adds `icon_spin`, `active_color`, `inactive_color` to `statuses` |
| 20260206000000 | add_label_template_to_data_classes | Adds `label_template` to `data_classes` + populates values |
| 20260206000001 | add_category_to_data_classes | Adds `category` to `data_classes` + populates values |
| 20260212173146 | create_compliance_mappings | Creates `compliance_mappings` and `compliance_term_replacements` tables |
| 20260212173655 | add_field_group_id_to_ontology_term_types | Adds `field_group_id` to `ontology_term_types` + maps existing records |
| 20260213110343 | add_versioning_to_annots | Adds `version_nber`, `latest_version` to `annots` |
| 20260216121220 | add_compliance_fields_to_ontology_term_types | Adds compliance config columns to `ontology_term_types` + creates new OTT records (organism, title, tissue_type, suspension_type, donor_id, is_primary_data) |
| 20260217060145 | set_multi_value_for_tissue_and_cell_type | Sets `multi_value = true` for tissue and cell_type OTTs |
| 20260217100000 | add_ontology_term_type_id_to_compliance_mappings | Adds `ontology_term_type_id` column + FK to `compliance_mappings` |
| 20260218170000 | create_compliance_schemas | Creates `compliance_schemas` table (replaces env_json compliance config) |
| 20260218180000 | create_compliance_validations | Creates `compliance_validations` table (validation history log) |
| 20260218180001 | add_compliance_schema_id_to_compliance_mappings | Adds `compliance_schema_id` FK to `compliance_mappings` |
| 20260218200000 | rename_valid_to_passed_in_compliance_validations | Renames `valid` column to `passed` (ActiveRecord conflict) |
| 20260218201000 | add_result_digest_to_compliance_validations | Adds `result_digest` (MD5) column for change detection |

---

## Step 2 -- YAML-based data updates

Applies one-off record updates defined in `db/data_updates.yml`:

```bash
docker-compose exec website bin/rake db:apply_data_updates
```

Currently sets `has_std_view = false` on the `parsing` step.

---

## Step 3 -- Version env_json: set default schema version

Ensures every `Version` record has `cxg_schema_version` set in its `env_json`
(defaults to `7.1.0`). Idempotent -- skips records that already have it.

```bash
docker-compose exec website bin/rake versions:set_cxg_schema_version
```

---

## Step 4 -- Version env_json: migrate to compliance structure

Restructures `env_json` from the old flat `validation` / `cxg_schema_version`
layout into the new nested `compliance` structure. Idempotent.

```bash
docker-compose exec website bin/rake versions:migrate_compliance_structure
```

---

## Step 5 -- Version env_json: rebrand to scFAIR

Replaces CELLxGENE references in the `compliance` section with scFAIR
(source_url, source_schema_name, description). Must run after step 4.
Idempotent.

```bash
docker-compose exec website bin/rake versions:update_compliance_to_scfair
```

---

## Step 6 -- Seed compliance_schemas from env_json

Reads the compliance config from Version env_json (populated by steps 3-5)
and creates ComplianceSchema records. Must run after step 1 (creates the table)
and after step 5 (env_json has the final scFAIR values). Idempotent.

```bash
docker-compose exec website bin/rake compliance_schemas:seed_from_env_json
```

After this step, compliance config is served from the `compliance_schemas`
table. The `compliance` key in Version env_json is no longer read by the app.

---

## Step 7 -- Load ontology terms

Downloads and imports ontology terms from OBO files. This is needed if
ontology data is stale or missing (especially for new ontologies added to
`cell_ontologies`).

```bash
docker-compose exec website bin/rake load_ontologies
```

On production (or when OBO files under `/data/asap/ontologies` are already
present and should not be re-fetched), reimport into the DB only:

```bash
docker-compose exec website bin/rake load_ontologies SKIP_DOWNLOAD=1
```

Optional: limit to one ontology with `ONTOLOGY_TAG=HsapDv` (or `EFO`, etc.).

---

## Step 8 -- Compute ontology lineage and relationships

Computes `parent_term_ids`, `lineage`, and `children_term_ids` for all
`CellOntologyTerm` records. Must run after step 7.

```bash
docker-compose exec website bin/rake extract_ids_from_ontologies
```

---

## Step 9 -- Backfill compliance mapping OTT references

Populates `ontology_term_type_id` on `compliance_mappings` records that were
created before that column existed. Must run after step 1 (migration adds the
column) and after step 7 (OTT records must have `field_group_id`).

```bash
docker-compose exec website bin/rake compliance:backfill_mapping_ott
```

---

## Step 10 -- Set project type for public single-cell projects

Sets `project_type_id = 1` (Single-cell transcriptomics) for public projects
with more than 100 columns that don't already have it.

```bash
docker-compose exec website bin/rake projects:set_single_cell_for_public
```

---

## Step 11 -- Update integration std_method

Updates all `integration` std_methods:
- Adds `allowed_downstream_steps: ["umap", "clustering"]` to `obj_attrs_json`,
  restricting integrated projects so that only UMAP and Clustering steps are
  unlocked after integration (skipping Filtering, Normalization, Scaling, PCA, etc.)
- Updates the R script name from `integration.R` to `integration.v8.R` in `command_json`

Idempotent.

```bash
docker-compose exec website bin/rake std_methods:update_integration
```

---

## Step 12 -- Fix parsing matrix data classes

Backfills missing `num_matrix` or `int_matrix` data class on parsing `/matrix`
annotations that only have `dataset`. The correct type is read from each run's
`output_json`. Without this fix, the Cell filtering step appears locked on
affected projects.

```bash
docker-compose exec website bin/rake projects:fix_parsing_matrix_data_classes
```

---

# December 2026 -- scFAIR validator

Apply in this order. Migrations come before the reference-data sync (step 15),
which refuses to run without the `cell_ontologies` table and copies only the
columns the production tables have. The ontology reload (step 16) comes after
the sync, because the sync deletes production-only `cell_ontologies` rows
together with their terms.

---

## Step 13 -- Rebuild asap_run v8.11 (on dev, first)

asap_run v8.11 is rebuilt from the updated `Dockerfile.v8.11` (asap_run commits of
11 December 2026). The image now holds:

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

From the repository root, on the dev server:

```bash
./build_asap_run.sh 8.11
```

It builds `fabdavid/asap_run:v8.11` from `Dockerfile.v8.11` in `ASAP_RUN_DIR`
(default `/srv/asap_run_new`), pushes that tag, registers the DockerBuild in the
development database and pins dev to it. It never touches production nor the
`:v8` / `:latest` tags. The tag already exists: the script asks before overwriting
it and before replacing its DockerBuild row (`FORCE=1` skips both questions). Dev and
production share the Docker daemon, so if production already runs `v8.11`, it uses
the rebuilt image as soon as the build ends, before any test on dev.

The doublet and H5AD export scripts are mounted from the `ASAP_RUN_DIR` checkout over
the image's copies (`Basic.asap_run_script_overlay_mount_args`): they change as soon
as that checkout is pulled.

The gene-set scores of the visualization run `java -jar $LOCAL_ASAP_RUN_DIR/ASAP.jar -T
ModuleScore` in the website container, so they use the jar of that asap_run checkout:
pull it too, before deploying this asap_web (ModuleScore now runs on 1 million cells; it
ran out of memory there). The scores of the project's own gene sets (local collections
and manual sets) now call `ModuleScore -m mean -indexes_file` from that jar instead of
`ExtractRow` in the asap_run container: with an older jar they fail with "The entered
model, mean, does not exist".

Then, still on dev, refresh the method definitions and open the methods that now
scale to datasets of 100,000 cells or more:

```bash
docker-compose exec website bin/rake reference_data:hvg_v8_std_methods
docker-compose exec website bin/rake reference_data:clustering_v8_std_methods
docker-compose exec website bin/rake reference_data:tsne_umap_v8_std_methods
docker-compose exec website bin/rake reference_data:seurat_tsne_umap_v8_std_methods
docker-compose exec website bin/rake reference_data:doublet_v8_std_methods
docker-compose exec website bin/rake reference_data:pca_v8_std_methods
docker-compose exec website bin/rake reference_data:heatmap_v8_std_methods
docker-compose exec website bin/rake reference_data:markers_v8_std_methods
docker-compose exec website bin/rake reference_data:scaling_v8_std_methods
docker-compose exec website bin/rake reference_data:de_preview_v8_std_methods
docker-compose exec website bin/rake asap:large_dataset_ok_v8_flags
```

Run them after the image rebuild above: `scaling_v8_std_methods` adds `--features` to
Scaling [Scanpy], and `de_preview_v8_std_methods` and `markers_v8_std_methods` add
`--log-transform` to DE; an image built before 18 December 2026 rejects both options
("unrecognized arguments").

`reference_data:normalization_v8_std_methods` is optional and run by hand only (no script,
deploy step or other task calls it): the normalization rows are maintained by hand, and the
task only adds the three SCTransform parameters below to the existing SCTransform row.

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
- PCA results show a "Number of PCs to use" card: the standard deviation of each PC with
  a suggested range, from the findPC elbow of the first 30 PCs to the last PC above the
  Marchenko-Pastur noise level (`lib/pca_dimension_suggestion.rb`). Computed from
  `output.json`, so it also appears for earlier PCA runs.
- `large_dataset_ok_v8_flags` marks the methods tested at 1 million cells (list and
  timings in `lib/large_dataset_ok_v8_flags.rb`), module scores included. DESeq2,
  CCA/RPCA integration and the legacy R gene filtering methods (`R/filtering.R`:
  Brennecke `hvg`, `m3drop`) stay closed above 100,000 cells; if those two are no longer
  used, they can be marked `obsolete`.
  The task prints `missing:` for a step or method it does not find: check that list.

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

Resource predictions: `runs.max_ram` has been stored in MB since e016b22e (17 December 2025;
GNU time's KB before), but the models and every reader of a prediction use KB, so forms
showed "812KB" for about 812 MB, and SLURM jobs could get `--mem` 1024 times too small.
`Basic.get_run_stats` now gives the models KB, `prediction.tool.2.R` (asap_run) fits a power
law, log(y) ~ log(cells) + log(genes), which cannot go below 0 (the linear fit went negative
for small inputs, shown as "0s" / "0 B"), and a zero prediction shows "?". Models built
before keep working (read as linear) until rebuilt. After the image rebuild:

1. Convert the RAM of runs that finished before e016b22e was deployed on that server from
   KB to MB, in `runs` and `del_runs` (`max_ram = max_ram / 1024.0`, restricted to those
   runs: check the date of that deploy first).
2. Rebuild the models: `docker-compose exec website bin/rake build_pred_models`.

Database-only fixes (no task; edit the rows):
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
- Normalization, edgeR TMM (std_method 285): it is offered in single-cell projects. If it
  is meant for bulk only, add `"project_types": ["bulk"]` to its `obj_attrs_json`, as the
  seeded methods do with `["sc"]`. Its description ends "[Robinson et al. 2010" with no
  closing bracket, and its form has no "Input data" heading (its `attr_layout_json` puts
  `input_matrix` in no titled card). Methods 286 (voom), 311 (DESeq2 VST) and 289 (no
  description) are in the step's method list but never shown in the dropdown: if they are
  retired, mark them `obsolete`.

DE results (code only, no task): the REFERENCE GROUP column of v8 runs
(`/attrs/_de_<num>_<method>`) is the run's `group_ref`; it showed the first category of the
group metadata ("0") for every run. The Markers tab reads each run's
`de/<run>/annot_<id>/output.txt` and builds the missing ones on open (it read the old
`de/<run>/output.txt` and said "No marker genes found"). Run pages draw Plotly figure
outputs with the new `projects/_plotly_plot` partial ("Partial 'plotly_plot' not found"),
including the base64 arrays plotly.py 6 writes. The sidebar badge uses the same words
everywhere (Pending / Running / Success / Failed/Stopped), and the DE table and the Markers
picker show parameter labels and hide empty values instead of raw keys such as
`all_against_compl:true`. The DE text tables are now built by a background job
(`DeOutputTxtBuildJob`, Solid Queue `default` queue, one at a time per project) when a DE
run finishes: built on the first visit of the DE tab, they kept its counts on "Refreshing"
for 25 s or more. Runs finished before the deploy still get theirs on the first visit.

Forms and run pages (code only): run pages' Parameters card also lists the parameters left
at their default, after the others, in grey with a dashed border (t-SNE listed only its PCA
matrix); compact run lists still hide them. The Gene enrichment form says which DE cutoffs it
uses (the project's DE filter, e.g. "FDR ≤ 0.05 and |FC| ≥ 2"), and its gene set details
highlight the enriched genes again for v8 DE runs (it read the old `de/<run>/output.txt`).
`/col_attrs/_StableID` and `/row_attrs/_StableID` (row indexes) are no longer offered as
inputs (Scaling offered "Parsing - _StableID" as a covariate).

Wilcoxon DE now uses tie correction: new runs give smaller p-values than earlier
runs (more genes at FDR < 0.05); fold-changes and averages are unchanged.

The cell filtering page now keeps its QC file (`parsing/compressed_zip_annot.json`) and
rebuilds it only when `parsing/output.loom` is newer; above 20,000 cells it used to be
rebuilt at every visit. Files written by earlier versions are rebuilt once, at the
first visit, in the new format (depth no longer wraps above 65,535).

Test on dev, then promote it with step 15.

---

## Step 14 -- Schema migrations (December 2026)

```bash
docker-compose exec website bin/rake db:migrate
```

Migrations from 20261205120000 on:

| Timestamp | File | What it does |
|-----------|------|-------------|
| 20261205120000 | add_scfair_clade_specific_cell_ontologies | Registers the scFAIR clade ontologies XAO, CEPH, CTENO, PORO, HAO, PO, PSO, PECO in `cell_ontologies` (terms loaded by step 16), links them to their annotation types, widens FBbt from D. melanogaster (7227) to Diptera (7147) |
| 20261208170000 | add_index_to_fus_project_key | Index on `fus.project_key` (built concurrently) |
| 20261209120000 | add_publication_progress_to_projects | Adds `projects.publication_progress` (jsonb) |
| 20261210120000 | add_scfair_gene_policy_to_projects | Adds `projects.scfair_gene_policy` (genes sharing an Ensembl ID in the scFAIR H5AD export) |
| 20261210160000 | add_isa_lineage_to_cell_ontology_terms | Adds `cell_ontology_terms.isa_lineage`, `cell_ontologies.obo_format_version` and `isa_lineage_version`, and an index on (`identifier`, `cell_ontology_id`); filled by steps 16-17 |
| 20261210200000 | set_wbls_tax_ids_to_nematoda_and_platyhelminthes | Sets WBls `tax_ids` to Nematoda and Platyhelminthes (6231,6157) instead of C. elegans |
| 20261211120000 | add_chebi_cell_ontology | Registers ChEBI (tag `CHEBI`, chebi_lite.obo) in `cell_ontologies`; terms loaded by step 18 |
| 20261211160000 | add_sandbox_key_to_standalone_compliance_checks | Adds `standalone_compliance_checks.sandbox_key` (index built concurrently), the guest browser session of a check, filled from the check's upload where it still exists: a lookup by file name returns only the asker's own checks |
| 20261211170000 | add_compliance_fragments_fu_id_to_fus | Adds `fus.compliance_fragments_fu_id`: the uploaded fragments file of a queued file check, so a check re-queued after a restart keeps it when another check has used the same upload since |

`db:migrate` also applies the 88 migrations dated between 20260218201000 and
20261205120000 that this file does not list (see `src/db/migrate`).

---

## Step 15 -- Promote asap_run v8.11 and the reference data to production

Once v8.11 is tested on dev, from the production instance:

```bash
docker-compose exec -e RAILS_ENV=production -e DEV_POSTGRES_DB=asap2_development website \
  bin/rake reference_data:steps_std_methods:sync_from_dev
```

The task refuses to run unless `RAILS_ENV=production`. Preview first with
`-e DRY_RUN=1 -e VERBOSE=1`; `DEV_DB_HOST` / `DEV_DB_PORT` (or
`SOURCE_DATABASE_URL`) point at the development database when it is not on the
`postgres` host.

It copies Step, StdMethod, Version, DockerImage, DockerBuild, NewsItem,
CellOntology, OntologyTermType, UploadType, ProjectType, ComplianceSchema,
Status, ToolType and Tool from development, then runs
`external_catalog:sync_from_dev` (skip with `SKIP_EXTERNAL_CATALOG=1`).
`DockerImage.runtime_tag` carries dev's v8.11 pin, and the production compose
`asap_run` is rebuilt from `Dockerfile.v8.11` when the pin changes (skip with
`SKIP_COMPOSE=1`). CellOntology rows are matched by id and production-only rows
are deleted with their terms, so the ontologies created by migration
20261205120000 end up with dev's ids; step 16 loads their terms.

Optional, afterwards: `./retag_asap_run_major.sh v8` moves `fabdavid/asap_run:v8`
and `:latest` to the build production now runs. ASAP itself does not need it.

---

## Step 16 -- Reload ontology terms

```bash
docker-compose exec website bin/rake load_ontologies SKIP_DOWNLOAD=1
```

With `SKIP_DOWNLOAD=1` every ontology is reimported from its local file
(`<data_dir>/ontologies/<cell_ontology id>.<format>`), which:

- keeps the `intersection_of` axioms in `content_json` and sets
  `cell_ontologies.obo_format_version`, both needed by step 17;
- rewrites the Cellosaurus (CVCL) names, which were stored with a leading space
  (" HeLa") before commit ef34c44f, so no cell line label matched. The
  validator now strips the stored name, but the reload fixes the data.
  Check afterwards (expect 0):
  `docker-compose exec website bin/rails runner 'p CellOntologyTerm.joins(:cell_ontology).where(cell_ontologies: { tag: "CVCL" }).where("cell_ontology_terms.name LIKE ?", " %").count'`

An ontology without a local file is skipped ("local file missing"), as the
ontologies added by migration 20261205120000 may be. Download those without
`SKIP_DOWNLOAD`, one tag at a time:

```bash
docker-compose exec website bin/rake load_ontologies ONTOLOGY_TAG=XAO
```

(likewise CEPH, CTENO, PORO, HAO, PO, PSO, PECO).

---

## Step 17 -- Compute isa_lineage

```bash
docker-compose exec website bin/rake extract_ids_from_ontologies
```

Besides `parent_term_ids` / `lineage` / `children_term_ids` (step 8), it now
computes `cell_ontology_terms.isa_lineage` (is_a plus the `intersection_of`
genus, within one ontology file: the scFAIR "descendant") and sets
`cell_ontologies.isa_lineage_version`. Until then the validator reports
descent checks as not verified, or falls back to the broader `lineage`.
Must run after step 16.

---

## Step 18 -- Load ChEBI

Migration 20261211120000 (step 14) registers ChEBI in `cell_ontologies`
(tag `CHEBI`, format obo, file
`http://purl.obolibrary.org/obo/chebi/chebi_lite.obo`, no `tax_ids`). Its
terms are needed by `experimental_condition_ontology_term_id`: once ChEBI is
loaded, a CHEBI ID that is missing, obsolete or secondary (an `alt_id`) is an
error, the term must descend from CHEBI:24431 (*chemical entity*), and its
label is compared. Until then CHEBI IDs are reported as not verified.

If `sync_from_dev` is used, run it before this step, so the CHEBI row id is
final. Check there is exactly one row (expect 1):

```bash
docker-compose exec website bin/rails runner 'p CellOntology.where(tag: "CHEBI").count'
```

Load the terms, then compute their lineage:

```bash
docker-compose exec website bin/rake load_ontologies ONTOLOGY_TAG=CHEBI
docker-compose exec website bin/rake extract_ids_from_ontologies ONTOLOGY_TAG=CHEBI
```

`load_ontologies` downloads the file to
`<data_dir>/ontologies/<cell_ontology id>.obo` (55.5 MB, release 258 of
2026-12-04, 219,229 terms). The https address on ftp.ebi.ac.uk was refused
from our servers; the http purl above works. If the download fails, place the
file there by hand and add `SKIP_DOWNLOAD=1`. Measured on dev: load 46 s and
160 MB, lineage 132 s with a 1.5 GB peak, table 128 MB. The lineage log ends
with "CHEBI: is_a lineage computed for 219229 terms".

Check (expect `:yes`; CHEBI:28262 is *dimethyl sulfoxide*):

```bash
docker-compose exec website bin/rails runner 'p Scfair::OntologyLineageResolver.new.descent("CHEBI:28262","CHEBI:24431")'
```

ChEBI publishes a release every month: repeat the two rake commands to update
it. Categories are never mapped to ChEBI terms by name
(`Basic::CAT_LABEL_EXCLUDED_ONTOLOGY_TAGS`), so a cluster named "glucose" is
not annotated with CHEBI:17234.

---

## Step 19 -- NCBI taxonomy (only if `ncbi_taxonomy_nodes` is empty)

Since commit 798863ff the uns `organism` label is compared with the NCBI
scientific name of the tax_id (`ncbi_taxonomy_nodes.scientific_name`, from
names.dmp); without a row, with ASAP's `organisms.name`. The table also gives the
clade checks (Metazoa / Viridiplantae, clade-specific ontologies). Check it:

```bash
docker-compose exec website bin/rails runner 'p NcbiTaxonomyNode.count, NcbiTaxonomyNode.where(scientific_name: "").count'
```

If the first count is 0 (or most names are empty), load the full taxonomy
(downloads taxdump.tar.gz unless `SKIP_DOWNLOAD=1` and the files are present;
see the task description for `NCBI_TAXONOMY_DATA_DIR`, `NODES_DMP_PATH`,
`NAMES_DMP_PATH`, `SEEDED=1`, `PRUNE=1`):

```bash
docker-compose exec website bin/rake ncbi_taxonomy:load_nodes
```

---

## Step 20 -- Ensembl genome sequence lists

The sequence names and lengths of the Ensembl genome FASTA, per organism and
release, for the checks of var `feature_chromosome`, ATAC peaks, the fragments
file and perturb `derived_genomic_regions`. Without a list these checks report
"not verified" (a warning).

```bash
docker-compose exec website bin/rake asap_data:load_genome_sequences
```

Read from the `.fai` index Ensembl publishes in `fasta/<species>/dna_index/`
(over HTTPS from ftp.ensembl.org and ftp.ebi.ac.uk), written to
`<ensembl data dir>/genome_sequences/<division>/<release>/<ensembl_db_name>.tsv`.
Options (environment variables):

| Variable | Default | Meaning |
|----------|---------|---------|
| `ASAP2_REMOTE_DB` | `asap_data_v8` | asap_data database whose organisms are loaded |
| `ENSEMBL_DATA_DIR` | first existing of `ENSEMBL_DATA_DIR`, `/mnt/asap_data/ensembl`, `<data_dir>/ensembl`, `$PROD_DATA_DIR/ensembl`, `$DATA_DIR/ensembl`, `/data/asap/ensembl` | Ensembl data directory; the lists go to `/mnt/asap_data/ensembl` when it exists (`ENSEMBL_MERGE_DATA_DIRS=true` reads several) |
| `ENSEMBL_DB_TYPES` | `vertebrates,metazoa,plants` | Ensembl divisions |
| `ENSEMBL_DB_NAME` | all | Comma list of Ensembl database names (e.g. `homo_sapiens,mus_musculus`) |
| `ORGANISM_ID` | all | One asap_data organism id |
| `ENSEMBL_RELEASES` | -- | Comma list of releases (replaces the range below) |
| `ENSEMBL_RELEASE_FROM` | first release with `dna_index`: 89 (Ensembl), 36 (Ensembl Genomes) | First release |
| `ENSEMBL_RELEASE_TO` | the organism's `latest_ensembl_release` | Last release |
| `ALLOW_FASTA_DOWNLOAD` | `false` | `true`: stream the whole FASTA of releases without `dna_index` (about 1 GB for a mammal) |
| `FORCE` | `false` | `true`: reload lists already stored |

The two flags take `true`, not `1`. Every release of every organism is long:
start with the releases projects use, e.g.
`docker-compose exec -e ENSEMBL_DB_NAME=homo_sapiens,mus_musculus -e ENSEMBL_RELEASES=110,115 website bin/rake asap_data:load_genome_sequences`.

---

## Step 21 -- Network: HTTPS to rest.uniprot.org

The `experimental_condition_ontology_term_id` check looks up UniProt accessions
(`uniprot:` / `anti-uniprot:` terms) at rest.uniprot.org, batched and cached 7
days (`Scfair::UniprotAccessionLookup`). The containers that run the compliance
jobs (`ScfairValidationJob`, `ScfairH5adValidationJob`,
`IsolatedComplianceValidationJob`: the job workers, and `website`) need
outbound HTTPS to rest.uniprot.org. When it cannot be reached, accessions are
checked for their format only ("not verified").

Settings (environment, read at boot):

| Variable | Default |
|----------|---------|
| `SCFAIR_UNIPROT_SEARCH_URL` | `https://rest.uniprot.org/uniprotkb/search` |
| `SCFAIR_UNIPROT_OPEN_TIMEOUT_SEC` | `5` |
| `SCFAIR_UNIPROT_READ_TIMEOUT_SEC` | `10` |

Check from a container (expect `status=:active`):

```bash
docker-compose exec website bin/rails runner 'p Scfair::UniprotAccessionLookup.new.lookup(["P05112"])'
```

---

## Step 22 -- Optional: file_formats rows for ZARR and H5MU

The upload form and the file format page already offer ZARR (`.zarr.zip`) and
H5MU (`.h5mu`) from `FileFormat::BUILT_IN` when `file_formats` has no row for
them (a row of the same name wins). To store them as rows (not synced by
step 15):

```bash
docker-compose exec website bin/rails runner 'FileFormat::BUILT_IN.each { |n, a| FileFormat.find_or_create_by!(name: n) { |f| f.assign_attributes(a) } }'
```

---

## Step 23 -- Remove COMPLIANCE_USE_EXTRACT_PIPELINE

The legacy Loom validator (`ScfairLoomValidatorService`, with
`ScfairLoomFileValidatorService`) was deleted: project compliance always uses
the extract-based file check, which was already the default
(`COMPLIANCE_USE_EXTRACT_PIPELINE` defaulted to `true`). The variable is no
longer read: remove it from the production `.env` / docker-compose
environment. If production had set it to `false`, project compliance reports
change to the extract-based checks.

---

## Step 24 -- Optional: read-only re-validation report

Re-validates project Loom files and compares pass/fail and counts with each
project's latest stored validation, without writing anything:

```bash
docker-compose exec website bin/rake compliance_audit:revalidate LIMIT=50 OUT=/tmp/revalidate.json
```

`PROJECT_IDS=1,2` restricts it to some projects; `MAX_ERRORS` (default 20)
caps the errors listed per project.

---

## Step 25 -- scFAIR file check: validator commit, run limits, upload cleanup

**Validator commit in reports.** Every compliance report records the SHA-256 of
the `rules.yaml` it used and the asap_web commit that produced it
(`Scfair::ValidatorProvenance`). The container sees only `src/`, so the commit
is read from the environment variable `ASAP_GIT_COMMIT`, else from a
`src/REVISION` file (one line, the commit hash; git-ignored). Write it at each
deploy, from the repository root:

```bash
git rev-parse HEAD > src/REVISION
```

(or set `ASAP_GIT_COMMIT` in the website environment). Without it, reports
show the rules hash and no commit.

**Run limits (optional).** The extractor and the fragments check run in the
`asap_run` container under `timeout` and `prlimit --as`. Defaults: 4 hours and
32 GB for the extractor, 4 hours and 16 GB for the fragments check. To change
them, set in the website environment `SCFAIR_EXTRACT_TIMEOUT_SECONDS`,
`SCFAIR_EXTRACT_MEMORY_GB`, `SCFAIR_FRAGMENTS_TIMEOUT_SECONDS`,
`SCFAIR_FRAGMENTS_MEMORY_GB`.

**Unfinished file-check uploads.** The recurring task
`expire_unfinished_compliance_uploads` (`src/config/recurring.yml`, every hour
at minute 37) deletes file-check browser uploads with no chunk for 24 hours.
It runs in the Solid Queue jobs process, as the other recurring tasks; no cron
entry is needed. A user or guest session may hold at most 3 unfinished
file-check uploads (10 per guest address).
