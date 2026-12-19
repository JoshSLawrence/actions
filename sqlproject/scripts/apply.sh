#!/usr/bin/env bash
#
# Publishes a plan made by sqlproject/scripts/plan.sh -- exactly that plan:
# its digest must match the plan job's, the target comes from the plan, not
# from inputs, and the arguments are built only from the plan directory. It
# first plans again against the live database; if that report differs from
# the reviewed one, or the database's existence does (the plan said whether
# Publish creates it: create-database), the database changed since and
# nothing is published.
#
# Environment variables:
#   WORKING_DIR - the SQL project's folder (required). Its mise.toml pins
#                 the tools, or those in the folders above it do
#   SHARED_MISE_CONFIG
#               - a mise config the project shares with others, relative to
#                 the repository root, read instead of the folders above
#                 (default: none)
#   PLAN_DIR    - the downloaded plan artifact (default:
#                 $RUNNER_TEMP/sqlproject-plan)
#   PLAN_SHA256 - expected digest, from the plan job (required in GitHub
#                 Actions)
#   WORK_DIR    - scratch directory, deleted at the end (default:
#                 $RUNNER_TEMP/sqlproject-apply-work)
#   SQL_USER, SQL_PASSWORD
#               - SQL authentication (the apply's sql-user input and
#                 sql-password secret): both, or neither for Entra ID (a
#                 token from az, so azure/login first). Certificate
#                 validation is the plan's profile's.
#   SQL_AUTH    - entra or sql, to override the choice above
#

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=shared/scripts/common.sh
source "$SCRIPT_DIR/../../shared/scripts/common.sh"
# shellcheck source=sqlproject/scripts/sqlproject.sh
source "$SCRIPT_DIR/sqlproject.sh"

export DOTNET_CLI_TELEMETRY_OPTOUT="${DOTNET_CLI_TELEMETRY_OPTOUT:-1}"
export DOTNET_NOLOGO="${DOTNET_NOLOGO:-1}"
export DACFX_TELEMETRY_OPTOUT="${DACFX_TELEMETRY_OPTOUT:-1}"

ensure_mise
require_tool jq

TMP_ROOT="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
PLAN_DIR="${PLAN_DIR:-$TMP_ROOT/sqlproject-plan}"
WORK_DIR="${WORK_DIR:-$TMP_ROOT/sqlproject-apply-work}"
SQL_AUTH="$(sql_auth_mode)"
# The password reaches SqlPackage only through its response file (sql_run,
# in this shell), so keep it out of every child process's environment
export -n SQL_PASSWORD
log_config WORKING_DIR PLAN_DIR PLAN_SHA256 SQL_AUTH SQL_USER

rm -rf "$WORK_DIR"
mkdir -p "$WORK_DIR"
WORK_DIR="$(cd "$WORK_DIR" && pwd)"
cleanup() {
  sql_cleanup_run
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

auth_problems="$(sql_auth_problems)"
if [ -n "$auth_problems" ]; then
  while IFS= read -r line; do log_error "$line"; done <<< "$auth_problems"
  exit 1
fi

sql_verify_plan "$PLAN_DIR" || exit 1
PLAN_DIR="$(cd "$PLAN_DIR" && pwd)"
TARGET="$PLAN_DIR/deploy/target.json"

if [ "$(jq -r .service "$TARGET")" != "sqlproject" ]; then
  log_error "The plan at ${PLAN_DIR} isn't a SQL project plan. Download the sqlproject/plan artifact there."
  exit 1
fi
if [ "$(jq -r .offline "$TARGET")" = true ]; then
  log_error "This plan was made against a dacpac (target-dacpac), not the database, so it can't be published. Plan with target-dacpac empty."
  exit 1
fi
server="$(jq -r .server "$TARGET")"
database="$(jq -r .database "$TARGET")"
dacpac="$(jq -r .dacpac "$TARGET")"
log_info "Publishing ${dacpac} to ${database} on ${server}"

# Exactly what the workflow's Set up tools step installs (required-tools)
tools=(dotnet dotnet:microsoft.sqlpackage yq)
if [ "$SQL_AUTH" = entra ]; then
  tools+=(azure-cli)
fi
cd_working_dir_for_tools "${tools[@]}"
for tool in "${tools[@]}"; do
  require_mise_tool "$tool"
done

# Defense in depth: the plan job fails a plan with possible data loss that
# isn't allowed, so none should get here
planned_json="$(sql_report_json "$PLAN_DIR/deploy/deploy-report.xml")" || exit 1
if [ -n "$(sql_data_loss "$planned_json")" ] && [ "$(jq -r .allow_data_loss "$TARGET")" != true ]; then
  log_error "The plan has possible data loss, and allow-data-loss is off, so it can't be published. Change the project to avoid the loss, or re-run the workflow with allow-data-loss on."
  exit 1
fi

mapfile -t common_args < <(sql_common_args "$PLAN_DIR")

# Plan again, against the database as it is now: SqlPackage's equivalent of
# OpenTofu's saved plan going stale
log_step "Check the database is as planned"
SQL_ONLINE=true
sql_run DeployReport "$WORK_DIR/live.log" "${common_args[@]}" "/OutputPath:${WORK_DIR}/live-report.xml" || {
  log_error "SqlPackage couldn't report on ${database}. The runner must reach ${server} (a private endpoint needs a runner in the network), and $(sql_identity) must be a user of ${database} that can deploy, over a connection whose certificate validates (or TrustServerCertificate=True in the profile's connection string)."
  exit 1
}
live_json="$(sql_report_json "$WORK_DIR/live-report.xml")" || exit 1
if [ "$(jq -cS . <<< "$planned_json")" != "$(jq -cS . <<< "$live_json")" ]; then
  log_error "${database} changed since this plan (someone deployed or changed it), so the plan no longer describes what Publish would do. Re-run the workflow to plan again."
  log_info "Planned:"
  sql_report_lines "$planned_json" | sed 's/^/  /'
  log_info "Now:"
  sql_report_lines "$live_json" | sed 's/^/  /'
  exit 1
fi
log_success "The database still yields the planned report"

# A report doesn't show whether the database exists (a missing one lists the
# same creates as an empty one), so ask the script: Publish creates the
# database only if the reviewed plan said it would
sql_run Script "$WORK_DIR/live-script.log" "${common_args[@]}" "/OutputPath:${WORK_DIR}/live-script.sql" || {
  log_error "SqlPackage couldn't script the publish to ${database}. The runner must reach ${server}, and $(sql_identity) must be able to deploy there."
  exit 1
}
creates_now=false
sql_missing_database "$WORK_DIR/live-script.sql" && creates_now=true
if [ "$creates_now" != "$(jq -r '.creates_database // false' "$TARGET")" ]; then
  if [ "$creates_now" = true ]; then
    log_error "${database} no longer exists on ${server}, but the plan was made against it, so Publish would create it unreviewed. Re-run the workflow to plan again."
  else
    log_error "${database} now exists on ${server}, but the plan was to create it. Re-run the workflow to plan against the database as it is."
  fi
  exit 1
fi
if [ "$creates_now" = true ] && [ "$(jq -r '.create_database // false' "$TARGET")" != true ]; then
  # Defense in depth: the plan job fails a missing database without
  # create-database, so none should get here
  log_error "The plan creates ${database}, but create-database is off. Create the database first, or re-run the workflow with create-database on."
  exit 1
fi
if [ "$creates_now" = true ]; then
  log_info "${database} doesn't exist on ${server}: Publish creates it, as planned"
fi

log_step "Publish"
if ! sql_run Publish "$WORK_DIR/publish.log" "${common_args[@]}"; then
  if [ "$creates_now" = true ]; then
    log_error "Publish failed. Creating a database needs $(sql_identity) to be allowed to (on Azure SQL, the server's admin or a member of dbmanager in master; on SQL Server, CREATE ANY DATABASE). Check whether ${database} was created, fix the error above, and re-run the workflow to plan again."
    exit 1
  fi
  log_error "Publish failed; some changes may be live (SqlPackage deploys in steps; IncludeTransactionalScripts in the profile makes it all-or-nothing where possible). Fix the error above and push to plan again, or roll back by running the workflow on the target branch."
  exit 1
fi

echo "### ✅ Published \`${dacpac}\` to \`${database}\` on \`${server}\` (plan sha256 \`${PLAN_SHA256:-unknown}\`)" | append_step_summary
log_summary "Published ${dacpac} to ${database} on ${server}"
