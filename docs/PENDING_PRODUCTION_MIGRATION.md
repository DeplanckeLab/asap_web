# Pending Production Migration

All database schema and data changes for production (`/srv/asap`), and which of them are
done by `./deploy_production.sh`, which by hand, and which must **not** be run on
production because production receives their result from dev.

What to run on dev first is in [PENDING_DEV_UPDATE.md](PENDING_DEV_UPDATE.md).

Run hand steps from `/srv/asap` with `docker compose exec website bin/rake ...`.

Last updated: 2026-12-22 (steps 13-27, December 2026; steps 1-12 date from 2026-02-20)

---

## Overview

### Do not run on production: synced from dev

The `sync` phase of `deploy_production.sh` (step 15) copies these tables from dev, matching
rows by id: `steps`, `std_methods`, `versions`, `docker_images`, `docker_builds`, `speeds`,
`news_items`, `cell_ontologies`, `ontology_term_types`, `upload_types`, `project_types`,
`compliance_schemas`, `statuses`, `tool_types`, `tools` (and the external catalog). A task or
hand edit that writes only to them is done on dev; on production it is useless, and a hand
edit there is overwritten by the next deploy.

| Step | Writes to |
|------|-----------|
| 2 -- YAML data updates | `steps` |
| 3, 4, 5 -- Version env_json | `versions` |
| 6 -- compliance_schemas seed | `compliance_schemas` |
| 11 -- integration std_method | `std_methods` |
| 13 -- asap_run rebuild, `reference_data:*` method tasks, `large_dataset_ok_v8_flags`, hand edits of method/step rows | the image (dev pins it; the sync promotes the pin), `steps`, `std_methods` |

### Done by `./deploy_production.sh`

Run it from any checkout on the host once dev is updated and tested. Phases: preflight,
backup, code, migrate, sync, ontologies, taxonomy, restart, checks (`--from <phase>`
resumes after a failure).

| Step | Phase |
|------|-------|
| 1, 14 -- schema migrations | `migrate` |
| 15 -- reference data and asap_run pin from dev | `sync` (dry run shown, then confirmed) |
| 7, 8, 16, 17, 18 -- ontology terms, lineages, ChEBI | `ontologies`: loads every ontology with no terms or parsed by an older parser (local file, else download), then `extract_ids_from_ontologies` when a lineage is missing or outdated. Runs after `sync`, so terms attach to dev's `cell_ontologies` ids. |
| 19 -- NCBI taxonomy | `taxonomy`, only when `ncbi_taxonomy_nodes` is empty |
| 25 -- `src/REVISION` | `code` |
| 18, 21, 23, 25 -- checks | `checks`: pending migrations, Cellosaurus names, CHEBI row and lineage, UniProt lookup, REVISION, `COMPLIANCE_USE_EXTRACT_PIPELINE` left in `.env` (reported, never fatal) |

### By hand on production

| When | Step | What |
|------|------|------|
| before | -- | Dev updated and tested ([PENDING_DEV_UPDATE.md](PENDING_DEV_UPDATE.md)), dev's commit pushed. The asap_run checkout `/srv/asap_run_new` is shared with dev: pulled once, for both. |
| before | 21, 23, 25 | Settings: outbound HTTPS to rest.uniprot.org; remove `COMPLIANCE_USE_EXTRACT_PIPELINE` from `.env`; optional run limits. |
| after | 9 | `compliance:backfill_mapping_ott` (`compliance_mappings` is not synced). 211 of 322 mappings had no type on 2026-12-18; some stay empty, as on dev. |
| after | 12 | `projects:fix_parsing_matrix_data_classes` (production's own annotations). |
| after | 13 (RAM) | Right after the deploy: convert `max_ram` from KB to MB by value (see step 13), then `build_pred_models` (from production only: the models folder is shared with dev). |
| optional | 20 | Genome sequence lists: `/mnt/asap_data/ensembl` is shared, so lists loaded from dev serve production too. |
| optional | 22, 24 | `file_formats` rows; read-only re-validation report. |
| optional | 15 | `./retag_asap_run_major.sh v8` |
| after (next release) | 26 | `build_pred_models` (JSON models, benchmark points). |
| after (next release) | 27 | `ASAP_PRED_MODELS_REFRESH=1` in production's `.env` (never dev's): nightly refresh of the JSON models. |

Already done on production (2026-12-18): steps 1-6, 7-8, 10 (no candidate project left).

---

## Step 1 -- Schema migrations

**Production:** `deploy_production.sh`, phase `migrate`.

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

**Production:** do not run (writes `steps`, synced from dev).

Applies one-off record updates defined in `db/data_updates.yml`:

```bash
docker-compose exec website bin/rake db:apply_data_updates
```

Currently sets `has_std_view = false` on the `parsing` step.

---

## Step 3 -- Version env_json: set default schema version

**Production:** do not run (writes `versions`, synced from dev).

Ensures every `Version` record has `cxg_schema_version` set in its `env_json`
(defaults to `7.1.0`). Idempotent -- skips records that already have it.

```bash
docker-compose exec website bin/rake versions:set_cxg_schema_version
```

---

## Step 4 -- Version env_json: migrate to compliance structure

**Production:** do not run (writes `versions`, synced from dev).

Restructures `env_json` from the old flat `validation` / `cxg_schema_version`
layout into the new nested `compliance` structure. Idempotent.

```bash
docker-compose exec website bin/rake versions:migrate_compliance_structure
```

---

## Step 5 -- Version env_json: rebrand to scFAIR

**Production:** do not run (writes `versions`, synced from dev).

Replaces CELLxGENE references in the `compliance` section with scFAIR
(source_url, source_schema_name, description). Must run after step 4.
Idempotent.

```bash
docker-compose exec website bin/rake versions:update_compliance_to_scfair
```

---

## Step 6 -- Seed compliance_schemas from env_json

**Production:** do not run (`compliance_schemas` is synced from dev; done on both).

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

**Production:** `deploy_production.sh`, phase `ontologies`.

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

**Production:** `deploy_production.sh`, phase `ontologies`.

Computes `parent_term_ids`, `lineage`, and `children_term_ids` for all
`CellOntologyTerm` records. Must run after step 7.

```bash
docker-compose exec website bin/rake extract_ids_from_ontologies
```

---

## Step 9 -- Backfill compliance mapping OTT references

**Production:** by hand, after the deploy (`compliance_mappings` is not synced).

Populates `ontology_term_type_id` on `compliance_mappings` records that were
created before that column existed. Must run after step 1 (migration adds the
column) and after step 7 (OTT records must have `field_group_id`).

```bash
docker-compose exec website bin/rake compliance:backfill_mapping_ott
```

---

## Step 10 -- Set project type for public single-cell projects

**Production:** by hand; done (no candidate project left on 2026-12-18).

Sets `project_type_id = 1` (Single-cell transcriptomics) for public projects
with more than 100 columns that don't already have it.

```bash
docker-compose exec website bin/rake projects:set_single_cell_for_public
```

---

## Step 11 -- Update integration std_method

**Production:** do not run (writes `std_methods`, synced from dev).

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

**Production:** by hand, after the deploy (production's own annotations).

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

## Step 13 -- asap_run v8.11, method definitions and prediction models

**Production:** do not run the rebuild, the method tasks or the hand edits of method and
step rows: they are done on dev ([PENDING_DEV_UPDATE.md](PENDING_DEV_UPDATE.md), D1-D4)
and reach production through the sync (step 15), which also moves production's asap_run
pin to dev's v8.11 build. The full list of changes of this release is in that file.

**By hand on production, after the deploy: RAM units and prediction models.**
`runs.max_ram` has been stored in MB since e016b22e (17 December 2025; GNU time's KB
before), but the models and every reader of a prediction used KB. `runs` and `del_runs`
are not synced, so production converts its own:

1. Convert with the `pid` rule of [PENDING_DEV_UPDATE.md](PENDING_DEV_UPDATE.md), D5: MB
   kept for runs created on or after 2025-12-17 that have a `pid` (SLURM runs), every other
   value divided by 1024, in `runs` and `del_runs`. Not by value: production has SLURM runs
   above 30 GB. Counts on 18 December (recount just before): `runs` 40,814 to convert, 2,522
   kept; `del_runs` 518,821 to convert, 2,161 kept. Do it right after the deploy: the
   deployed code reads every `max_ram` as MB.
2. Rebuild the models: `docker compose exec website bin/rake build_pred_models`. Run it
   from production only: the models folder `/data/asap/pred_models` is shared with dev.

Models built before keep working (read as linear) until rebuilt.

---

## Step 14 -- Schema migrations (December 2026)

**Production:** `deploy_production.sh`, phase `migrate`.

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

**Production:** `deploy_production.sh`, phase `sync`. The command below is what it runs.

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

**Production:** `deploy_production.sh`, phase `ontologies`, which picks local file or download per ontology. The commands below are for a manual run.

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

**Production:** `deploy_production.sh`, phase `ontologies`.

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

**Production:** `deploy_production.sh`, phases `ontologies` (load and lineage) and `checks`. Not loaded on production yet (2026-12-18).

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

**Production:** `deploy_production.sh`, phase `taxonomy`. Production has 2.7 million nodes: skipped.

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

**Production:** nothing to run: the lists are in the folder shared with dev (`/mnt/asap_data/ensembl`), loaded from dev ([PENDING_DEV_UPDATE.md](PENDING_DEV_UPDATE.md), D6). The deployed code must include the egress-proxy fix of `lib/asap_data/ensembl_genome_sequences.rb` (18 December) for any later run from production.

The sequence names and lengths of the Ensembl genome FASTA, per organism and
release, for the checks of ATAC peaks (var index `CHROM:START-END`), the
fragments file and perturb `derived_genomic_regions`: sequence names and end
positions. Without a list these checks report "not verified" (a warning).
The gene `feature_chromosome` check does not use these lists: it compares with
the gene tables of the annotation release.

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

**Production:** by hand (network); `deploy_production.sh` checks it in phase `checks`.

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

**Production:** optional, by hand (`file_formats` is not synced).

The upload form and the file format page already offer ZARR (`.zarr.zip`) and
H5MU (`.h5mu`) from `FileFormat::BUILT_IN` when `file_formats` has no row for
them (a row of the same name wins). To store them as rows (not synced by
step 15):

```bash
docker-compose exec website bin/rails runner 'FileFormat::BUILT_IN.each { |n, a| FileFormat.find_or_create_by!(name: n) { |f| f.assign_attributes(a) } }'
```

---

## Step 23 -- Remove COMPLIANCE_USE_EXTRACT_PIPELINE

**Production:** by hand (`.env`); `deploy_production.sh` warns in phase `checks` while it is set.

The legacy Loom validator (`ScfairLoomValidatorService`, with
`ScfairLoomFileValidatorService`) was deleted: project compliance always uses
the extract-based file check, which was already the default
(`COMPLIANCE_USE_EXTRACT_PIPELINE` defaulted to `true`). The variable is no
longer read: remove it from the production `.env` / docker-compose
environment. If production had set it to `false`, project compliance reports
change to the extract-based checks.

---

## Step 24 -- Optional: read-only re-validation report

**Production:** optional, by hand.

Re-validates project Loom files and compares pass/fail and counts with each
project's latest stored validation, without writing anything:

```bash
docker-compose exec website bin/rake compliance_audit:revalidate LIMIT=50 OUT=/tmp/revalidate.json
```

`PROJECT_IDS=1,2` restricts it to some projects; `MAX_ERRORS` (default 20)
caps the errors listed per project.

---

## Step 25 -- scFAIR file check: validator commit, run limits, upload cleanup

**Production:** `src/REVISION` is written by `deploy_production.sh` (phase `code`); run limits are optional settings.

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

---

# Next release (after the 18 December 2026 deploy)

## Step 26 -- asap_run v8.12 / v8.13 and prediction models

**Production:** the images are built on dev and their pin synced (dev D8, D10), and the
LogNormalize [Seurat], SLM [Seurat] and marker enrichment flags (dev D11), Find markers on Wilcoxon
and the obsolete approximate t-test (dev D16), the JackStraw step and the new PC defaults of UMAP,
t-SNE and clustering (dev D18), and the recommended PCA method (dev D19) come with the sync too;
nothing to run for them here.
scVI and the sketched CCA / RPCA integration come with the v8.13 image (dev D17).
The doublet and H5AD export scripts get their fixes when `/srv/asap_run_new` is pulled
(shared, mounted over the image).

**By hand on production, after the deploy:** rebuild the prediction models, from
production only (the folder `/data/asap/pred_models` is shared with dev):

```bash
docker compose exec website bin/rake build_pred_models
```

Run it once `src/lib/pred_benchmarks.json` is in the deployed commit (it is from the
January 2027 release on, dev D12). It prints, per
version, "JSON models: N written, M removed (K benchmark points)" before the R build; K = 0
means the file is missing. A method with fewer than 3 usable runs loses its old models (JSON
and R), which were trained on failed or pre-v8.11 runs, and shows "?" until it has some:
without the benchmark file, that is most methods tested on a million cells, since
production has few v8.11 runs yet. Details in dev D9.

## Step 27 -- Nightly refresh of the prediction models

**By hand on production, once:** add this line to production's `.env` (`/srv/asap/.env`), and to production's only.
Dev reads the same models folder (`/data/asap/pred_models`) and must never write it.

```bash
ASAP_PRED_MODELS_REFRESH=1
```

Then recreate the containers that read `.env` (`docker compose up -d`). Every night at 3:17, Solid Queue then
rebuilds `run_stats/<version>.json` and the JSON models with the code of `build_pred_models`, but not the R models
(they need `docker run`; step 26 builds them). These files also feed the new public page
`/std_methods/scalability` and the plot on each method's page. To check it at once, without waiting for the night:

```bash
docker compose exec website bin/rails runner 'p PredModelsRefreshJob.perform_now'
```

It prints, per version, the models written and removed. `nil` means the flag is not seen: the job logs
"ASAP_PRED_MODELS_REFRESH is not set: nothing done" and writes nothing.
