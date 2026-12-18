#!/usr/bin/env bash
# Deploy to PRODUCTION the asap_web commit that dev runs, with every database step in order.
# Run it from any checkout on the host (it works on PROD_DIR and reads DEV_DIR), once dev is tested.
#
# Phases (each one can be run again; --from <phase> resumes after a failure):
#   preflight   checks only: prod checkout clean, dev fully migrated, commits to deploy
#   backup      pg_dump of the production database into BACKUP_DIR
#   code        prod checkout fast-forwarded to dev's commit; src/REVISION written
#   migrate     rake db:migrate
#   sync        reference_data:steps_std_methods:sync_from_dev (dry run shown first, then confirmed):
#               steps, std_methods, the asap_run pin (rebuilds prod's compose asap_run when it changes),
#               the cell_ontologies list (ids as on dev) and the other reference tables
#   ontologies  terms of every ontology that has none or was parsed by an older parser (local file, else
#               download), then extract_ids_from_ontologies when a lineage is missing or outdated.
#               Runs after sync, so terms are attached to the final cell_ontologies ids.
#   taxonomy    ncbi_taxonomy:load_nodes, only when ncbi_taxonomy_nodes is empty
#   restart     website and jobs recreated (production precompiles its assets at startup)
#   checks      no pending migration, ontology and UniProt checks (reported, never fatal)
#
# Usage:
#   ./deploy_production.sh                 # all phases
#   ./deploy_production.sh --from sync     # resume at a phase
#   ./deploy_production.sh --only checks   # one phase
#
# Optional env:
#   PROD_DIR     (default /srv/asap)        production instance
#   DEV_DIR      (default /srv/asap2_test)  dev instance whose commit is deployed
#   BACKUP_DIR   (default /data/asap/dumps)
#   NGINX_CHECK_URL (default http://127.0.0.1:8080/)  prod nginx, checked after its restart
#   SKIP_BACKUP=1          no pg_dump (the nightly backups in /data/asap/backup still exist)
#   SKIP_COMPOSE=1         passed to sync_from_dev: do not rebuild prod's asap_run image
#   SKIP_EXTERNAL_CATALOG=1  passed to sync_from_dev
#   ASSUME_YES=1           answer yes to every confirmation (not recommended)
#
# Not done here (release-specific or optional, see docs/PENDING_PRODUCTION_MIGRATION.md):
#   asap_data:load_genome_sequences, retag_asap_run_major.sh, .env changes.

set -Eeuo pipefail  # -E: the ERR trap below also fires inside the phase functions

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=asap_run_common.sh
source "${SCRIPT_DIR}/asap_run_common.sh"

PROD_DIR="${PROD_DIR:-/srv/asap}"
DEV_DIR="${DEV_DIR:-/srv/asap2_test}"
BACKUP_DIR="${BACKUP_DIR:-/data/asap/dumps}"
NGINX_CHECK_URL="${NGINX_CHECK_URL:-http://127.0.0.1:8080/}"
PHASES=(preflight backup code migrate sync ontologies taxonomy restart checks)

FROM=""; ONLY=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --from) FROM="${2:-}"; shift 2 ;;
    --only) ONLY="${2:-}"; shift 2 ;;
    -h|--help) sed -n '2,36p' "$0"; exit 0 ;;
    *) echo "Unknown argument: $1"; exit 1 ;;
  esac
done
for p in "${FROM}" "${ONLY}"; do
  if [[ -n "${p}" && ! " ${PHASES[*]} " =~ " ${p} " ]]; then
    echo "Unknown phase: ${p} (phases: ${PHASES[*]})"; exit 1
  fi
done

TS="$(date +%Y%m%d_%H%M%S)"
mkdir -p "${PROD_DIR}/log"
LOG="${PROD_DIR}/log/deploy_production_${TS}.log"
exec > >(tee -a "${LOG}") 2>&1
echo "Log: ${LOG}"

prod() { (cd "${PROD_DIR}" && docker compose "$@"); }
dev()  { (cd "${DEV_DIR}" && docker compose "$@"); }
# Ruby in the prod (or dev) website container; prints only the lines the code prefixes with RESULT=.
prod_rb() { prod exec -T website bin/rails runner "$1" 2>>"${LOG}" | sed -n 's/^RESULT=//p'; }
dev_rb()  { dev exec -T website bin/rails runner "$1" 2>>"${LOG}" | sed -n 's/^RESULT=//p'; }
rake()    { echo "+ rake $*"; prod exec -T "${RAKE_ENV[@]}" website bin/rake "$@"; }
RAKE_ENV=()

ask() {
  [[ "${ASSUME_YES:-}" == "1" ]] && { echo "$1 [y/N] y (ASSUME_YES)"; return 0; }
  confirm_yes "$1" || { echo "Stopped. Resume with: $0 --from ${CURRENT}"; exit 1; }
}
phase_header() { CURRENT="$1"; echo; echo "=== [$(date +%H:%M:%S)] phase: $1"; }
CURRENT="start"
trap 'echo "FAILED at line ${LINENO} (phase ${CURRENT}); details in ${LOG}. Resume with: $0 --from ${CURRENT}"' ERR

DEV_COMMIT="$(git -C "${DEV_DIR}" rev-parse HEAD)"

phase_preflight() {
  if [[ -n "$(git -C "${PROD_DIR}" status --porcelain --untracked-files=no)" ]]; then
    echo "The prod checkout has local changes:"; git -C "${PROD_DIR}" status --short --untracked-files=no
    exit 1
  fi
  if [[ -n "$(git -C "${DEV_DIR}" status --porcelain --untracked-files=no)" ]]; then
    echo "Warning: the dev checkout has uncommitted changes; they are not deployed (only commit ${DEV_COMMIT:0:8})."
  fi
  git -C "${PROD_DIR}" fetch -q origin
  if ! git -C "${PROD_DIR}" cat-file -e "${DEV_COMMIT}^{commit}" 2>/dev/null; then
    echo "Dev's commit ${DEV_COMMIT:0:8} is not on origin: push it first."; exit 1
  fi
  local prod_head; prod_head="$(git -C "${PROD_DIR}" rev-parse HEAD)"
  if ! git -C "${PROD_DIR}" merge-base --is-ancestor "${prod_head}" "${DEV_COMMIT}"; then
    echo "Prod's commit ${prod_head:0:8} is not an ancestor of dev's ${DEV_COMMIT:0:8}: no fast-forward possible."; exit 1
  fi

  local pending
  pending="$(dev_rb 'puts "RESULT=#{ActiveRecord::Base.connection_pool.migration_context.needs_migration?}"')"
  if [[ "${pending}" != "false" ]]; then
    echo "Dev has pending migrations (or could not be asked: '${pending}'). Migrate and test dev first."; exit 1
  fi

  echo "Prod runs ${prod_head:0:8}; dev runs ${DEV_COMMIT:0:8}."
  echo "Commits to deploy: $(git -C "${PROD_DIR}" rev-list --count "${prod_head}..${DEV_COMMIT}")"
  # git stops after 20 itself: "| head -20" killed git log with SIGPIPE, which pipefail turned into a silent exit
  git -C "${PROD_DIR}" log --oneline -20 "${prod_head}..${DEV_COMMIT}"
  echo "New migrations:"
  git -C "${PROD_DIR}" diff --name-only --diff-filter=A "${prod_head}" "${DEV_COMMIT}" -- src/db/migrate | sed 's/^/  /'
  echo "asap_run pin: dev $(dev_rb 'puts "RESULT=#{DockerImage.where.not(runtime_tag: nil).pluck(:tag, :runtime_tag).inspect}"'), prod $(prod_rb 'puts "RESULT=#{DockerImage.where.not(runtime_tag: nil).pluck(:tag, :runtime_tag).inspect}"')"
  ask "Deploy ${DEV_COMMIT:0:8} to production (${PROD_DIR})?"
}

phase_backup() {
  if [[ "${SKIP_BACKUP:-}" == "1" ]]; then echo "SKIP_BACKUP=1: no dump"; return; fi
  mkdir -p "${BACKUP_DIR}"
  local out="${BACKUP_DIR}/asap_production_${TS}.dump"
  echo "pg_dump -> ${out} (12 GB database: several minutes)"
  prod exec -T postgres sh -c 'pg_dump -p 5434 -U "$POSTGRES_USER" -Fc "$POSTGRES_DB"' > "${out}"
  ls -lh "${out}"
}

phase_code() {
  git -C "${PROD_DIR}" fetch -q origin
  git -C "${PROD_DIR}" merge --ff-only "${DEV_COMMIT}"
  git -C "${PROD_DIR}" rev-parse HEAD > "${PROD_DIR}/src/REVISION"
  echo "Prod checkout at $(git -C "${PROD_DIR}" log -1 --format='%h %s'); src/REVISION written."
}

phase_migrate() {
  rake db:migrate
}

phase_sync() {
  local extra=()
  [[ "${SKIP_COMPOSE:-}" == "1" ]] && extra+=(-e SKIP_COMPOSE=1)
  [[ "${SKIP_EXTERNAL_CATALOG:-}" == "1" ]] && extra+=(-e SKIP_EXTERNAL_CATALOG=1)
  RAKE_ENV=(-e RAILS_ENV=production -e DRY_RUN=1 -e VERBOSE=1 "${extra[@]}")
  rake reference_data:steps_std_methods:sync_from_dev
  ask "Dry run above. Apply sync_from_dev for real (deletes the prod-only rows it listed)?"
  RAKE_ENV=(-e RAILS_ENV=production "${extra[@]}")
  rake reference_data:steps_std_methods:sync_from_dev
  RAKE_ENV=()
}

phase_ontologies() {
  local dup
  dup="$(prod_rb 'd = CellOntology.group(:tag).having("count(*) > 1").count; puts "RESULT=#{d.keys.join(",")}"')"
  if [[ -n "${dup}" ]]; then echo "Several cell_ontologies rows for: ${dup}. Fix before loading terms."; exit 1; fi

  # One line per ontology to load: "<tag> local" (file present) or "<tag> download".
  local plan
  plan="$(prod_rb '
    dir = Pathname.new((defined?(APP_CONFIG) && APP_CONFIG[:data_dir]).presence || ENV["DATA_DIR"].presence || "/data/asap/") + "ontologies"
    v = AsapData::OntologyOboParsing::FORMAT_VERSION
    CellOntology.where(obsolete: false).where.not(file_url: [nil, ""]).where.not(format: [nil, ""]).order(:id).each do |co|
      empty = !CellOntologyTerm.where(cell_ontology_id: co.id).exists?
      next unless empty || co.obo_format_version.to_i < v
      puts "RESULT=#{co.tag} #{File.exist?(dir + "#{co.id}.#{co.format}") ? "local" : "download"}"
    end')"
  local loaded=0
  if [[ -z "${plan}" ]]; then
    echo "Every ontology is loaded with the current parser."
  else
    echo "Ontologies to load:"; echo "${plan}" | sed 's/^/  /'
    while read -r tag mode; do
      if [[ "${mode}" == "local" ]]; then
        RAKE_ENV=(-e SKIP_DOWNLOAD=1 -e "ONTOLOGY_TAG=${tag}")
      else
        RAKE_ENV=(-e "ONTOLOGY_TAG=${tag}")
      fi
      rake load_ontologies
      loaded=1
    done <<< "${plan}"
    RAKE_ENV=()
  fi

  local outdated
  outdated="$(prod_rb '
    v = AsapData::OntologyIsaLineage::FORMAT_VERSION
    t = CellOntology.where(obsolete: false).select { |co| co.isa_lineage_version.to_i < v && CellOntologyTerm.where(cell_ontology_id: co.id).exists? }.map(&:tag)
    puts "RESULT=#{t.join(",")}"')"
  if [[ "${loaded}" == "1" || -n "${outdated}" ]]; then
    echo "Lineages to compute (all ontologies)${outdated:+; outdated: ${outdated}}"
    rake extract_ids_from_ontologies
  else
    echo "Every lineage is current."
  fi
}

phase_taxonomy() {
  local n; n="$(prod_rb 'puts "RESULT=#{NcbiTaxonomyNode.count}"')"
  echo "ncbi_taxonomy_nodes: ${n} rows"
  if [[ "${n}" == "0" ]]; then rake ncbi_taxonomy:load_nodes; fi
}

phase_restart() {
  prod up -d --force-recreate website jobs
  echo "Waiting for Puma (assets are precompiled first)..."
  local i
  for i in $(seq 1 120); do
    if prod exec -T website bash -c 'exec 3<>/dev/tcp/127.0.0.1/3000' 2>/dev/null; then
      echo "website answers on port 3000."
      restart_nginx
      return
    fi
    sleep 5
  done
  echo "website did not answer within 10 minutes: see 'docker compose logs website' in ${PROD_DIR}."; exit 1
}

# The recreated website container has a new IP; nginx keeps the old one (upstream resolved at
# startup) and answers 502 to every request until it is restarted.
restart_nginx() {
  prod restart nginx
  local i code
  for i in $(seq 1 12); do
    code="$(curl -s -o /dev/null -w '%{http_code}' "${NGINX_CHECK_URL}" || true)"
    if [[ "${code}" =~ ^[23] ]]; then echo "nginx serves ${NGINX_CHECK_URL}: HTTP ${code}."; return; fi
    sleep 5
  done
  echo "nginx still answers HTTP ${code:-none} on ${NGINX_CHECK_URL}: the site is down, see 'docker compose logs nginx' in ${PROD_DIR}."; exit 1
}

phase_checks() {
  local warn=0 r
  check() { # <label> <expected> <ruby printing RESULT=...>
    r="$(prod_rb "$3")" || r="error, see log"
    if [[ "${r}" == "$2" ]]; then echo "  ok    $1: ${r}"; else echo "  WARN  $1: ${r:-<no answer>} (expected $2)"; warn=1; fi
  }
  echo "Checks:"
  check "pending migrations" "false" 'puts "RESULT=#{ActiveRecord::Base.connection_pool.migration_context.needs_migration?}"'
  check "Cellosaurus names with a leading space" "0" 'puts "RESULT=#{CellOntologyTerm.joins(:cell_ontology).where(cell_ontologies: { tag: "CVCL" }).where("cell_ontology_terms.name LIKE ?", " %").count}"'
  check "CHEBI rows" "1" 'puts "RESULT=#{CellOntology.where(tag: "CHEBI").count}"'
  check "CHEBI:28262 descends from CHEBI:24431" "yes" 'puts "RESULT=#{Scfair::OntologyLineageResolver.new.descent("CHEBI:28262", "CHEBI:24431")}"'
  check "UniProt lookup" "active" 'puts "RESULT=#{Scfair::UniprotAccessionLookup.new.lookup(["P05112"])["P05112"]&.status}"'
  check "REVISION = deployed commit" "${DEV_COMMIT}" 'puts "RESULT=#{File.read(Rails.root.join("REVISION")).strip rescue "missing"}"'
  if grep -qs COMPLIANCE_USE_EXTRACT_PIPELINE "${PROD_DIR}/.env" "${PROD_DIR}/.env.prod"; then
    echo "  WARN  COMPLIANCE_USE_EXTRACT_PIPELINE is still set in ${PROD_DIR}/.env*: no longer read, remove it"; warn=1
  fi
  [[ "${warn}" == "0" ]] && echo "All checks passed." || echo "Some checks need a look (see WARN lines)."
}

started=0
for p in "${PHASES[@]}"; do
  if [[ -n "${ONLY}" ]]; then [[ "${p}" == "${ONLY}" ]] || continue
  elif [[ -n "${FROM}" && "${started}" == "0" ]]; then [[ "${p}" == "${FROM}" ]] || continue
  fi
  started=1
  phase_header "${p}"
  "phase_${p}"
done
echo; echo "Done. Log: ${LOG}"
