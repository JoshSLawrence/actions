#!/usr/bin/env bash
#
# Tests the SQL project scripts offline, with stubs for the tools that need
# a network or a database (mise, dotnet, sqlpackage, az, gh): names
# (names.sh), input validation and the deployment matrix (deployments.sh),
# the build and its deployment-scripts comparison (build.sh, in throwaway Git
# repositories), the report parser, the plan (plan.sh: arguments per deploy
# mode, summaries, data loss, offline plans), how SqlPackage is run with a
# secret (a response file: never on a command line, never in a log or the
# plan), the apply (apply.sh: every refusal, and that it publishes with the
# plan's own arguments), the mise configs (which pins the real mise reads
# with its search, with mise-config and, for the other areas, from the module
# alone; that each job's steps agree on its tools; the errors, the stale-plan
# paths, the base commit's, and that every step of the workflows asks for the
# same), and two shared pieces the area depends on: the PR comment's
# blocked-reason and the stale-plan check's sibling profiles. The real
# SqlPackage is covered by engine-test.sh. Run by pre-commit and CI. Needs
# git, jq, mise, yq (the repository's pinned one), zip and unzip.
#

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPTS="$REPO_ROOT/sqlproject/scripts"
CANNED="$REPO_ROOT/tests/sqlproject/fixtures"
# shellcheck source=shared/scripts/common.sh
source "$REPO_ROOT/shared/scripts/common.sh"

# Never inherit a repository from a caller (a pre-commit hook sets GIT_DIR and
# friends): every git command below must act on a throwaway repository
while IFS= read -r git_var; do
  unset "$git_var"
done < <(git rev-parse --local-env-vars)

# The scripts behave differently under GitHub Actions (they mask secrets with
# workflow commands and require PLAN_SHA256), so run as a plain shell even
# when this test itself runs in a job; the Actions behavior has its own cases
unset GITHUB_ACTIONS

require_tool git
# yq runs for real (the mise stub below hands it on), and so does jq. A mise
# shim picks its version by the current directory, and fails in one whose
# config isn't trusted; the cases run in temp directories outside the
# repository. So resolve both now, from the repository's root (where yq is
# pinned), and take mise's shims off PATH
require_tool mise
REAL_MISE="$(command -v mise)"
export REAL_MISE
tool_dirs=""
for tool in jq yq; do
  if tool_path="$(cd "$REPO_ROOT" && mise which "$tool" 2> /dev/null)"; then
    tool_dirs+="$(dirname "$tool_path"):"
  fi
done
PATH="${tool_dirs}$(tr ':' '\n' <<< "$PATH" | grep -v '/mise/shims/*$' | paste -sd: -)"
require_tool jq
require_tool yq
require_tool zip
require_tool unzip

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK:?}"' EXIT
failures=0
cases=0

# --- Stubs -----------------------------------------------------------------------------
#
# First on PATH, so the scripts' `mise exec -- <tool>` runs them. mise itself
# dispatches to a stub of the tool when there is one, else to the real one
# (yq), and records the shared config each tool ran with, the folders mise
# would search and the tools it may install. Which configs it reads is always
# the real mise's answer; with STUB_REAL_MISE, so is what is pinned.

STUBS="$WORK/stubs"
STUB_LOG="$WORK/stub-log"
mkdir -p "$STUBS" "$STUB_LOG/calls"
export STUBS STUB_LOG CANNED

cat > "$STUBS/mise" << 'STUB'
#!/usr/bin/env bash
case "${1:-}" in
  exec)
    shift
    [ "${1:-}" = "--" ] && shift
    tool="$1"
    shift
    echo "${MISE_GLOBAL_CONFIG_FILE:-}" >> "$STUB_LOG/mise.log"
    echo "${MISE_CEILING_PATHS:-} ${MISE_TRUSTED_CONFIG_PATHS:-}" >> "$STUB_LOG/scope.log"
    echo "${MISE_ENABLE_TOOLS-everything}" >> "$STUB_LOG/tools.log"
    if [ -x "$STUBS/$tool" ]; then
      exec "$STUBS/$tool" "$@"
    fi
    PATH="${PATH#"$STUBS":}" exec "$tool" "$@"
    ;;
  install)
    echo "${MISE_ENABLE_TOOLS-everything}" >> "$STUB_LOG/tools.log"
    exit "${STUB_INSTALL_EXIT:-0}"
    ;;
  config)
    # Its own directories, so it leaves nothing on this machine
    MISE_DATA_DIR="$STUB_LOG/mise/data" MISE_STATE_DIR="$STUB_LOG/mise/state" \
      MISE_CACHE_DIR="$STUB_LOG/mise/cache" exec "$REAL_MISE" "$@"
    ;;
  current)
    [ -z "${STUB_REAL_MISE:-}" ] || exec "$REAL_MISE" "$@"
    case " ${MISE_PINNED:-dotnet dotnet:microsoft.sqlpackage yq azure-cli} " in
      *" $2 "*) echo "1.0.0" ;;
    esac
    ;;
esac
exit 0
STUB

# Records its argv and the response file (and its mode), then writes canned
# reports and scripts. Env: STUB_REPORT, STUB_KEPT, STUB_SCRIPT (canned
# names), STUB_FAIL (an action to fail), STUB_PUBLISH_EXIT, STUB_ECHO_SECRET
# (echo the secret lines, as SqlPackage does with malformed arguments).
cat > "$STUBS/sqlpackage" << 'STUB'
#!/usr/bin/env bash
rsp="${1#@}"
printf '%s\n' "$@" >> "$STUB_LOG/argv.log"
n=$(($(find "$STUB_LOG/calls" -name '*.rsp' | wc -l) + 1))
cp "$rsp" "$STUB_LOG/calls/$n.rsp"
(stat -c %a "$rsp" 2> /dev/null || stat -f %Lp "$rsp") > "$STUB_LOG/calls/$n.mode"
# Whether the password reached SqlPackage's environment (it must not)
if [ -n "${SQL_PASSWORD+set}" ]; then
  echo "SQL_PASSWORD" >> "$STUB_LOG/env.log"
fi
action="" out=""
while IFS= read -r line; do
  line="${line#\"}"
  line="${line%\"}"
  case "$line" in
    /Action:*) action="${line#/Action:}" ;;
    /OutputPath:*) out="${line#/OutputPath:}" ;;
    /AccessToken:* | /TargetPassword:*)
      if [ -n "${STUB_ECHO_SECRET:-}" ]; then
        echo "*** Unrecognized command line argument '${line#*:}'"
      fi
      ;;
  esac
done < "$rsp"
echo "$action" >> "$STUB_LOG/actions.log"
if [ "${STUB_FAIL:-}" = "$action" ]; then
  echo "stub sqlpackage: ${action} failed"
  exit 1
fi
case "$action" in
  DeployReport)
    case "$out" in
      *kept-report.xml) cp "$CANNED/report-${STUB_KEPT:-kept}.xml" "$out" ;;
      *) cp "$CANNED/report-${STUB_REPORT:-changes}.xml" "$out" ;;
    esac
    ;;
  Script) cp "$CANNED/${STUB_SCRIPT:-script.sql}" "$out" ;;
  Publish) exit "${STUB_PUBLISH_EXIT:-0}" ;;
esac
echo "stub sqlpackage: ${action} done"
STUB

cat > "$STUBS/az" << 'STUB'
#!/usr/bin/env bash
echo "az $*" >> "$STUB_LOG/az.log"
echo "FAKE.TOKEN.VALUE"
STUB

# build writes <project name>.dacpac (a zip) holding the cwd's
# Scripts/Script.{Pre,Post}Deployment.sql as predeploy.sql/postdeploy.sql,
# and a stray file to be cleaned; msbuild -getProperty prints the name.
cat > "$STUBS/dotnet" << 'STUB'
#!/usr/bin/env bash
case "$1" in
  build)
    [ -z "${STUB_DOTNET_FAIL:-}" ] || {
      echo "error SQL71501: stub build error"
      exit 1
    }
    project="$2"
    shift 2
    out=""
    while [ $# -gt 0 ]; do
      [ "$1" = "-o" ] && out="$2"
      shift
    done
    name="$(basename "$project" .sqlproj)"
    tmp="$(mktemp -d)"
    echo "<model/>" > "$tmp/model.xml"
    [ ! -f Scripts/Script.PreDeployment.sql ] || cp Scripts/Script.PreDeployment.sql "$tmp/predeploy.sql"
    [ ! -f Scripts/Script.PostDeployment.sql ] || cp Scripts/Script.PostDeployment.sql "$tmp/postdeploy.sql"
    mkdir -p "$out"
    (cd "$tmp" && zip -q "$out/$name.dacpac" ./*)
    echo stray > "$out/$name.pdb"
    rm -rf "$tmp"
    ;;
  msbuild)
    echo "${STUB_TARGET_NAME:-$(basename "$2" .sqlproj)}"
    ;;
esac
STUB

# Records the comment body the PR comment script posts, and compares the
# target branch with the plan's commit: one new commit, changing STUB_CHANGED
cat > "$STUBS/gh" << 'STUB'
#!/usr/bin/env bash
case "$*" in
  *"/compare/"*)
    jq -n --arg file "$STUB_CHANGED" '{status: "ahead", ahead_by: 1, behind_by: 0, files: [{filename: $file}]}'
    ;;
  *"pulls/"*"--jq .head.sha"*) echo "abc1234def" ;;
  *"--paginate"*) ;;
  *"--input -"*) cat > "$STUB_LOG/gh-body.json" ;;
esac
STUB
chmod +x "$STUBS"/*
export PATH="$STUBS:$PATH"

# --- Harness -----------------------------------------------------------------------------

# Run a script with extra env (VAR=value arguments), from the current
# directory. The exit code is in $status, the log in $WORK/log and the step
# outputs in $WORK/output.
# Usage: run <script> [VAR=value ...]
run() {
  local script="$1"
  shift
  : > "$WORK/output"
  set +e
  env GITHUB_OUTPUT="$WORK/output" RUNNER_TEMP="$WORK/runner" "$@" "$SCRIPTS/$script" > "$WORK/log" 2>&1
  status=$?
  set -e
}

# Print an output of the last run
output() {
  sed -n "s/^${1}=//p" "$WORK/output" | tail -1
}

# Usage: expect "<case name>" "<expected>" "<actual>"
expect() {
  cases=$((cases + 1))
  if [ "$3" == "$2" ]; then
    log_success "$1"
  else
    log_error "$1: expected '$2', got '$3'"
    sed 's/^/    /' "$WORK/log" >&2 || true
    failures=$((failures + 1))
  fi
}

# Usage: expect_log "<case name>" "<text the last run's log has>"
expect_log() {
  cases=$((cases + 1))
  if grep -qF -- "$2" "$WORK/log"; then
    log_success "$1"
  else
    log_error "$1: '$2' isn't in the log:"
    sed 's/^/    /' "$WORK/log" >&2
    failures=$((failures + 1))
  fi
}

# Usage: expect_not_log "<case name>" "<text the last run's log lacks>"
expect_not_log() {
  cases=$((cases + 1))
  if grep -qF -- "$2" "$WORK/log"; then
    log_error "$1: '$2' is in the log:"
    sed 's/^/    /' "$WORK/log" >&2
    failures=$((failures + 1))
  else
    log_success "$1"
  fi
}

# Usage: expect_file_has "<case name>" "<file>" "<text>"
expect_file_has() {
  cases=$((cases + 1))
  if grep -qF -- "$3" "$2"; then
    log_success "$1"
  else
    log_error "$1: '$3' isn't in ${2}:"
    sed 's/^/    /' "$2" >&2
    failures=$((failures + 1))
  fi
}

# Usage: expect_file_lacks "<case name>" "<file>" "<text>"
expect_file_lacks() {
  cases=$((cases + 1))
  if grep -qF -- "$3" "$2"; then
    log_error "$1: '$3' is in ${2}:"
    sed 's/^/    /' "$2" >&2
    failures=$((failures + 1))
  else
    log_success "$1"
  fi
}

# Usage: expect_refused "<case name>" "<text the refusal says>" <script> [VAR=value ...]
expect_refused() {
  local name="$1" text="$2" script="$3"
  shift 3
  run "$script" "$@"
  cases=$((cases + 1))
  if [ "$status" -eq 0 ]; then
    log_error "${name}: it succeeded"
    failures=$((failures + 1))
  elif grep -qF -- "$text" "$WORK/log"; then
    log_success "$name"
  else
    log_error "${name}: refused, but '${text}' isn't in the log:"
    sed 's/^/    /' "$WORK/log" >&2
    failures=$((failures + 1))
  fi
}

# Print the names in a directory, sorted the same everywhere, on one line
# Usage: names_in <dir>
names_in() {
  (
    cd "$1"
    LC_ALL=C
    printf '%s ' *
  ) | sed 's/ $//'
}

# The recorded SqlPackage calls: the response files, numbered from 1
reset_stub_log() {
  rm -rf "${STUB_LOG:?}/calls"
  mkdir -p "$STUB_LOG/calls"
  : > "$STUB_LOG/argv.log"
  : > "$STUB_LOG/actions.log"
  : > "$STUB_LOG/az.log"
  : > "$STUB_LOG/env.log"
  : > "$STUB_LOG/mise.log"
  : > "$STUB_LOG/scope.log"
  : > "$STUB_LOG/tools.log"
  rm -rf "${WORK:?}/runner"
  mkdir -p "$WORK/runner"
}

# The number of recorded SqlPackage calls of an action
calls_of() {
  grep -c "^${1}\$" "$STUB_LOG/actions.log" || true
}

# The number of the last recorded call of an action
last_call_of() {
  grep -n "^${1}\$" "$STUB_LOG/actions.log" | tail -1 | cut -d: -f1
}

# --- A project and its repository -------------------------------------------------------------

PROFILE_XMLNS='http://schemas.microsoft.com/developer/msbuild/2003'

# Usage: write_profile <file> <server> <database> [extra property lines]
write_profile() {
  mkdir -p "$(dirname "$1")"
  cat > "$1" << XML
<?xml version="1.0" encoding="utf-8"?>
<Project ToolsVersion="Current" xmlns="${PROFILE_XMLNS}">
  <PropertyGroup>
    <TargetDatabaseName>${3}</TargetDatabaseName>
    <TargetConnectionString>Data Source=${2};Encrypt=True</TargetConnectionString>
    <IncludeTransactionalScripts>True</IncludeTransactionalScripts>
    ${4:-}
  </PropertyGroup>
  <ItemGroup>
    <SqlCmdVariable Include="Environment">
      <Value>dev</Value>
    </SqlCmdVariable>
  </ItemGroup>
</Project>
XML
}

# A project folder: a .sqlproj, a mise.toml, two profiles, and (with
# "scripts") a pre- and a post-deployment script.
# Usage: make_project <dir> [scripts]
make_project() {
  local dir="$1"
  mkdir -p "$dir/deployments" "$dir/Scripts"
  echo '<Project><Sdk Name="Microsoft.Build.Sql" Version="2.2.0" /></Project>' > "$dir/x.sqlproj"
  echo '[tools]' > "$dir/mise.toml"
  write_profile "$dir/deployments/dev.publish.xml" sql-dev.database.windows.net sqldb-dev
  write_profile "$dir/deployments/prod.publish.xml" sql-prod.database.windows.net sqldb-prod
  if [ "${2:-}" = scripts ]; then
    echo "PRINT 'pre';" > "$dir/Scripts/Script.PreDeployment.sql"
    echo "PRINT 'post';" > "$dir/Scripts/Script.PostDeployment.sql"
  else
    rm -rf "${dir:?}/Scripts"
  fi
}

# A repository with a project in proj/, committed
make_repo() {
  rm -rf "${WORK:?}/repo"
  mkdir -p "$WORK/repo"
  cd "$WORK/repo"
  git init -q -b main
  # Refuse to configure or commit anywhere but the throwaway repository
  case "$(git rev-parse --absolute-git-dir)" in
    "$(cd "$WORK" && pwd -P)"/*) ;;
    *)
      log_error "make_repo: git would act on $(git rev-parse --absolute-git-dir), outside ${WORK}. Aborting before touching its config."
      exit 1
      ;;
  esac
  git config user.email test@example.com
  git config user.name test
  make_project proj scripts
  git add -A
  git commit -qm base
  BASE="$(git rev-parse HEAD)"
}

# Build the project of the current repository
# Usage: build_project <output dir> [VAR=value ...]
build_project() {
  local output_dir="$1"
  shift
  run build.sh WORKING_DIR=proj OUTPUT_DIR="$output_dir" WORK_DIR="$WORK/build-work" "$@"
}

# --- names.sh -----------------------------------------------------------------------------------

mkdir -p "$WORK/runner"
cd "$WORK"

names() {
  run names.sh "$@"
}

names WORKING_DIRECTORY=. REPOSITORY_NAME=myrepo
expect "names: a root folder is named after the repository" "sqlproject:myrepo" "$(output key)"
expect "names: its title" "SQL project: \`myrepo\`" "$(output title)"
names WORKING_DIRECTORY=database/core
expect "names: a nested folder" "sqlproject:database/core" "$(output key)"
names WORKING_DIRECTORY=database/core STACK_NAME=core DEPLOYMENT=dev APPLY_ENVIRONMENT=core-dev
expect "names: key with deployment and environment" "sqlproject:core:dev:core-dev" "$(output key)"
expect "names: title with deployment and environment" "SQL project: \`core\` · \`dev\` → \`core-dev\`" "$(output title)"
plan_artifact="$(output artifact-name)"
names WORKING_DIRECTORY=database/core STACK_NAME=core DEPLOYMENT=dev
expect "names: the artifact name differs per environment" "true" "$([ "$(output artifact-name)" != "$plan_artifact" ] && echo true)"
names WORKING_DIRECTORY=a/b
first="$(output artifact-name)"
names WORKING_DIRECTORY=a-b
expect "names: keys that sanitize alike get distinct artifacts" "true" "$([ "$(output artifact-name)" != "$first" ] && echo true)"
names WORKING_DIRECTORY=a/b DEPLOYMENTS=deployments/*.publish.xml
dacpac_a="$(output dacpac-artifact-name)"
names WORKING_DIRECTORY=a/b DEPLOYMENTS=deployments/*.publish.xml
expect "names: identical calls share the dacpac artifact" "$dacpac_a" "$(output dacpac-artifact-name)"
names WORKING_DIRECTORY=a/b DEPLOYMENTS=deployments/dev.publish.xml
expect "names: other deployments get another dacpac artifact" "true" "$([ "$(output dacpac-artifact-name)" != "$dacpac_a" ] && echo true)"
names WORKING_DIRECTORY=a/b DEPLOYMENTS=deployments/*.publish.xml TARGET_DACPAC=ci/baseline.dacpac
expect "names: so does a target-dacpac" "true" "$([ "$(output dacpac-artifact-name)" != "$dacpac_a" ] && echo true)"
names WORKING_DIRECTORY=a/b STACK_NAME="$(printf 'x%.0s' $(seq 1 300))" DEPLOYMENTS=d
expect "names: the dacpac artifact name keeps to 255 characters" "true" "$([ "$(output dacpac-artifact-name | wc -c)" -le 256 ] && echo true)"
names WORKING_DIRECTORY=a/b
expect "names: the dacpac artifact is per project and distinct from the plan's" "true" "$([ "$(output dacpac-artifact-name)" != "$(output artifact-name)" ] && echo true)"

# --- deployments.sh -----------------------------------------------------------------------------

rm -rf "${WORK:?}/repo"
mkdir -p "$WORK/repo"
cd "$WORK/repo"
make_project proj
mkdir -p proj/ci
write_profile proj/ci/engine.publish.xml localhost,14330 fixture
deployments() {
  run deployments.sh WORKING_DIR=proj DEPLOYMENTS='deployments/*.publish.xml' APPLY_ENVIRONMENT='core-{deployment}' "$@"
}

deployments VARIABLES='Environment={deployment}' PLAN_ENVIRONMENT='plan-{deployment}'
expect "deployments: a glob matches the profiles" '["dev","prod"]' "$(output deployments)"
expect "deployments: the count" "2" "$(output count)"
matrix="$(output matrix)"
expect "deployments: the profile of a deployment" "deployments/prod.publish.xml" "$(jq -r '.deployment[] | select(.name == "prod") | .profile' <<< "$matrix")"
expect "deployments: {deployment} is replaced in variables" "Environment=prod" "$(jq -r '.deployment[] | select(.name == "prod") | .variables' <<< "$matrix")"
expect "deployments: {deployment} is replaced in the apply environment" "core-dev" "$(jq -r '.deployment[] | select(.name == "dev") | .apply_environment' <<< "$matrix")"
expect "deployments: {deployment} is replaced in the plan environment" "plan-dev" "$(jq -r '.deployment[] | select(.name == "dev") | .plan_environment' <<< "$matrix")"
expect "deployments: the environments, unique" "core-dev core-prod plan-dev plan-prod" "$(output environments)"
expect "deployments: the preflight paths default to the folder" "proj" "$(jq -r '.deployment[0].preflight_paths | split("\n")[0]' <<< "$matrix")"
expect "deployments: sibling profiles are left out of the preflight paths" "!proj/deployments/prod.publish.xml" "$(jq -r '.deployment[] | select(.name == "dev") | .preflight_paths | split("\n")[] | select(. == "!proj/deployments/prod.publish.xml")' <<< "$matrix")"
expect "deployments: so is every other profile in the folder" "!proj/ci/engine.publish.xml" "$(jq -r '.deployment[] | select(.name == "dev") | .preflight_paths | split("\n")[] | select(. == "!proj/ci/engine.publish.xml")' <<< "$matrix")"
expect "deployments: the deployment's own profile comes last" "proj/deployments/dev.publish.xml" "$(jq -r '.deployment[] | select(.name == "dev") | .preflight_paths | split("\n") | last' <<< "$matrix")"

# The stale-plan check reads those paths as rules, split on whitespace like
# every list (shared/scripts/apply-preflight.sh)
rules_for() {
  local entry rule
  local -a rules=()
  while IFS= read -r entry; do
    rule="$(path_entry_rule "$entry")"
    rules+=("$rule")
  done < <(list_items "$(jq -r --arg n "$1" '.deployment[] | select(.name == $n) | .preflight_paths' <<< "$matrix")")
  printf '%s\n' "${rules[@]}"
}
watched() {
  local -a rules
  mapfile -t rules < <(rules_for "$1")
  if path_rules_match "$2" "${rules[@]}"; then echo true; else echo false; fi
}
expect "stale plan: a project file counts" "true" "$(watched dev proj/dbo/Tables/T.sql)"
expect "stale plan: the deployment's own profile counts" "true" "$(watched dev proj/deployments/dev.publish.xml)"
expect "stale plan: a sibling's profile doesn't" "false" "$(watched dev proj/deployments/prod.publish.xml)"
expect "stale plan: nor does another profile of the folder" "false" "$(watched dev proj/ci/engine.publish.xml)"
expect "stale plan: a file outside the folder doesn't" "false" "$(watched dev README.md)"
deployments PREFLIGHT_PATHS="proj/src shared.sql"
matrix="$(output matrix)"
expect "stale plan: the profile counts even outside the preflight paths" "true" "$(watched prod proj/deployments/prod.publish.xml)"
expect "stale plan: the given paths count" "true" "$(watched prod shared.sql)"

expect_refused "deployments: no match" "matches no *.publish.xml files" deployments.sh WORKING_DIR=proj DEPLOYMENTS='nothing/*.publish.xml' APPLY=false
echo '<Project/>' > proj/deployments/other.xml
expect_refused "deployments: a profile that isn't *.publish.xml" "doesn't end in .publish.xml" deployments.sh WORKING_DIR=proj DEPLOYMENTS='deployments/other.xml' APPLY=false
expect_refused "deployments: a missing path" "not found in proj" deployments.sh WORKING_DIR=proj DEPLOYMENTS='deployments/missing.publish.xml' APPLY=false
write_profile proj/ci/dev.publish.xml sql-x.database.windows.net sqldb-x
expect_refused "deployments: duplicate names" "Two deployments of proj are named 'dev'" deployments.sh WORKING_DIR=proj DEPLOYMENTS='deployments/*.publish.xml ci/dev.publish.xml' APPLY=false
expect_refused "deployments: apply without apply-environment" "apply-environment is empty" deployments.sh WORKING_DIR=proj DEPLOYMENTS='deployments/*.publish.xml'
expect_refused "deployments: target-dacpac with apply" "so it can't be applied" deployments.sh WORKING_DIR=proj DEPLOYMENTS='deployments/*.publish.xml' APPLY_ENVIRONMENT=x TARGET_DACPAC=ci/t.dacpac
expect_refused "deployments: target-dacpac that doesn't exist" "target-dacpac 'ci/t.dacpac' not found" deployments.sh WORKING_DIR=proj DEPLOYMENTS='deployments/*.publish.xml' APPLY=false TARGET_DACPAC=ci/t.dacpac
echo dacpac > proj/ci/t.dacpac
deployments APPLY=false TARGET_DACPAC=ci/t.dacpac
expect "deployments: a target-dacpac without apply is fine" "0" "$status"
expect_refused "deployments: bad deploy-mode" "deploy-mode 'both' isn't valid" deployments.sh WORKING_DIR=proj DEPLOYMENTS='deployments/*.publish.xml' APPLY=false DEPLOY_MODE=both
expect_refused "deployments: bad deployment-scripts" "deployment-scripts 'never' isn't valid" deployments.sh WORKING_DIR=proj DEPLOYMENTS='deployments/*.publish.xml' APPLY=false DEPLOYMENT_SCRIPTS=never
expect_refused "deployments: bad keep-object-types" "keep-object-types has 'Bad Type!'" deployments.sh WORKING_DIR=proj DEPLOYMENTS='deployments/*.publish.xml' APPLY=false "KEEP_OBJECT_TYPES=Users;Bad Type!"
expect_refused "deployments: a missing working directory" "working-directory 'nope' doesn't exist" deployments.sh WORKING_DIR=nope DEPLOYMENTS='x.publish.xml' APPLY=false
expect_refused "deployments: a working directory outside the repository" "climbs out of the repository" deployments.sh WORKING_DIR=../x DEPLOYMENTS='x.publish.xml' APPLY=false
expect_refused "deployments: a bad properties line" "properties: entry 1 isn't Name=Value" deployments.sh WORKING_DIR=proj DEPLOYMENTS='deployments/*.publish.xml' APPLY=false PROPERTIES='not an assignment'
expect_refused "deployments: an owned property in the properties input" "properties: DropObjectsNotInSource is owned by the workflow" deployments.sh WORKING_DIR=proj DEPLOYMENTS='deployments/*.publish.xml' APPLY=false PROPERTIES='DropObjectsNotInSource=True'
expect_refused "deployments: a bad variables line" "variables: entry 2 isn't Name=Value" deployments.sh WORKING_DIR=proj DEPLOYMENTS='deployments/*.publish.xml' APPLY=false "VARIABLES=Good=1
=bad"

# Every profile problem is reported at once
mkdir -p proj/bad
cat > proj/bad/one.publish.xml << XML
<Project ToolsVersion="Current">
  <PropertyGroup>
    <IncludeTransactionalScripts>True</IncludeTransactionalScripts>
  </PropertyGroup>
</Project>
XML
cat > proj/bad/two.publish.xml << XML
<Project ToolsVersion="Current" xmlns="${PROFILE_XMLNS}">
  <PropertyGroup>
    <TargetDatabaseName>db"quote</TargetDatabaseName>
    <TargetConnectionString>Data Source=tcp:srv.database.windows.net;User ID=sa;Password=hunter2;Authentication=Active Directory Default</TargetConnectionString>
    <BlockOnPossibleDataLoss>False</BlockOnPossibleDataLoss>
    <DropObjectsNotInSource>True</DropObjectsNotInSource>
    <DoNotDropObjectTypes>Users</DoNotDropObjectTypes>
    <CreateNewDatabase>True</CreateNewDatabase>
    <TargetPassword>x</TargetPassword>
  </PropertyGroup>
</Project>
XML
run deployments.sh WORKING_DIR=proj DEPLOYMENTS='bad/*.publish.xml' APPLY=false
expect "deployments: bad profiles are refused" "1" "$status"
expect_log "profile: no MSBuild namespace" "has no MSBuild namespace"
expect_log "profile: no TargetDatabaseName" "no TargetDatabaseName"
expect_log "profile: no server" "no server in TargetConnectionString"
expect_log "profile: credentials in the connection string" "has credentials (user id, password, authentication)"
expect_log "profile: BlockOnPossibleDataLoss is owned" "BlockOnPossibleDataLoss is set, but the workflow owns it. Remove it from the profile; set the allow-data-loss input instead"
expect_log "profile: DropObjectsNotInSource is owned" "set the deploy-mode input instead"
expect_log "profile: DoNotDropObjectTypes is owned" "set the keep-object-types (and deploy-mode) input instead"
expect_log "profile: CreateNewDatabase is refused" "CreateNewDatabase is True"
expect_log "profile: TargetPassword is refused" "TargetPassword is set"
expect_log "profile: a double quote in a value" "contains a double quote or a line break"
expect_not_log "profile: the password never reaches the log" "hunter2"

# --- The report parser --------------------------------------------------------------------------

# shellcheck source=sqlproject/scripts/sqlproject.sh
source "$SCRIPTS/sqlproject.sh"
cd "$WORK/repo/proj"
report() {
  sql_report_json "$CANNED/report-$1.xml"
}
expect "report: nothing to do (no Operations at all)" '{"alerts":[],"operations":[]}' "$(report none)"
expect "report: one operation with one item" '{"alerts":[],"operations":[{"items":[{"type":"SqlTable","value":"[dbo].[Status]"}],"operation":"Create"}]}' "$(report one)"
expect "report: several operations and items" "Alter Create Rename" "$(report changes | jq -r '[.operations[].operation] | join(" ")')"
expect "report: several items of one operation, sorted" "[dbo].[Status] [dbo].[WidgetNames]" "$(report changes | jq -r '.operations[] | select(.operation == "Create") | [.items[].value] | join(" ")')"
expect "report: the same report in another order compares equal" "$(report changes)" "$(report changes-reordered)"
expect "report: a different report doesn't" "true" "$([ "$(report changes)" != "$(report one)" ] && echo true)"
expect "report: a rename" "[dbo].[Widget].[Name]" "$(report changes | jq -r '.operations[] | select(.operation == "Rename") | .items[0].value')"
expect "report: data loss" "The column [dbo].[Widget].[Title] is being dropped, data loss could occur." "$(sql_data_loss "$(report dataloss)")"
expect "report: other alerts are kept apart from data loss" "Warning" "$(report dataloss | jq -r '.alerts[] | select(.name != "DataIssue") | .name')"
expect "report: no data loss" "" "$(sql_data_loss "$(report changes)")"
expect "report: a missing database is in the script" "yes" "$(sql_missing_database "$CANNED/script-create-database.sql" && echo yes)"
expect "report: an existing database isn't" "no" "$(sql_missing_database "$CANNED/script.sql" && echo yes || echo no)"
cd "$WORK"

# --- build.sh ------------------------------------------------------------------------------------

make_repo
build_project "$WORK/dacpac"
expect "build: succeeds" "0" "$status"
expect "build: the dacpac's name" "x.dacpac" "$(output dacpac-name)"
expect "build: only dacpacs and the json files stay" "build.json deployment-scripts.json x.dacpac" "$(names_in "$WORK/dacpac")"
expect "build: the dacpac digest" "$(file_sha256 "$WORK/dacpac/x.dacpac")" "$(output dacpac-sha256)"
expect "build: scripts count as changed without a base" "true" "$(output deployment-scripts-changed)"
expect "build: why, in deployment-scripts.json" "there is no base to compare with" "$(jq -r .why "$WORK/dacpac/deployment-scripts.json")"

build_project "$WORK/dacpac" SCRIPTS_BASE="$BASE"
expect "build: scripts equal to the base's don't count" "false" "$(output deployment-scripts-changed)"
expect "build: the comparison is recorded" "$(jq -r .pre_sha256 "$WORK/dacpac/deployment-scripts.json")" "$(jq -r .base_pre_sha256 "$WORK/dacpac/deployment-scripts.json")"
expect "build: the base worktree is gone" "1" "$(git worktree list | wc -l | tr -d ' ')"
build_project "$WORK/dacpac" SCRIPTS_BASE="$BASE" DEPLOYMENT_SCRIPTS=always
expect "build: deployment-scripts always counts them" "true" "$(output deployment-scripts-changed)"
echo "PRINT 'post 2';" > proj/Scripts/Script.PostDeployment.sql
git commit -qam "change the post-deployment script"
build_project "$WORK/dacpac" SCRIPTS_BASE="$BASE"
expect "build: scripts different from the base's count" "true" "$(output deployment-scripts-changed)"
build_project "$WORK/dacpac" SCRIPTS_BASE="$(git rev-parse HEAD)"
expect "build: ... and not against the commit that has them" "false" "$(output deployment-scripts-changed)"
make_project proj2 scripts
git add -A
git commit -qm "a new project"
run build.sh WORKING_DIR=proj2 OUTPUT_DIR="$WORK/dacpac2" WORK_DIR="$WORK/build-work" SCRIPTS_BASE="$BASE"
expect "build: a project missing from the base counts as changed" "true" "$(output deployment-scripts-changed)"
expect_log "build: ... with a warning" "doesn't exist in"
rm -rf proj/Scripts
git add -A
git commit -qm "no scripts"
build_project "$WORK/dacpac" SCRIPTS_BASE="$BASE"
expect "build: a project without scripts has none to count" "false" "$(output deployment-scripts-changed)"
expect "build: ... and says so" "null" "$(jq -r .pre_sha256 "$WORK/dacpac/deployment-scripts.json")"
run build.sh WORKING_DIR=proj OUTPUT_DIR="$WORK/dacpac" WORK_DIR="$WORK/build-work" SCRIPTS_BASE="0123456789abcdef0123456789abcdef01234567" DEPLOYMENT_SCRIPTS=changed
expect "build: no scripts, nothing to compare" "0" "$status"
git checkout -q "$BASE"
run build.sh WORKING_DIR=proj OUTPUT_DIR="$WORK/dacpac" WORK_DIR="$WORK/build-work" SCRIPTS_BASE="0123456789abcdef0123456789abcdef01234567"
expect "build: a base commit that isn't in the checkout counts as changed" "true" "$(output deployment-scripts-changed)"
expect_log "build: ... and says to fetch the history" "fetch-depth: 0"
git checkout -q main
expect_refused "build: a failing build" "The project didn't build" build.sh WORKING_DIR=proj OUTPUT_DIR="$WORK/dacpac" WORK_DIR="$WORK/build-work" STUB_DOTNET_FAIL=1
expect_refused "build: a dacpac that isn't there" "didn't produce a dacpac named other.dacpac" build.sh WORKING_DIR=proj OUTPUT_DIR="$WORK/dacpac" WORK_DIR="$WORK/build-work" STUB_TARGET_NAME=other
expect_refused "build: a bad scripts-base" "isn't a commit SHA or none" build.sh WORKING_DIR=proj OUTPUT_DIR="$WORK/dacpac" WORK_DIR="$WORK/build-work" SCRIPTS_BASE=main
expect_refused "build: a bad deployment-scripts" "deployment-scripts 'x' isn't valid" build.sh WORKING_DIR=proj OUTPUT_DIR="$WORK/dacpac" WORK_DIR="$WORK/build-work" DEPLOYMENT_SCRIPTS=x
expect_refused "build: dotnet must be pinned" "dotnet isn't pinned" build.sh WORKING_DIR=proj OUTPUT_DIR="$WORK/dacpac" WORK_DIR="$WORK/build-work" MISE_PINNED=yq
mkdir -p twoprojects
cp proj/x.sqlproj twoprojects/a.sqlproj
cp proj/x.sqlproj twoprojects/b.sqlproj
cp proj/mise.toml twoprojects/mise.toml
expect_refused "build: two projects in a folder" "More than one SQL project" build.sh WORKING_DIR=twoprojects OUTPUT_DIR="$WORK/dacpac" WORK_DIR="$WORK/build-work"

# --- plan.sh ---------------------------------------------------------------------------------------

# The dacpac directory every plan below uses: a build of a project with
# scripts that count as changed, and one without scripts
rm -rf "${WORK:?}/repo"
mkdir -p "$WORK/repo"
cd "$WORK/repo"
make_project proj scripts
build_project "$WORK/dacpac-scripts"
make_project proj
build_project "$WORK/dacpac-plain"
make_project proj scripts
PLAN="$WORK/plan"

# Usage: plan [VAR=value ...]   (online, the dev profile, the scripts build)
plan() {
  reset_stub_log
  run plan.sh WORKING_DIR=proj DACPAC_DIR="$WORK/dacpac-scripts" PROFILE=deployments/dev.publish.xml DEPLOYMENT=dev \
    PLAN_DIR="$PLAN" WORK_DIR="$WORK/plan-work" TITLE="SQL project: x" "$@"
}
# The response file of an action's last call, one argument per line, without
# its quotes
rsp_of() {
  sed 's/^"//; s/"$//' "$STUB_LOG/calls/$(last_call_of "$1").rsp"
}

plan
expect "plan: succeeds" "0" "$status"
expect "plan: has changes" "true" "$(output has-changes)"
expect "plan: no data loss" "false" "$(output data-loss)"
expect "plan: not blocked" "false" "$(output blocked)"
expect "plan: server" "sql-dev.database.windows.net" "$(output server)"
expect "plan: database" "sqldb-dev" "$(output database)"
expect "plan: digest" "$(dir_sha256 "$PLAN/deploy")" "$(output plan-sha256)"
expect "plan: the summary file" "$PLAN/summary.md" "$(output summary-file)"
expect "plan: target.json" '{"service":"sqlproject","deployment":"dev","server":"sql-dev.database.windows.net","database":"sqldb-dev","dacpac":"x.dacpac","profile":"deployments/dev.publish.xml","deploy_mode":"additive","offline":false}' "$(jq -c '{service, deployment, server, database, dacpac, profile, deploy_mode, offline}' "$PLAN/deploy/target.json")"
expect "plan: the layout" "build.json dacpac deploy-report.xml deployment-scripts.json profile.publish.xml target.json" "$(names_in "$PLAN/deploy")"
expect "plan: the other files" "deploy kept-report.xml script.sql summary.md" "$(names_in "$PLAN")"
expect "plan: the profile is the committed one" "" "$(diff proj/deployments/dev.publish.xml "$PLAN/deploy/profile.publish.xml" || true)"
expect "plan: a report, a script and a kept report were made" "DeployReport DeployReport Script" "$(sort "$STUB_LOG/actions.log" | tr '\n' ' ' | sed 's/ $//')"
rsp_of Script > "$WORK/script.args"
expect_file_has "plan: the source is the plan's own dacpac" "$WORK/script.args" "/SourceFile:${PLAN}/deploy/dacpac/x.dacpac"
expect_file_has "plan: the profile is the plan's own copy" "$WORK/script.args" "/Profile:${PLAN}/deploy/profile.publish.xml"
expect_file_has "plan: the server is passed explicitly" "$WORK/script.args" "/TargetServerName:sql-dev.database.windows.net"
expect_file_has "plan: and the database" "$WORK/script.args" "/TargetDatabaseName:sqldb-dev"
expect_file_has "plan: additive mode" "$WORK/script.args" "/p:DropObjectsNotInSource=False"
expect_file_has "plan: possible data loss blocks the publish" "$WORK/script.args" "/p:BlockOnPossibleDataLoss=True"
expect_file_lacks "plan: additive mode has no keep list" "$WORK/script.args" "DoNotDropObjectTypes"
kept_call="$(grep -l 'DropObjectsNotInSource=True' "$STUB_LOG"/calls/*.rsp | head -1)"
sed 's/^"//; s/"$//' "$kept_call" > "$WORK/kept.args"
expect_file_has "plan: the kept report asks what truth mode would drop" "$WORK/kept.args" "/p:DoNotDropObjectTypes=Users;Logins;DatabaseRoles;ApplicationRoles;RoleMembership;ServerRoles;ServerRoleMembership;Permissions;Credentials;DatabaseScopedCredentials;MasterKeys"
expect_file_has "plan: the summary headline" "$PLAN/summary.md" "### 📋 Plan: 2 to create, 1 to alter, 1 to rename, deployment scripts changed"
expect_file_has "plan: the summary names the database" "$PLAN/summary.md" "Database \`sqldb-dev\` on \`sql-dev.database.windows.net\`, profile \`deployments/dev.publish.xml\`, additive mode."
expect_file_has "plan: the changes table" "$PLAN/summary.md" "| 🟡 rename | \`[dbo].[Widget].[Name]\` | SqlSimpleColumn |"
expect_file_has "plan: what is kept" "$PLAN/summary.md" "Kept: in the database, not in the project (2)"
expect_file_has "plan: the kept objects" "$PLAN/summary.md" "| \`[dbo].[Extra]\` | SqlTable |"
expect_file_has "plan: the deployment scripts" "$PLAN/summary.md" "PRINT 'post';"
expect_file_has "plan: the deployment script" "$PLAN/summary.md" "CREATE TABLE [dbo].[Status]"
expect_file_has "plan: the deploy options" "$PLAN/summary.md" "Profile SQLCMD variables: \`Environment=dev\`"
expect_file_lacks "plan: no byte order mark in the summary" "$PLAN/summary.md" $'\xef\xbb\xbf'

# Order of the changes table: drops first, then renames, alters, creates
plan STUB_REPORT=dataloss ALLOW_DATA_LOSS=true
expect "plan: data loss allowed passes" "0" "$status"
expect "plan: ... and is reported" "true" "$(output data-loss)"
expect "plan: ... but not blocked" "false" "$(output blocked)"
expect_file_has "plan: allowed data loss is said so" "$PLAN/summary.md" "possible data loss, allowed by allow-data-loss"
expect_file_has "plan: unknown operations are counted" "$PLAN/summary.md" "1 to alter, 1 to table rebuild"
expect_file_has "plan: other alerts are listed" "$PLAN/summary.md" "- **Warning:** Something to know about."
rsp_of Script > "$WORK/script.args"
expect_file_has "plan: allow-data-loss publishes without blocking" "$WORK/script.args" "/p:BlockOnPossibleDataLoss=False"
expect "plan: ... and records it" "true" "$(jq .allow_data_loss "$PLAN/deploy/target.json")"

plan STUB_REPORT=dataloss
expect "plan: data loss blocks the plan (exit 1)" "1" "$status"
expect "plan: blocked output" "true" "$(output blocked)"
expect "plan: data-loss output" "true" "$(output data-loss)"
expect "plan: blocked-reason" "Possible data loss (see the plan), so it can't be applied. Change the project to avoid it, or, if the loss is intended, re-run with the workflow's allow-data-loss input on." "$(output blocked-reason)"
expect "plan: a blocked plan still has its digest" "$(dir_sha256 "$PLAN/deploy")" "$(output plan-sha256)"
expect_file_has "plan: the summary says it is blocked" "$PLAN/summary.md" "so this plan is blocked"
expect_file_has "plan: and lists the issue" "$PLAN/summary.md" "> - The column [dbo].[Widget].[Title] is being dropped"

plan DEPLOY_MODE=truth
expect "plan: truth mode succeeds" "0" "$status"
rsp_of Script > "$WORK/script.args"
expect_file_has "plan: truth mode drops what isn't in the project" "$WORK/script.args" "/p:DropObjectsNotInSource=True"
expect_file_has "plan: ... except the keep list" "$WORK/script.args" "/p:DoNotDropObjectTypes=Users;Logins;"
expect "plan: truth mode makes no kept report" "DeployReport Script" "$(sort "$STUB_LOG/actions.log" | tr '\n' ' ' | sed 's/ $//')"
expect_file_lacks "plan: ... so the summary has no kept list" "$PLAN/summary.md" "Kept:"
expect_file_has "plan: the summary says truth" "$PLAN/summary.md" "truth mode."
plan DEPLOY_MODE=truth KEEP_OBJECT_TYPES=
rsp_of Script > "$WORK/script.args"
expect_file_lacks "plan: an empty keep list sends no DoNotDropObjectTypes" "$WORK/script.args" "DoNotDropObjectTypes"
plan DEPLOY_MODE=truth "KEEP_OBJECT_TYPES=Users
Permissions"
rsp_of Script > "$WORK/script.args"
expect_file_has "plan: a newline-separated keep list is joined with ;" "$WORK/script.args" "/p:DoNotDropObjectTypes=Users;Permissions"
plan PROPERTIES='CommandTimeout=600' VARIABLES='Extra=1'
rsp_of Script > "$WORK/script.args"
expect_file_has "plan: the properties input is passed after the owned ones" "$WORK/script.args" "/p:CommandTimeout=600"
expect_file_has "plan: the variables input is passed" "$WORK/script.args" "/v:Extra=1"
expect "plan: ... and recorded in target.json" "600 1" "$(jq -r '"\(.properties.CommandTimeout) \(.variables.Extra)"' "$PLAN/deploy/target.json")"

plan STUB_REPORT=none DACPAC_DIR="$WORK/dacpac-plain"
expect "plan: nothing to do, no scripts" "false" "$(output has-changes)"
expect_file_has "plan: no changes headline" "$PLAN/summary.md" "### ✅ No changes"
expect_file_has "plan: and says it matches" "$PLAN/summary.md" "\`sqldb-dev\` matches the project. Nothing to publish."
expect_file_has "plan: the kept list is still shown" "$PLAN/summary.md" "Kept: in the database, not in the project (2)"
plan STUB_REPORT=none
expect "plan: scripts alone make a change" "true" "$(output has-changes)"
expect_file_has "plan: ... and the headline says so" "$PLAN/summary.md" "### 📋 Plan: deployment scripts changed"
unchanged="$WORK/dacpac-unchanged"
cp -R "$WORK/dacpac-scripts" "$unchanged"
jq '.changed = false | .why = "they are the same as in the base commit"' "$WORK/dacpac-scripts/deployment-scripts.json" > "$unchanged/deployment-scripts.json"
plan STUB_REPORT=none DACPAC_DIR="$unchanged"
expect "plan: scripts that are unchanged are no change" "false" "$(output has-changes)"
expect_file_has "plan: ... and the summary says so" "$PLAN/summary.md" "Deployment scripts: unchanged"
plan STUB_REPORT=one DACPAC_DIR="$unchanged"
expect_file_has "plan: a single operation" "$PLAN/summary.md" "### 📋 Plan: 1 to create"

expect_refused "plan: a missing database" "Database sqldb-dev doesn't exist on sql-dev.database.windows.net" plan.sh WORKING_DIR=proj DACPAC_DIR="$WORK/dacpac-scripts" PROFILE=deployments/dev.publish.xml PLAN_DIR="$PLAN" WORK_DIR="$WORK/plan-work" STUB_SCRIPT=script-create-database.sql
expect_log "plan: ... and names the input that allows it" "set the workflow's create-database input"
expect_file_has "plan: ... also in the summary" "$PLAN/summary.md" "Plan failed"
expect "plan: ... with no changes reported" "false" "$(output has-changes)"
expect "plan: ... and nothing created" "false" "$(output creates-database)"

# create-database: a missing database is created by the publish
plan STUB_SCRIPT=script-create-database.sql CREATE_DATABASE=true
expect "plan: create-database lets a missing database pass" "0" "$status"
expect "plan: ... has changes" "true" "$(output has-changes)"
expect "plan: ... creates the database" "true" "$(output creates-database)"
expect "plan: ... recorded in target.json" "true true" "$(jq -r '"\(.create_database) \(.creates_database)"' "$PLAN/deploy/target.json")"
expect "plan: ... in the digest" "$(dir_sha256 "$PLAN/deploy")" "$(output plan-sha256)"
expect_file_has "plan: ... the headline says so first" "$PLAN/summary.md" "### 📋 Plan: create the database, 2 to create, 1 to alter, 1 to rename, deployment scripts changed"
expect_file_has "plan: ... with a note on the options" "$PLAN/summary.md" "doesn't exist on \`sql-dev.database.windows.net\`, so the publish creates it (create-database)"
expect_file_has "plan: ... and the deploy options" "$PLAN/summary.md" "- create-database: \`true\`"
expect_log "plan: ... and warns" "the publish will create it (create-database)"
plan STUB_SCRIPT=script-create-database.sql CREATE_DATABASE=true STUB_REPORT=none DACPAC_DIR="$WORK/dacpac-plain"
expect "plan: creating the database alone is a change" "true" "$(output has-changes)"
expect "plan: ... and the headline says only that" "1" "$(grep -cx '### 📋 Plan: create the database' "$PLAN/summary.md")"
plan CREATE_DATABASE=true
expect "plan: create-database with an existing database" "0" "$status"
expect "plan: ... creates nothing" "false" "$(output creates-database)"
expect "plan: ... recorded in target.json" "true false" "$(jq -r '"\(.create_database) \(.creates_database)"' "$PLAN/deploy/target.json")"
expect_file_lacks "plan: ... and the summary has no note" "$PLAN/summary.md" "so the publish creates it"
expect_file_has "plan: ... but shows the input" "$PLAN/summary.md" "- create-database: \`true\`"
plan
expect "plan: create-database is off by default" "false false" "$(jq -r '"\(.create_database) \(.creates_database)"' "$PLAN/deploy/target.json")"
reset_stub_log
expect_refused "plan: a SqlPackage failure says what to check" "must reach sql-dev.database.windows.net (a private endpoint needs a runner in the network)" plan.sh WORKING_DIR=proj DACPAC_DIR="$WORK/dacpac-scripts" PROFILE=deployments/dev.publish.xml PLAN_DIR="$PLAN" WORK_DIR="$WORK/plan-work" STUB_FAIL=DeployReport
expect_file_has "plan: ... and the summary has its output" "$PLAN/summary.md" "stub sqlpackage: DeployReport failed"
expect_refused "plan: a bad deploy-mode" "deploy-mode 'x' isn't valid" plan.sh WORKING_DIR=proj DACPAC_DIR="$WORK/dacpac-scripts" PROFILE=deployments/dev.publish.xml PLAN_DIR="$PLAN" WORK_DIR="$WORK/plan-work" DEPLOY_MODE=x
expect_refused "plan: a missing profile" "publish profile deployments/none.publish.xml doesn't exist" plan.sh WORKING_DIR=proj DACPAC_DIR="$WORK/dacpac-scripts" PROFILE=deployments/none.publish.xml PLAN_DIR="$PLAN" WORK_DIR="$WORK/plan-work"
write_profile proj/creds.publish.xml "srv;Password=x" db
expect_refused "plan: a profile with problems" "has credentials" plan.sh WORKING_DIR=proj DACPAC_DIR="$WORK/dacpac-scripts" PROFILE=creds.publish.xml PLAN_DIR="$PLAN" WORK_DIR="$WORK/plan-work"
cp proj/mise.toml mise.toml
write_profile bad3.publish.xml srv db '<CreateNewDatabase>True</CreateNewDatabase>'
expect_refused "plan: CreateNewDatabase is refused" "CreateNewDatabase is True" plan.sh WORKING_DIR=. DACPAC_DIR="$WORK/dacpac-scripts" PROFILE=bad3.publish.xml PLAN_DIR="$PLAN" WORK_DIR="$WORK/plan-work"
rm mise.toml
expect_refused "plan: a bad properties input" "The properties input is invalid" plan.sh WORKING_DIR=proj DACPAC_DIR="$WORK/dacpac-scripts" PROFILE=deployments/dev.publish.xml PLAN_DIR="$PLAN" WORK_DIR="$WORK/plan-work" PROPERTIES='BlockOnPossibleDataLoss=False'
expect_refused "plan: a dacpac directory that isn't a build's" "No build.json" plan.sh WORKING_DIR=proj DACPAC_DIR="$WORK" PROFILE=deployments/dev.publish.xml PLAN_DIR="$PLAN" WORK_DIR="$WORK/plan-work"
expect_refused "plan: sqlpackage must be pinned" "dotnet:microsoft.sqlpackage isn't pinned" plan.sh WORKING_DIR=proj DACPAC_DIR="$WORK/dacpac-scripts" PROFILE=deployments/dev.publish.xml PLAN_DIR="$PLAN" WORK_DIR="$WORK/plan-work" MISE_PINNED="dotnet yq"
expect_refused "plan: azure-cli must be pinned online" "azure-cli isn't pinned" plan.sh WORKING_DIR=proj DACPAC_DIR="$WORK/dacpac-scripts" PROFILE=deployments/dev.publish.xml PLAN_DIR="$PLAN" WORK_DIR="$WORK/plan-work" MISE_PINNED="dotnet dotnet:microsoft.sqlpackage yq"

# Offline: against a dacpac, no Azure
mkdir -p proj/ci
cp "$WORK/dacpac-plain/x.dacpac" proj/ci/baseline.dacpac
plan TARGET_DACPAC=ci/baseline.dacpac MISE_PINNED="dotnet dotnet:microsoft.sqlpackage yq"
expect "plan: offline succeeds without azure-cli" "0" "$status"
expect "plan: offline is recorded" "true" "$(jq .offline "$PLAN/deploy/target.json")"
expect "plan: offline has no server" "null" "$(jq .server "$PLAN/deploy/target.json")"
rsp_of Script > "$WORK/script.args"
expect_file_has "plan: offline plans against the file" "$WORK/script.args" "/TargetFile:${PLAN}/deploy/target.dacpac"
expect_file_lacks "plan: ... not a server" "$WORK/script.args" "/TargetServerName"
expect_file_lacks "plan: ... with no credentials" "$WORK/script.args" "/AccessToken"
expect "plan: no token was fetched" "" "$(cat "$STUB_LOG/az.log")"
expect "plan: the target dacpac is in the plan" "yes" "$([ -f "$PLAN/deploy/target.dacpac" ] && echo yes)"
expect_file_lacks "plan: the offline profile has no connection string" "$PLAN/deploy/profile.publish.xml" "TargetConnectionString"
expect_file_has "plan: ... but keeps its namespace" "$PLAN/deploy/profile.publish.xml" "$PROFILE_XMLNS"
expect_file_has "plan: the summary says it isn't a database" "$PLAN/summary.md" "Planned against \`ci/baseline.dacpac\`, not a database"
expect_refused "plan: a missing target-dacpac" "target-dacpac ci/none.dacpac doesn't exist" plan.sh WORKING_DIR=proj DACPAC_DIR="$WORK/dacpac-scripts" PROFILE=deployments/dev.publish.xml PLAN_DIR="$PLAN" WORK_DIR="$WORK/plan-work" TARGET_DACPAC=ci/none.dacpac
plan TARGET_DACPAC=ci/baseline.dacpac MISE_PINNED="dotnet dotnet:microsoft.sqlpackage yq" STUB_SCRIPT=script-create-database.sql
expect "plan: offline never asks whether the database exists" "0" "$status"
expect "plan: ... nor creates it" "false" "$(output creates-database)"
plan TARGET_DACPAC=ci/baseline.dacpac MISE_PINNED="dotnet dotnet:microsoft.sqlpackage yq" CREATE_DATABASE=true
expect_file_has "plan: offline, create-database says it is ignored" "$PLAN/summary.md" "- create-database: \`true\` (ignored: planned against a dacpac)"
plan TARGET_DACPAC=ci/baseline.dacpac MISE_PINNED="dotnet dotnet:microsoft.sqlpackage yq"
expect "plan: offline, create-database off says just false" "1" "$(grep -cxF -- "- create-database: \`false\`" "$PLAN/summary.md")"

# --- Secrets ------------------------------------------------------------------------------------------

plan STUB_ECHO_SECRET=1
expect "secrets: the plan succeeds" "0" "$status"
expect_not_log "secrets: the token isn't in the log" "FAKE.TOKEN.VALUE"
# Under Actions the token is masked with a workflow command, which the runner
# consumes: it must be the only line that has the token
plan STUB_ECHO_SECRET=1 GITHUB_ACTIONS=true
expect "secrets: under Actions the token is only in its mask command" "::add-mask::FAKE.TOKEN.VALUE" "$(grep -F 'FAKE.TOKEN.VALUE' "$WORK/log" | sort -u)"
expect "secrets: ... and SqlPackage's echo was still scrubbed" "0" "$(grep -v '^::add-mask::' "$WORK/log" | grep -c 'FAKE.TOKEN.VALUE' || true)"
plan STUB_ECHO_SECRET=1
expect "secrets: the token isn't on any command line" "0" "$(grep -c 'FAKE.TOKEN.VALUE' "$STUB_LOG/argv.log" || true)"
expect "secrets: the token isn't in the plan" "0" "$(grep -rl 'FAKE.TOKEN.VALUE' "$PLAN" | wc -l | tr -d ' ')"
expect "secrets: the token is in the response file" "1" "$(grep -c '^"/AccessToken:FAKE.TOKEN.VALUE"$' "$STUB_LOG/calls/1.rsp")"
expect "secrets: SqlPackage's echo of it was scrubbed" "0" "$(grep -c 'Unrecognized command line argument .FAKE' "$WORK/log" || true)"
expect "secrets: ... leaving a mark" "true" "$(grep -q "Unrecognized command line argument '\*\*\*'" "$WORK/log" && echo true)"
expect "secrets: a token for every call" "3" "$(grep -c 'get-access-token' "$STUB_LOG/az.log")"
expect "secrets: the token request names Azure SQL" "1" "$(grep -c 'https://database.windows.net/' <<< "$(head -1 "$STUB_LOG/az.log")")"
badlines=0
for rsp in "$STUB_LOG"/calls/*.rsp; do
  badlines=$((badlines + $(grep -vc '^".*"$' "$rsp" || true)))
done
expect "secrets: every response-file line is quoted" "0" "$badlines"
expect "secrets: the response file is mode 600" "600" "$(sort -u "$STUB_LOG"/calls/*.mode | tr '\n' ' ' | sed 's/ $//')"
expect "secrets: the response files are deleted" "0" "$(find "$WORK/runner" -name 'sqlpackage.*' | wc -l | tr -d ' ')"
expect "secrets: the first line is the action, quoted" '"/Action:DeployReport"' "$(head -1 "$STUB_LOG/calls/1.rsp")"
plan STUB_FAIL=Script STUB_ECHO_SECRET=1
expect "secrets: a failing run leaves no response file either" "0" "$(find "$WORK/runner" -name 'sqlpackage.*' | wc -l | tr -d ' ')"
expect "secrets: ... nor the token in its summary" "0" "$(grep -c 'FAKE.TOKEN.VALUE' "$PLAN/summary.md" || true)"
# SQL authentication: chosen by SQL_USER and SQL_PASSWORD being set (the
# sql-user input and sql-password secret), no SQL_AUTH needed
plan SQL_USER=sa SQL_PASSWORD=Sup3rSecret STUB_ECHO_SECRET=1 MISE_PINNED="dotnet dotnet:microsoft.sqlpackage yq"
expect "secrets: SQL authentication succeeds, without azure-cli" "0" "$status"
expect "secrets: ... and says it is SQL authentication" "1" "$(grep -c 'SQL_AUTH.* = sql$' "$WORK/log")"
expect "secrets: the password is in the response file" "1" "$(grep -c '^"/TargetPassword:Sup3rSecret"$' "$STUB_LOG/calls/1.rsp")"
expect "secrets: ... and the user" "1" "$(grep -c '^"/TargetUser:sa"$' "$STUB_LOG/calls/1.rsp")"
expect "secrets: ... and no token" "0" "$(grep -c 'AccessToken' "$STUB_LOG/calls/1.rsp" || true)"
expect "secrets: certificate trust is left to the profile" "0" "$(cat "$STUB_LOG"/calls/*.rsp | grep -c 'TrustServerCertificate' || true)"
expect_not_log "secrets: the password isn't in the log" "Sup3rSecret"
plan SQL_USER=sa SQL_PASSWORD=Sup3rSecret STUB_ECHO_SECRET=1 GITHUB_ACTIONS=true
expect "secrets: under Actions the password is only in its mask command" "::add-mask::Sup3rSecret" "$(grep -F 'Sup3rSecret' "$WORK/log" | sort -u)"
plan SQL_USER=sa SQL_PASSWORD=Sup3rSecret STUB_ECHO_SECRET=1
expect "secrets: the password isn't on a command line" "0" "$(grep -c 'Sup3rSecret' "$STUB_LOG/argv.log" || true)"
expect "secrets: the password isn't in the plan" "0" "$(grep -rl 'Sup3rSecret' "$PLAN" | wc -l | tr -d ' ')"
expect "secrets: no token is fetched" "" "$(cat "$STUB_LOG/az.log")"
expect "secrets: SqlPackage ran (two reports and a script)" "3" "$(wc -l < "$STUB_LOG/actions.log" | tr -d ' ')"
expect "secrets: the password isn't in SqlPackage's environment" "" "$(cat "$STUB_LOG/env.log")"
plan SQL_USER=sa SQL_PASSWORD=Sup3rSecret STUB_FAIL=DeployReport
expect_log "secrets: a failure names the SQL login" "the SQL login sa must be a user of sqldb-dev"
expect_log "secrets: ... and the certificate setting" "TrustServerCertificate=True in the profile's connection string"
plan SQL_AUTH=sql SQL_USER=sa SQL_PASSWORD=Sup3rSecret
expect "secrets: SQL_AUTH=sql still works" "0" "$(grep -c 'AccessToken' "$STUB_LOG/calls/1.rsp" || true)"
plan SQL_USER=sa
expect "secrets: a user without a password is refused" "1" "$status"
expect_log "secrets: ... saying which is missing" "and the password is empty"
expect "secrets: ... before SqlPackage runs" "" "$(cat "$STUB_LOG/actions.log")"
expect_file_has "secrets: ... and the summary says why" "$PLAN/summary.md" "and the password is empty"
plan SQL_PASSWORD=Sup3rSecret
expect "secrets: a password without a user is refused" "1" "$status"
expect_log "secrets: ... saying which is missing" "and the user is empty"
expect_not_log "secrets: ... without the password" "Sup3rSecret"
plan SQL_USER=sa 'SQL_PASSWORD=Sup3r"Secret'
expect "secrets: a password with a double quote is refused" "1" "$status"
expect_log "secrets: ... saying why" "The SQL password has a double quote or a line break"
expect_not_log "secrets: ... without the password" 'Sup3r"Secret'
expect "secrets: ... before SqlPackage runs" "" "$(cat "$STUB_LOG/actions.log")"
plan 'SQL_USER=s"a' SQL_PASSWORD=Sup3rSecret
expect_log "secrets: a user with a double quote is refused" "The SQL user has a double quote or a line break"
plan SQL_AUTH=certificate
expect_log "secrets: an unknown SQL_AUTH is refused" "SQL_AUTH 'certificate' isn't valid"
plan SQL_AUTH=sql
expect_log "secrets: SQL_AUTH=sql needs both" "and the user is empty"
# The apply's login is checked by the plan, before anyone approves the apply
plan SQL_USER=sa SQL_PASSWORD=Sup3rSecret APPLY_SQL_LOGIN=user
expect "secrets: an apply user without its password fails the plan" "1" "$status"
expect_log "secrets: ... saying so" "apply-sql-user is set, but the apply-sql-password secret isn't"
expect "secrets: ... before SqlPackage runs" "" "$(cat "$STUB_LOG/actions.log")"
plan SQL_USER=sa SQL_PASSWORD=Sup3rSecret APPLY_SQL_LOGIN=password
expect "secrets: an apply password without its user fails the plan" "1" "$status"
expect_log "secrets: ... saying so" "The apply-sql-password secret is set, but apply-sql-user isn't"
plan SQL_AUTH=sql APPLY_SQL_LOGIN=both
expect "secrets: an apply login without the plan's fails the plan" "1" "$status"
expect_log "secrets: ... saying the plan needs one too" "but sql-user and sql-password aren't"
plan SQL_USER=sa SQL_PASSWORD=Sup3rSecret APPLY_SQL_LOGIN=both
expect "secrets: both logins complete: the plan succeeds" "0" "$status"
plan SQL_USER=sa SQL_PASSWORD=Sup3rSecret APPLY_SQL_LOGIN=maybe
expect "secrets: an unknown APPLY_SQL_LOGIN is refused" "1" "$status"
expect_log "secrets: ... saying so" "APPLY_SQL_LOGIN 'maybe' isn't valid"
plan TARGET_DACPAC=ci/baseline.dacpac MISE_PINNED="dotnet dotnet:microsoft.sqlpackage yq" APPLY_SQL_LOGIN=user
expect "secrets: offline ignores the apply's login" "0" "$status"
plan TARGET_DACPAC=ci/baseline.dacpac MISE_PINNED="dotnet dotnet:microsoft.sqlpackage yq" SQL_USER=sa
expect "secrets: offline ignores the SQL login" "0" "$status"
expect "secrets: ... and passes no credentials" "0" "$(cat "$STUB_LOG"/calls/*.rsp | grep -c 'TargetUser\|TargetPassword\|AccessToken' || true)"
# A self-signed certificate is trusted by the profile, not the workflow
write_profile proj/deployments/selfsigned.publish.xml "sqlvm.contoso.internal;TrustServerCertificate=True" db
plan SQL_USER=sa SQL_PASSWORD=Sup3rSecret PROFILE=deployments/selfsigned.publish.xml
expect "secrets: a profile may trust the server's certificate" "0" "$status"
expect_file_has "secrets: ... and the plan keeps it" "$PLAN/deploy/profile.publish.xml" "TrustServerCertificate=True"
rm proj/deployments/selfsigned.publish.xml

# --- apply.sh ---------------------------------------------------------------------------------------------

# Usage: apply [VAR=value ...]   (the plan in $PLAN)
apply() {
  reset_stub_log
  run apply.sh WORKING_DIR=proj PLAN_DIR="$PLAN" PLAN_SHA256="$SHA" WORK_DIR="$WORK/apply-work" "$@"
}
plan
SHA="$(output plan-sha256)"
cp -R "$PLAN" "$WORK/plan-good"
plan_rsp="$STUB_LOG/calls/1.rsp"
sed 's/^"//; s/"$//' "$plan_rsp" | grep -v '^/Action:\|^/OutputPath:\|^/AccessToken:' > "$WORK/plan.args"

apply
expect "apply: succeeds" "0" "$status"
expect "apply: a live report, a script (does the database exist?), then a publish" "DeployReport Script Publish" "$(tr '\n' ' ' < "$STUB_LOG/actions.log" | sed 's/ $//')"
sed 's/^"//; s/"$//' "$STUB_LOG/calls/$(last_call_of Publish).rsp" | grep -v '^/Action:\|^/OutputPath:\|^/AccessToken:' > "$WORK/publish.args"
expect "apply: publishes with the plan's arguments" "" "$(diff "$WORK/plan.args" "$WORK/publish.args" || true)"
expect_file_has "apply: ... from the plan's own profile" "$WORK/publish.args" "/Profile:${PLAN}/deploy/profile.publish.xml"
expect "apply: a fresh token for each call" "3" "$(grep -c 'get-access-token' "$STUB_LOG/az.log")"
expect "apply: the response files are deleted" "0" "$(find "$WORK/runner" -name 'sqlpackage.*' | wc -l | tr -d ' ')"

apply STUB_REPORT=changes-reordered
expect "apply: the same report in another order is still the plan" "0" "$status"
apply STUB_REPORT=one
expect "apply: the database changed since the plan: refused" "1" "$status"
expect_log "apply: ... and says to plan again" "sqldb-dev changed since this plan"
expect "apply: ... without publishing" "0" "$(calls_of Publish)"
expect_log "apply: ... listing what was planned" "Planned:"
apply STUB_PUBLISH_EXIT=1
expect "apply: a failing publish fails" "1" "$status"
expect_log "apply: ... and says what may be live" "some changes may be live"
apply STUB_FAIL=DeployReport
expect "apply: an unreachable database fails before publishing" "1" "$status"
expect "apply: ... without publishing" "0" "$(calls_of Publish)"
apply STUB_FAIL=Script
expect "apply: a failing script fails before publishing" "1" "$status"
expect "apply: ... without publishing" "0" "$(calls_of Publish)"
apply STUB_SCRIPT=script-create-database.sql
expect "apply: the database was dropped since the plan: refused" "1" "$status"
expect_log "apply: ... and says so" "sqldb-dev no longer exists on sql-dev.database.windows.net"
expect "apply: ... without publishing (or creating it)" "0" "$(calls_of Publish)"

apply GITHUB_ACTIONS=true PLAN_SHA256=
expect "apply: under Actions the digest is required" "1" "$status"
expect_log "apply: ... and the refusal says where it comes from" "PLAN_SHA256 is not set"

echo tampered >> "$PLAN/deploy/target.json"
apply
expect "apply: a changed plan is refused" "1" "$status"
expect_log "apply: ... with the digest" "Refusing to publish a plan that isn't the one that was reviewed"
rm -rf "${PLAN:?}"
cp -R "$WORK/plan-good" "$PLAN"
reset_stub_log
expect_refused "apply: a missing plan" "Plan artifacts expire" apply.sh WORKING_DIR=proj PLAN_DIR="$WORK/nowhere" PLAN_SHA256="$SHA" WORK_DIR="$WORK/apply-work"
plan TARGET_DACPAC=ci/baseline.dacpac
apply PLAN_SHA256="$(output plan-sha256)"
expect "apply: an offline plan is refused" "1" "$status"
expect_log "apply: ... with the reason" "was made against a dacpac"
# The reviewed report is read before the database is: with the project's yq
# too, not whatever the repository root or the runner has
plan
apply PLAN_SHA256="$(output plan-sha256)"
expect "apply: every tool runs scoped to the project" "/nonexistent/actions-mise/config.toml" "$(sort -u "$STUB_LOG/mise.log")"
# SQL authentication: the apply's login, checked before anything runs
plan
SHA="$(output plan-sha256)"
apply SQL_USER=deployer SQL_PASSWORD=Dep10yS3cret STUB_ECHO_SECRET=1 MISE_PINNED="dotnet dotnet:microsoft.sqlpackage yq"
expect "apply: SQL authentication publishes, without azure-cli" "0" "$status"
expect "apply: ... signing every call in as the login" "3" "$(grep -l '^"/TargetUser:deployer"$' "$STUB_LOG"/calls/*.rsp | wc -l | tr -d ' ')"
expect "apply: ... with no token" "" "$(cat "$STUB_LOG/az.log")"
expect_not_log "apply: ... and the password isn't in the log" "Dep10yS3cret"
expect "apply: ... nor in SqlPackage's environment" "" "$(cat "$STUB_LOG/env.log")"
apply SQL_USER=deployer
expect "apply: a login without a password is refused" "1" "$status"
expect_log "apply: ... saying which is missing" "and the password is empty"
expect "apply: ... before SqlPackage runs" "" "$(cat "$STUB_LOG/actions.log")"
expect_not_log "apply: ... with the login's own error, not SqlPackage's" "couldn't report"
apply SQL_USER=deployer SQL_PASSWORD=Dep10yS3cret STUB_FAIL=DeployReport
expect_log "apply: an unreachable database names the SQL login" "the SQL login deployer must be a user of sqldb-dev"

plan STUB_SCRIPT=script-create-database.sql CREATE_DATABASE=true
apply PLAN_SHA256="$(output plan-sha256)" STUB_SCRIPT=script-create-database.sql
expect "apply: a plan that creates the database applies" "0" "$status"
expect_log "apply: ... and says it creates it" "Publish creates it, as planned"
expect "apply: ... publishing once" "1" "$(calls_of Publish)"
apply PLAN_SHA256="$(output plan-sha256)" STUB_PUBLISH_EXIT=1 STUB_SCRIPT=script-create-database.sql
expect "apply: a failing create fails" "1" "$status"
expect_log "apply: ... and names the permission" "member of dbmanager in master"
apply PLAN_SHA256="$(output plan-sha256)"
expect "apply: the database was created since the plan: refused" "1" "$status"
expect_log "apply: ... and says so" "sqldb-dev now exists on sql-dev.database.windows.net, but the plan was to create it"
expect "apply: ... without publishing" "0" "$(calls_of Publish)"
jq '.create_database = false' "$PLAN/deploy/target.json" > "$WORK/target.json"
cp "$WORK/target.json" "$PLAN/deploy/target.json"
apply PLAN_SHA256= STUB_SCRIPT=script-create-database.sql
expect "apply: creating a database without create-database is refused" "1" "$status"
expect_log "apply: ... with the reason" "but create-database is off"
expect "apply: ... without publishing" "0" "$(calls_of Publish)"
plan STUB_REPORT=dataloss ALLOW_DATA_LOSS=true
apply PLAN_SHA256="$(output plan-sha256)" STUB_REPORT=dataloss
expect "apply: a plan with allowed data loss applies" "0" "$status"
jq '.allow_data_loss = false' "$PLAN/deploy/target.json" > "$WORK/target.json"
cp "$WORK/target.json" "$PLAN/deploy/target.json"
apply PLAN_SHA256= STUB_REPORT=dataloss
expect "apply: data loss that isn't allowed is refused" "1" "$status"
expect_log "apply: ... with the reason" "has possible data loss, and allow-data-loss is off"
jq '.service = "datafactory"' "$PLAN/deploy/target.json" > "$WORK/target.json"
cp "$WORK/target.json" "$PLAN/deploy/target.json"
apply PLAN_SHA256=
expect_log "apply: another service's plan is refused" "isn't a SQL project plan"
plan
expect_refused "apply: the tools must be pinned" "azure-cli isn't pinned" apply.sh WORKING_DIR=proj PLAN_DIR="$PLAN" PLAN_SHA256="$(output plan-sha256)" WORK_DIR="$WORK/apply-work" MISE_PINNED="dotnet dotnet:microsoft.sqlpackage yq"

# --- mise: the configs a project reads, and the tools a job gets --------------------------------

# A repository whose folders pin tools at three levels:
#   mise.toml                  node, azure-cli, uv and an [env]
#   database/mise.toml         dotnet, yq, terraform (no job needs it) and an
#                              [env]
#   database/Alpha/            no mise.toml
#   database/Beta/mise.toml    dotnet, another version
#   database/Gamma/mise.toml   dotnet and yq, other versions, and jq (no job
#                              needs it, but the project asks for it)
# with gum pinned above the repository and deno in the global mise config.
# Versions are exact and never installed: mise only says what is pinned,
# offline, with its own directories so it leaves nothing on this machine.
mkdir -p "$WORK/mise-home/.config/mise"
MISE_HOME="$(cd "$WORK/mise-home" && pwd -P)"
printf '[tools]\ndeno = "2.1.0"\n' > "$MISE_HOME/.config/mise/config.toml"
MISE_ENV_VARS=(
  HOME="$MISE_HOME" MISE_CONFIG_DIR="$MISE_HOME/.config/mise"
  MISE_DATA_DIR="$MISE_HOME/data" MISE_STATE_DIR="$MISE_HOME/state" MISE_CACHE_DIR="$MISE_HOME/cache" MISE_OFFLINE=1
)
make_repo
REPO="$(pwd -P)"
for project in Alpha Beta Gamma; do
  make_project "database/$project" scripts
done
rm database/Alpha/mise.toml
printf '[tools]\ngum = "0.17.0"\n' > ../mise.toml
cat > mise.toml << 'TOML'
[env]
ROOT_CONFIG_ROOT = "{{config_root}}"

[tools]
node = "22.0.0"
azure-cli = "2.90.0"
uv = "0.12.19"
TOML
cat > database/mise.toml << 'TOML'
[env]
CONFIG_ROOT = "{{config_root}}"

[tools]
dotnet = "10.0.401"
yq = "4.53.6"
terraform = "1.9.0"
TOML
printf '[tools]\ndotnet = "10.0.403"\n' > database/Beta/mise.toml
printf '[tools]\ndotnet = "9.0.100"\nyq = "4.44.1"\njq = "1.7.1"\n' > database/Gamma/mise.toml
git add -A
git commit -qm "mise configs"
SHARED_COMMIT="$(git rev-parse HEAD)"

# Runs a command in WORKING_DIR, scoped as a script that needs TOOLS does
# (cd_working_dir_for_tools); with no TOOLS, as the other areas' scripts are
# (cd_working_dir)
cat > "$WORK/in-project" << SCRIPT
#!/usr/bin/env bash
set -euo pipefail
source "$REPO_ROOT/shared/scripts/common.sh"
read -r -a tools <<< "\$TOOLS"
if [ \${#tools[@]} -gt 0 ]; then
  cd_working_dir_for_tools "\${tools[@]}" > /dev/null
else
  cd_working_dir > /dev/null
fi
exec "\$@"
SCRIPT
chmod +x "$WORK/in-project"
# Usage: [TOOLS=<tools>] in_project <folder in database/> <SHARED_MISE_CONFIG> <command>...
in_project() {
  local project="$1" config="$2"
  shift 2
  env "${MISE_ENV_VARS[@]}" TOOLS="${TOOLS-dotnet yq}" WORKING_DIR="database/$project" SHARED_MISE_CONFIG="$config" "$WORK/in-project" "$@"
}
# mise's JSON list of pinned tools (stdin), as "dotnet=10.0.401 yq=4.53.6"
pin_list() {
  jq -r 'to_entries | map("\(.key)=\(.value[0].requested_version)") | sort | join(" ")'
}
# What the real mise pins for a project, and so would install and run.
# Usage: [TOOLS=<tools>] pins <folder in database/> <SHARED_MISE_CONFIG>
pins() {
  in_project "$1" "$2" "$REAL_MISE" ls --current --json 2> "$WORK/log" | pin_list
}

expect "mise: (unscoped, it reads every level, above the repository and the global config too)" \
  "azure-cli=2.90.0 deno=2.1.0 dotnet=10.0.401 gum=0.17.0 node=22.0.0 terraform=1.9.0 uv=0.12.19 yq=4.53.6" \
  "$( (cd database/Alpha && env "${MISE_ENV_VARS[@]}" MISE_TRUSTED_CONFIG_PATHS="$(dirname "$REPO")" "$REAL_MISE" ls --current --json) 2> "$WORK/log" | pin_list)"

# The default: mise's own search, up to the repository root
expect "search: a project without a config gets the job's tools from a parent, and no others" "dotnet=10.0.401 yq=4.53.6" "$(pins Alpha "")"
expect "search: only what this job needs" "yq=4.53.6" "$(TOOLS=yq pins Alpha "")"
expect "search: the nearest config wins, tool by tool" "dotnet=10.0.403 yq=4.53.6" "$(pins Beta "")"
expect "search: everything the project's own config pins counts" "dotnet=9.0.100 jq=1.7.1 yq=4.44.1" "$(pins Gamma "")"
expect "search: ... whatever the job needs" "azure-cli=2.90.0 dotnet=9.0.100 jq=1.7.1 uv=0.12.19 yq=4.44.1" "$(TOOLS=azure-cli pins Gamma "")"
expect "search: the repository root's config is read, and azure-cli brings uv" "azure-cli=2.90.0 uv=0.12.19 yq=4.53.6" "$(TOOLS="yq azure-cli" pins Alpha "")"
expect "search: nothing above the repository root, nor the global config" "yq=4.53.6" "$(TOOLS="yq gum deno" pins Alpha "")"
expect "search: a parent's [env] applies, with its own config_root" "$REPO/database $REPO" \
  "$(in_project Alpha "" "$REAL_MISE" env --json 2> "$WORK/log" | jq -r '"\(.CONFIG_ROOT) \(.ROOT_CONFIG_ROOT)"')"
expect "search: a project at the repository root has only its own config, and all of it" "azure-cli=2.90.0 node=22.0.0 uv=0.12.19" \
  "$(TOOLS="node gum" pins .. "")"

# Tools under other names, a tool that needs another, and settings
mkdir -p database/Delta database/Epsilon/.config/mise/conf.d "$WORK/outside"
printf '[tools]\n"aqua:mikefarah/yq" = "4.49.2"\n' > database/Delta/mise.toml
expect "search: a project's own pin of a tool under another name counts, beside the parent's" "aqua:mikefarah/yq=4.49.2 yq=4.53.6" "$(TOOLS=yq pins Delta "")"
printf '[tools]\n"dotnet:microsoft.sqlpackage" = "170.5.96"\n' > database/Delta/mise.toml
expect "search: a project's own .NET tool brings the parent's dotnet, which installs it" "dotnet:microsoft.sqlpackage=170.5.96 dotnet=10.0.401 yq=4.53.6" "$(TOOLS=yq pins Delta "")"
printf '[settings]\nenable_tools = ["terraform"]\ndisable_tools = ["yq"]\n' > database/Delta/mise.toml
expect "search: no config's settings change the list" "yq=4.53.6" "$(TOOLS=yq pins Delta "")"
printf '[settings]\nidiomatic_version_file_enable_tools = ["node"]\n' > database/Delta/mise.toml
echo "20.0.0" > database/Delta/.nvmrc
expect "search: the project's own version file counts, where its config reads them" "node=20.0.0 yq=4.53.6" "$(TOOLS=yq pins Delta "")"
expect "search: ... even if the job's environment has a list without it" "node=20.0.0 yq=4.53.6" "$(MISE_ENABLE_TOOLS=yq TOOLS=yq pins Delta "")"
rm database/Delta/.nvmrc
cat > database/Delta/mise.toml << TOML
[env]
ASKED = "{{ exec(command='echo \${MISE_AUTO_INSTALL-on} \${MISE_ENABLE_TOOLS-everything} >> $WORK/asked') }}"

[tools]
jq = "1.7.1"
TOML
TOOLS=yq in_project Delta "" true
expect "search: reading the configs can't install a tool, even from a template" "false everything" "$(sort -u "$WORK/asked")"
printf '[tools]\njq = "1.7.1"\n' > database/Epsilon/.config/mise/conf.d/extra.toml
echo "shellcheck 0.10.0" > database/Epsilon/.tool-versions
expect "search: the project's own configs, under any of mise's names" "jq=1.7.1 shellcheck=0.10.0 yq=4.53.6" "$(TOOLS=yq pins Epsilon "")"
printf '[tools]\nyq = "4.40.1"\njq = "1.7.1"\n' > "$WORK/outside/mise.toml"
ln -s "$WORK/outside" database/Linked
expect "search: a folder that's a symlink to outside the repository has only its own config" "jq=1.7.1 yq=4.40.1" "$(TOOLS="yq gum dotnet" pins Linked "")"
rm -rf database/Delta database/Epsilon database/Linked

# A runtime only a parent pins, which the project's own tool needs
mkdir -p database/Runtimes/App
cat > database/Runtimes/mise.toml << 'TOML'
[tools]
dotnet = "10.0.401"
go = "1.25.0"
node = "22.14.0"
ruby = "3.4.4"
rust = "1.88.0"
uv = "0.8.0"
TOML
while read -r tool runtime; do
  printf '[tools]\n"%s" = "1.0.0"\n' "$tool" > database/Runtimes/App/mise.toml
  expect "search: a project's own ${tool%%:*}: tool brings the parent's ${runtime%%=*}, and no other" \
    "$(printf '%s\n' "$tool=1.0.0" "$runtime" yq=4.53.6 | jq -Rrs 'split("\n") | map(select(. != "")) | sort | join(" ")')" \
    "$(TOOLS=yq pins Runtimes/App "")"
done << 'CASES'
cargo:example rust=1.88.0
dotnet:example dotnet=10.0.401
gem:example ruby=3.4.4
go:example.com/tool go=1.25.0
npm:example node=22.14.0
pipx:example uv=0.8.0
pypi:example uv=0.8.0
CASES
rm -r database/Runtimes

# mise-config instead: that file, and no search
expect "mise-config: the shared file alone, not the root's or the global config" "dotnet=10.0.401 yq=4.53.6" "$(TOOLS="dotnet yq node deno" pins Alpha database/mise.toml)"
expect "mise-config: a project overrides one tool and keeps the rest" "dotnet=10.0.403 yq=4.53.6" "$(pins Beta database/mise.toml)"
expect "mise-config: a project overrides every tool, and adds its own" "dotnet=9.0.100 jq=1.7.1 yq=4.44.1" "$(pins Gamma database/mise.toml)"
expect "mise-config: a path is normalized" "dotnet=10.0.401 yq=4.53.6" "$(pins Alpha ./database/../database/mise.toml)"
mkdir -p .github
sed 's/4.53.6/4.50.1/' database/mise.toml > .github/sql-tools.toml
expect "mise-config: a file that isn't in a parent folder, instead of the one that is" "dotnet=10.0.401 yq=4.50.1" "$(pins Alpha .github/sql-tools.toml)"
expect "mise-config: the project's own file is still its own" "dotnet=9.0.100 jq=1.7.1 yq=4.44.1" "$(TOOLS=yq pins Gamma database/Gamma/mise.toml)"
mkdir -p database/Gamma/ci
cp database/mise.toml database/Gamma/ci/tools.toml
expect "mise-config: a file somewhere in the project's folder isn't" "dotnet=9.0.100 jq=1.7.1 yq=4.44.1" "$(TOOLS=yq pins Gamma database/Gamma/ci/tools.toml)"
rm -r database/Gamma/ci
mv database/Gamma/mise.toml .github/gamma.toml
ln -s ../../.github/gamma.toml database/Gamma/mise.toml
for config in database/Gamma/mise.toml .github/gamma.toml; do
  expect "mise-config: the project's own file is its own when it's a symlink too, named as ${config}" "dotnet=9.0.100 jq=1.7.1 yq=4.44.1" "$(TOOLS=yq pins Gamma "$config")"
done
rm database/Gamma/mise.toml
mv .github/gamma.toml database/Gamma/mise.toml
expect "mise-config: config_root in the file is its own folder, as it is locally" "$REPO/database" \
  "$(in_project Alpha database/mise.toml "$REAL_MISE" env --json 2> "$WORK/log" | jq -r .CONFIG_ROOT)"

# What the scripts tell mise. Without tools (OpenTofu, Data Factory and
# Synapse), exactly what it was before any of this: the module's own config.
# Usage: [TOOLS=<tools>] scope_env <SHARED_MISE_CONFIG>
scope_env() {
  in_project Beta "$1" env | grep -E '^MISE_(CEILING|TRUSTED|CONFIG|GLOBAL|SYSTEM|ENABLE)' | LC_ALL=C sort
}
expect "module only: the scoping is as it was" "MISE_CEILING_PATHS=$REPO/database
MISE_CONFIG_DIR=/nonexistent/actions-mise
MISE_GLOBAL_CONFIG_FILE=/nonexistent/actions-mise/config.toml
MISE_SYSTEM_CONFIG_DIR=/nonexistent/actions-mise
MISE_SYSTEM_CONFIG_FILE=/nonexistent/actions-mise/config.toml
MISE_TRUSTED_CONFIG_PATHS=$REPO/database/Beta" "$(TOOLS="" scope_env "")"
expect "module only: the module's own pins, all of them" "dotnet=9.0.100 jq=1.7.1 yq=4.44.1" "$(TOOLS="" pins Gamma "")"
expect "module only: ... and nothing from its parents" "dotnet=10.0.403" "$(TOOLS="" pins Beta "")"
expect "search: the ceiling moves above the repository root, which is trusted" "MISE_CEILING_PATHS=$(dirname "$REPO")
MISE_CONFIG_DIR=/nonexistent/actions-mise
MISE_ENABLE_TOOLS=dotnet,yq
MISE_GLOBAL_CONFIG_FILE=/nonexistent/actions-mise/config.toml
MISE_SYSTEM_CONFIG_DIR=/nonexistent/actions-mise
MISE_SYSTEM_CONFIG_FILE=/nonexistent/actions-mise/config.toml
MISE_TRUSTED_CONFIG_PATHS=$REPO" "$(scope_env "")"
expect "mise-config: the ceiling stays; the file takes the global config's slot, and is trusted" "MISE_CEILING_PATHS=$REPO/database
MISE_CONFIG_DIR=/nonexistent/actions-mise
MISE_ENABLE_TOOLS=dotnet,yq
MISE_GLOBAL_CONFIG_FILE=$REPO/database/mise.toml
MISE_GLOBAL_CONFIG_ROOT=$REPO/database
MISE_SYSTEM_CONFIG_DIR=/nonexistent/actions-mise
MISE_SYSTEM_CONFIG_FILE=/nonexistent/actions-mise/config.toml
MISE_TRUSTED_CONFIG_PATHS=$REPO/database/Beta:$REPO/database/mise.toml" "$(scope_env database/mise.toml)"

# The other areas stay that way: none of their scripts names its tools, and
# none of their workflows or actions asks for a search
expect "module only: no other area's script asks for more" "" \
  "$(cd "$REPO_ROOT" && grep -rnE 'cd_working_dir_for_tools|scope_mise_to_job' opentofu datafactory synapse arm || true)"
expect "module only: nor does any other workflow or action" "" \
  "$(cd "$REPO_ROOT" && grep -rlE 'search-parents|SEARCH_PARENTS|mise-config|SHARED_MISE_CONFIG' .github/workflows opentofu datafactory synapse arm shared --include='*.yaml' |
    grep -vxE '\.github/workflows/(sqlproject|sqlproject-deploy|ci)\.yaml|shared/setup/action\.yaml' || true)"

# mise-install.sh, with the real mise saying what is pinned
MISE_INSTALL=../../shared/scripts/mise-install.sh
SETUP=("${MISE_ENV_VARS[@]}" STUB_REAL_MISE=1 INSTALL=false)
run "$MISE_INSTALL" "${SETUP[@]}" SEARCH_PARENTS=true WORKING_DIR=database/Alpha REQUIRED_TOOLS="dotnet yq azure-cli"
expect "setup: a project without a mise.toml passes with the search" "0" "$status"
expect_log "setup: ... and the log says which configs it read" "mise configs, the nearest first: database/mise.toml, mise.toml"
expect_refused "setup: search, a tool no config pins" \
  "Not pinned for database/Beta: powershell. Read: database/Beta/mise.toml, database/mise.toml, mise.toml. Pin it in one of them, under that name, e.g. 'mise use --path database/Beta/mise.toml powershell@<version>'." \
  "$MISE_INSTALL" "${SETUP[@]}" SEARCH_PARENTS=true WORKING_DIR=database/Beta REQUIRED_TOOLS="dotnet yq powershell"
expect_refused "setup: search, nor is a tool pinned above the repository" "Not pinned for database/Alpha: gum." \
  "$MISE_INSTALL" "${SETUP[@]}" SEARCH_PARENTS=true WORKING_DIR=database/Alpha REQUIRED_TOOLS="dotnet gum"
run "$MISE_INSTALL" "${SETUP[@]}" WORKING_DIR=database/Alpha SHARED_MISE_CONFIG=database/mise.toml REQUIRED_TOOLS="dotnet yq"
expect "setup: a project without a mise.toml passes with mise-config" "0" "$status"
expect_refused "setup: module only, it's refused" "No mise config in database/Alpha. Every root module, factory or workspace folder pins its own tools: add a mise.toml there, e.g. 'mise use dotnet@<version> '." \
  "$MISE_INSTALL" "${SETUP[@]}" WORKING_DIR=database/Alpha REQUIRED_TOOLS=dotnet
expect_refused "setup: mise-config, a tool neither file pins" \
  "Not pinned for database/Beta: azure-cli. Read: database/Beta/mise.toml, database/mise.toml. Pin it in one of them, under that name, e.g. 'mise use --path database/mise.toml azure-cli@<version>'." \
  "$MISE_INSTALL" "${SETUP[@]}" SEARCH_PARENTS=true WORKING_DIR=database/Beta SHARED_MISE_CONFIG=database/mise.toml REQUIRED_TOOLS="dotnet yq azure-cli"
expect_refused "setup: mise-config, a tool only the root pins isn't pinned" "Not pinned for database/Alpha: node." \
  "$MISE_INSTALL" "${SETUP[@]}" WORKING_DIR=database/Alpha SHARED_MISE_CONFIG=database/mise.toml REQUIRED_TOOLS="dotnet node"
expect_refused "setup: mise-config, nor is one only the global config pins" "Not pinned for database/Alpha: deno." \
  "$MISE_INSTALL" "${SETUP[@]}" WORKING_DIR=database/Alpha SHARED_MISE_CONFIG=database/mise.toml REQUIRED_TOOLS="dotnet deno"
expect_refused "setup: module only, the message is the old one" \
  "database/Beta's mise config doesn't pin: yq. The enabled checks need them; add them there (e.g. 'mise use yq@<version>'), or turn those checks off. Tools pinned in parent directories, like the repository root, aren't used." \
  "$MISE_INSTALL" "${SETUP[@]}" WORKING_DIR=database/Beta REQUIRED_TOOLS="dotnet yq"
expect_refused "setup: a failed install says what to check, a missing runtime too" \
  "mise install failed in database/Beta. Check each tool and version in database/Beta/mise.toml, database/mise.toml, mise.toml exists ('mise ls-remote <tool>'). If its message says a command wasn't found, pin the tool that has it (e.g. node, python or go) in database/Beta/mise.toml: the job installs only its own tools from any other config." \
  "$MISE_INSTALL" "${SETUP[@]}" INSTALL=true STUB_INSTALL_EXIT=1 SEARCH_PARENTS=true WORKING_DIR=database/Beta REQUIRED_TOOLS=dotnet
run "$MISE_INSTALL" "${SETUP[@]}" INSTALL=true STUB_INSTALL_EXIT=1 WORKING_DIR=database/Beta REQUIRED_TOOLS=dotnet
expect "setup: module only, the message is the old one after a failed install" "1 true" \
  "$status $(grep -q "mise install failed in database/Beta. Check each tool and version in its mise config exists ('mise ls-remote <tool>')\.$" "$WORK/log" && echo true)"
printf '[tools]\n"aqua:mikefarah/yq" = "4.53.6"\ndotnet = "10.0.401"\n' > .github/alias.toml
expect_refused "setup: a tool pinned only under another name says which name to use" \
  "Not pinned for database/Alpha: yq. Read: .github/alias.toml. Pin it in one of them, under that name, e.g. 'mise use --path .github/alias.toml yq@<version>'." \
  "$MISE_INSTALL" "${SETUP[@]}" WORKING_DIR=database/Alpha SHARED_MISE_CONFIG=.github/alias.toml REQUIRED_TOOLS="dotnet yq"

# No config anywhere, and one mise can't read: in setup and in every script
# Usage: refused_everywhere "<case name>" "<message>" [VAR=value ...]
refused_everywhere() {
  local name="$1" message="$2"
  shift 2
  expect_refused "setup: $name" "$message" "$MISE_INSTALL" "${SETUP[@]}" SEARCH_PARENTS=true WORKING_DIR=database/Alpha REQUIRED_TOOLS=dotnet "$@"
  expect_refused "deployments: $name" "$message" deployments.sh WORKING_DIR=database/Alpha DEPLOYMENTS='deployments/*.publish.xml' APPLY=false "$@"
  expect_refused "build: $name" "$message" build.sh WORKING_DIR=database/Alpha OUTPUT_DIR="$WORK/dacpac" WORK_DIR="$WORK/build-work" "$@"
}
mkdir "$WORK/aside"
mv mise.toml "$WORK/aside/root.toml"
mv database/mise.toml "$WORK/aside/database.toml"
refused_everywhere "no mise config up to the repository root" \
  "No mise config for database/Alpha. Searched: database/Alpha, database, the repository root. Pin the tools in a mise.toml in one of them, e.g. 'mise use --path database/Alpha/mise.toml "
expect_log "build: ... and how to fix it" "dotnet@<version>', or set mise-config to a file elsewhere in the repository."
echo '[tools' > database/mise.toml
refused_everywhere "a parent's config mise can't read" \
  "mise couldn't read the configs for database/Alpha (its message is above). Fix what it names. Searched: database/Alpha, database, the repository root. To try it, run 'mise config ls' in database/Alpha."
expect "build: ... and mise names the file" "true" "$(grep -q 'database/mise.toml' "$WORK/log" && echo true)"
mv "$WORK/aside/root.toml" mise.toml
mv "$WORK/aside/database.toml" database/mise.toml

# What mise-config may name: checked first by setup, then by every script
echo '[tools]' > "$WORK/outside.toml"
ln -s "$WORK/outside.toml" database/outside.toml
ln -s mise.toml database/link.toml
ln -s nowhere.toml database/broken.toml
OUTSIDE="climbs out of the repository. Use a path relative to the repository root."
MISSING="doesn't exist. It's relative to the repository root. Create it (e.g. 'mise use --path"
while IFS='|' read -r what config message; do
  expect_refused "setup: mise-config, $what" "mise-config '${config}' ${message}" \
    "$MISE_INSTALL" "${SETUP[@]}" WORKING_DIR=database/Beta SHARED_MISE_CONFIG="$config" REQUIRED_TOOLS=dotnet
  expect_refused "deployments: mise-config, $what" "mise-config '${config}' ${message}" \
    deployments.sh WORKING_DIR=database/Beta SHARED_MISE_CONFIG="$config" DEPLOYMENTS='deployments/*.publish.xml' APPLY=false
  expect_refused "build: mise-config, $what" "mise-config '${config}' ${message}" \
    build.sh WORKING_DIR=database/Beta SHARED_MISE_CONFIG="$config" OUTPUT_DIR="$WORK/dacpac" WORK_DIR="$WORK/build-work"
done << CASES
a missing file|database/tools.toml|${MISSING} database/tools.toml dotnet@<version>'), or clear mise-config to use each project's own mise.toml and its parent folders'.
a broken symlink|database/broken.toml|${MISSING} database/broken.toml
a folder|database|is a folder. Name the file, e.g. database/mise.toml.
outside the repository|../outside.toml|${OUTSIDE}
an absolute path|${WORK}/outside.toml|${OUTSIDE}
a symlink to outside the repository|database/outside.toml|${OUTSIDE}
CASES

TWO_LINES=$'database/mise.toml\ndatabase/Beta/mise.toml'
for script in "$MISE_INSTALL" deployments.sh build.sh; do
  expect_refused "$(basename "$script"): mise-config with a line break" \
    "mise-config 'database/mise.toml database/Beta/mise.toml' has a line break. It names one file: write the path on one line, without a | block." \
    "$script" "${SETUP[@]}" WORKING_DIR=database/Beta SHARED_MISE_CONFIG="$TWO_LINES" REQUIRED_TOOLS=dotnet \
    DEPLOYMENTS='deployments/*.publish.xml' APPLY=false OUTPUT_DIR="$WORK/dacpac" WORK_DIR="$WORK/build-work"
done

# The scripts, with the shared config
# Usage: shared <script> <project> [VAR=value ...]
shared() {
  local script="$1" project="$2"
  shift 2
  run "$script" WORKING_DIR="database/$project" SHARED_MISE_CONFIG=database/mise.toml "$@"
}
DEPLOYMENTS_ENV=(DEPLOYMENTS='deployments/*.publish.xml' APPLY_ENVIRONMENT='{deployment}')
shared deployments.sh Alpha "${DEPLOYMENTS_ENV[@]}"
expect "deployments: a project without a mise.toml passes with mise-config" "0" "$status"
matrix="$(output matrix)"
expect "stale plan: mise-config counts, for every deployment" "true true" "$(watched dev database/mise.toml) $(watched prod database/mise.toml)"
expect "stale plan: ... the root's mise.toml doesn't" "false" "$(watched dev mise.toml)"
shared deployments.sh Alpha "${DEPLOYMENTS_ENV[@]}" PREFLIGHT_PATHS='database/Alpha !database/mise.toml'
matrix="$(output matrix)"
expect "stale plan: mise-config counts whatever preflight-paths says" "true" "$(watched dev database/mise.toml)"
shared deployments.sh Alpha "${DEPLOYMENTS_ENV[@]}" SHARED_MISE_CONFIG=./database/link.toml
matrix="$(output matrix)"
expect "stale plan: a symlink and the file it leads to both count" "true true" "$(watched dev database/link.toml) $(watched dev database/mise.toml)"

# The apply's check adds the file itself, for callers without deployments.sh
# Usage: stale <changed file> <preflight paths> [VAR=value ...]   (prints
# true if a change to the file on the target branch makes the plan stale)
stale() {
  local file="$1" paths="$2"
  shift 2
  run ../../shared/scripts/apply-preflight.sh GH_TOKEN=x GITHUB_REPOSITORY=example/repo TARGET_BRANCH=main \
    TARGET_SHA="$SHARED_COMMIT" STUB_CHANGED="$file" PREFLIGHT_PATHS="$paths" "$@"
  if [ "$status" -eq 0 ]; then
    echo false
  elif grep -qF "Files this plan depends on changed on main since it was made (${file})" "$WORK/log"; then
    echo true
  else
    cat "$WORK/log"
  fi
}
CONFIG=SHARED_MISE_CONFIG=database/mise.toml
expect "preflight: without mise-config, only the given paths count" "false true" \
  "$(stale database/mise.toml database/Beta) $(stale database/Beta/x.sql database/Beta)"
expect "preflight: an empty mise-config changes nothing" "false" "$(stale database/mise.toml database/Beta SHARED_MISE_CONFIG=)"
expect "preflight: mise-config counts, and so do the given paths" "true true" \
  "$(stale database/mise.toml database/Beta "$CONFIG") $(stale database/Beta/x.sql database/Beta "$CONFIG")"
expect "preflight: ... but nothing else" "false" "$(stale mise.toml database/Beta "$CONFIG")"
expect "preflight: a ! entry doesn't hide mise-config" "true" "$(stale database/mise.toml 'database/** !database/mise.toml' "$CONFIG")"
expect "preflight: a symlink and the file it leads to both count" "true true" \
  "$(stale database/link.toml database/Beta SHARED_MISE_CONFIG=database/link.toml) $(stale database/mise.toml database/Beta SHARED_MISE_CONFIG=database/link.toml)"
expect_refused "preflight: a mise-config that doesn't exist" "mise-config 'database/tools.toml' doesn't exist" \
  ../../shared/scripts/apply-preflight.sh GH_TOKEN=x GITHUB_REPOSITORY=example/repo TARGET_BRANCH=main \
  TARGET_SHA="$SHARED_COMMIT" STUB_CHANGED=x PREFLIGHT_PATHS=database/Beta SHARED_MISE_CONFIG=database/tools.toml
# Through sqlproject.yaml both add it: the list already has it
shared deployments.sh Alpha "${DEPLOYMENTS_ENV[@]}"
paths="$(output matrix | jq -r '.deployment[] | select(.name == "dev") | .preflight_paths')"
expect "preflight: added twice, mise-config, the project and its profile count" "true true true" \
  "$(stale database/mise.toml "$paths" "$CONFIG") $(stale database/Alpha/x.sql "$paths" "$CONFIG") $(stale database/Alpha/deployments/dev.publish.xml "$paths" "$CONFIG")"
expect "preflight: ... and another deployment's profile still doesn't" "false" "$(stale database/Alpha/deployments/prod.publish.xml "$paths" "$CONFIG")"

# The apply's check also watches what mise's search could read
SEARCH=(SEARCH_PARENTS=true WORKING_DIR=database/Alpha)
# Every name mise documents ("Config file locations"), and the other
# files it reads beside them
CONFIG_NAMES="mise.toml .mise.toml mise.local.toml .mise.local.toml mise/config.toml mise/conf.d/a.toml
  .mise/config.toml .mise/conf.d/a.toml .config/mise.toml .config/mise.local.toml .config/mise/mise.toml
  .config/mise/config.toml .config/mise/config.local.toml .config/mise/conf.d/a.toml .tool-versions"
ENV_NAMES="mise.ci.toml .mise.ci.toml mise.ci.local.toml mise/config.ci.toml .mise/config.ci.toml .config/mise.ci.toml .config/mise/config.ci.toml .miserc.toml .miserc.local.toml .config/miserc.toml"
missed=""
while IFS= read -r name; do
  for folder in database/Alpha/ database/ ""; do
    [ "$(stale "${folder}${name}" database/Alpha/Tables "${SEARCH[@]}")" = true ] || missed+=" ${folder}${name}"
  done
  [ "$(stale "database/Alpha/$name" database/Alpha/Tables "${SEARCH[@]}" "$CONFIG")" = true ] || missed+=" ${name} with mise-config"
done < <(list_items "$CONFIG_NAMES $ENV_NAMES")
expect "preflight: search, any config in the project's folder or one above counts, though none of these exist here" "" "$missed"
missed=""
mkdir "$WORK/names"
while IFS= read -r name; do
  mkdir -p "$WORK/names/$(dirname "$name")"
  echo > "$WORK/names/$name"
  read_by_mise="$(cd "$WORK/names" && env "${MISE_ENV_VARS[@]}" MISE_TRUSTED_CONFIG_PATHS="$WORK" "$REAL_MISE" config ls --json 2> "$WORK/log")"
  jq -e --arg name "/names/$name" 'any(.[]; .path | endswith($name))' <<< "$read_by_mise" > /dev/null || missed+=" $name"
  rm "$WORK/names/$name"
done < <(list_items "$CONFIG_NAMES")
expect "preflight: ... and they are names the real mise reads" "" "$missed"
for file in database/Beta/mise.toml README.md database/README.md database/mise/tasks/lint.sh mise.toml.bak misery.toml docs/mise.toml mise/other.toml .config/other.toml; do
  expect "preflight: search, ${file} doesn't" "false" "$(stale "$file" database/Alpha "${SEARCH[@]}")"
done
expect "preflight: search, the given paths still count" "true" "$(stale database/Alpha/x.sql database/Alpha "${SEARCH[@]}")"
expect "preflight: search, a ! entry doesn't hide a parent's config" "true true" \
  "$(stale mise.toml '** !mise.toml !database/**' "${SEARCH[@]}") $(stale database/mise.toml '** !mise.toml !database/**' "${SEARCH[@]}")"
expect "preflight: ... nor the project's own, with mise-config too" "true true" \
  "$(stale database/Alpha/mise.toml '** !**/mise.toml' "${SEARCH[@]}") $(stale database/Alpha/mise.toml '** !**/mise.toml' "${SEARCH[@]}" "$CONFIG")"
expect "preflight: search, a project at the root has only its own config" "true false true" \
  "$(stale mise.toml src SEARCH_PARENTS=true WORKING_DIR=.) $(stale database/mise.toml src SEARCH_PARENTS=true WORKING_DIR=.) $(stale src/x.sql src SEARCH_PARENTS=true WORKING_DIR=.)"
expect "preflight: without the search (the other areas), no parent counts" "false false" \
  "$(stale mise.toml database/Alpha WORKING_DIR=database/Alpha) $(stale database/mise.toml database/Alpha WORKING_DIR=database/Alpha)"
expect "preflight: ... nor the module's own config, if the paths leave it out" "false" "$(stale database/Beta/mise.toml database/Beta/Tables WORKING_DIR=database/Beta)"
expect "preflight: with mise-config, no parent but it counts" "false true" \
  "$(stale mise.toml database/Alpha "${SEARCH[@]}" "$CONFIG") $(stale database/mise.toml database/Alpha "${SEARCH[@]}" "$CONFIG")"
mkdir -p links/Alpha
ln -s ../database/mise.toml links/mise.toml
ln -s ../../.github/alias.toml links/Alpha/mise.toml
expect "preflight: search, the file a symlinked config leads to counts, the project's own too" "true true" \
  "$(stale database/mise.toml links/Alpha SEARCH_PARENTS=true WORKING_DIR=links/Alpha) $(stale .github/alias.toml links/Alpha SEARCH_PARENTS=true WORKING_DIR=links/Alpha)"
rm -r links
# Through sqlproject.yaml, with the list deployments.sh made
run deployments.sh WORKING_DIR=database/Alpha "${DEPLOYMENTS_ENV[@]}"
expect "deployments: a project without a mise.toml passes with the search" "0" "$status"
paths="$(output matrix | jq -r '.deployment[] | select(.name == "dev") | .preflight_paths')"
expect "preflight: search, after deployments.sh" "true true true false" \
  "$(stale mise.toml "$paths" "${SEARCH[@]}") $(stale database/mise.toml "$paths" "${SEARCH[@]}") $(stale database/Alpha/deployments/dev.publish.xml "$paths" "${SEARCH[@]}") $(stale database/Alpha/deployments/prod.publish.xml "$paths" "${SEARCH[@]}")"
expect "preflight: search, a caller that lists a parent's config itself changes nothing" "true false" \
  "$(stale database/mise.toml "database/mise.toml $paths database/mise.toml" "${SEARCH[@]}") $(stale README.md "database/mise.toml $paths" "${SEARCH[@]}")"

# Names the list of paths would read as something else
while IFS='|' read -r what config; do
  mkdir -p "$(dirname "$config")"
  cp database/mise.toml "$config"
  shared deployments.sh Alpha "${DEPLOYMENTS_ENV[@]}" SHARED_MISE_CONFIG="$config"
  matrix="$(output matrix)"
  expect "stale plan: mise-config with $what counts" "true" "$(watched dev "$config")"
  expect "preflight: so does it for the apply alone" "true" "$(stale "$config" database/Beta SHARED_MISE_CONFIG="$config")"
  project="$(dirname "$config")/Alpha"
  mkdir -p "$project"
  expect "preflight: ... and as a parent's config" "true" "$(stale "$config" database/Beta SEARCH_PARENTS=true WORKING_DIR="$project")"
done << CASES
a space|shared tools/mise.toml
a tab|shared$(printf '\t')tabs/mise.toml
a leading !|!shared/mise.toml
a leading #|#shared/mise.toml
CASES
run deployments.sh WORKING_DIR=database/Beta "${DEPLOYMENTS_ENV[@]}"
matrix="$(output matrix)"
run deployments.sh WORKING_DIR=database/Beta "${DEPLOYMENTS_ENV[@]}" SHARED_MISE_CONFIG=
expect "deployments: an empty mise-config changes nothing" "$matrix" "$(output matrix)"
expect "stale plan: ... and its list has only the project's own files (the apply's check adds the parents')" "false true" "$(watched dev database/mise.toml) $(watched dev database/Beta/mise.toml)"

# A job's steps must agree on its tools: a step with a longer list than Set
# up tools had would install the rest, and one with a shorter list couldn't
# run one. So each job's Set up tools, with the required-tools the workflow
# gives it, then its script: one list. Alpha's tools all come from parents,
# and one of them no job needs.
# Usage: required_tools <workflow> <job> <azure-cli or nothing>
required_tools() {
  yq -o json '.' "$REPO_ROOT/.github/workflows/$1" | jq -r --arg job "$2" --arg azure "$3" '
    .jobs[$job].steps[] | select(.name == "Set up tools") | .with["required-tools"]
    | gsub("\\$\\{\\{.*azure-cli.*\\}\\}"; $azure)'
}
# Usage: job_tools <workflow> <job> <azure-cli or nothing> <script> [VAR=value ...]
job_tools() {
  local workflow="$1" job="$2" azure="$3" script="$4"
  shift 4
  : > "$STUB_LOG/tools.log"
  run "$MISE_INSTALL" SEARCH_PARENTS=true WORKING_DIR=database/Alpha REQUIRED_TOOLS="$(required_tools "$workflow" "$job" "$azure")" "$@"
  [ "$status" -eq 0 ] || cat "$WORK/log"
  run "$script" WORKING_DIR=database/Alpha "$@"
  [ "$status" -eq 0 ] || cat "$WORK/log"
  sort -u "$STUB_LOG/tools.log"
}
sed -i.bak 's/^yq = .*/&\n"dotnet:microsoft.sqlpackage" = "170.5.96"/' database/mise.toml
rm database/mise.toml.bak
reset_stub_log
expect "tools: the build job's" "dotnet" \
  "$(job_tools sqlproject.yaml build "" build.sh OUTPUT_DIR="$WORK/dacpac-search" WORK_DIR="$WORK/build-work" SCRIPTS_BASE="$SHARED_COMMIT")"
expect "tools: the deployments job's" "yq" "$(job_tools sqlproject.yaml deployments "" deployments.sh "${DEPLOYMENTS_ENV[@]}")"
PLAN_ENV=(DACPAC_DIR="$WORK/dacpac-search" PROFILE=deployments/dev.publish.xml PLAN_DIR="$PLAN" WORK_DIR="$WORK/plan-work")
expect "tools: the plan job's, against a dacpac" "dotnet,dotnet:microsoft.sqlpackage,yq" \
  "$(job_tools sqlproject-deploy.yaml plan "" plan.sh "${PLAN_ENV[@]}" TARGET_DACPAC="$WORK/dacpac-search/x.dacpac")"
expect "tools: ... with SQL authentication" "dotnet,dotnet:microsoft.sqlpackage,yq" \
  "$(job_tools sqlproject-deploy.yaml plan "" plan.sh "${PLAN_ENV[@]}" SQL_USER=u SQL_PASSWORD=p)"
expect "tools: ... with Entra ID" "azure-cli,dotnet,dotnet:microsoft.sqlpackage,uv,yq" \
  "$(job_tools sqlproject-deploy.yaml plan azure-cli plan.sh "${PLAN_ENV[@]}")"
sha256="$(output plan-sha256)"
expect "tools: the apply job's, with SQL authentication" "dotnet,dotnet:microsoft.sqlpackage,yq" \
  "$(job_tools sqlproject-deploy.yaml apply "" apply.sh PLAN_DIR="$PLAN" PLAN_SHA256="$sha256" WORK_DIR="$WORK/apply-work" SQL_USER=u SQL_PASSWORD=p)"
expect "tools: ... with Entra ID" "azure-cli,dotnet,dotnet:microsoft.sqlpackage,uv,yq" \
  "$(job_tools sqlproject-deploy.yaml apply azure-cli apply.sh PLAN_DIR="$PLAN" PLAN_SHA256="$sha256" WORK_DIR="$WORK/apply-work")"
: > "$STUB_LOG/tools.log"
run "$MISE_INSTALL" WORKING_DIR=database/Gamma REQUIRED_TOOLS=yq
expect "tools: module only, everything the module pins is installed" "0 everything" "$status $(cat "$STUB_LOG/tools.log")"

# Every tool, in every job, runs with the config setup installed from
reset_stub_log
shared deployments.sh Alpha "${DEPLOYMENTS_ENV[@]}"
shared build.sh Alpha OUTPUT_DIR="$WORK/dacpac-shared" WORK_DIR="$WORK/build-work"
expect "mise-config: the build passes" "0" "$status"
shared plan.sh Alpha DACPAC_DIR="$WORK/dacpac-shared" PROFILE=deployments/dev.publish.xml PLAN_DIR="$PLAN" WORK_DIR="$WORK/plan-work"
expect "mise-config: the plan passes" "0" "$status"
shared apply.sh Alpha PLAN_DIR="$PLAN" PLAN_SHA256="$(output plan-sha256)" WORK_DIR="$WORK/apply-work"
expect "mise-config: the apply passes" "0" "$status"
expect "mise-config: ... and publishes" "1" "$(calls_of Publish)"
expect "mise-config: every tool ran with the shared config" "$REPO/database/mise.toml" "$(sort -u "$STUB_LOG/mise.log")"
expect_refused "build: a tool no config pins says which were read, and where to add it" \
  "dotnet isn't pinned for database/Alpha. Read: database/mise.toml. Pin it in one of them, under that name, e.g. 'mise use --path database/mise.toml dotnet@<version>'." \
  build.sh WORKING_DIR=database/Alpha SHARED_MISE_CONFIG=database/mise.toml OUTPUT_DIR="$WORK/dacpac" WORK_DIR="$WORK/build-work" MISE_PINNED=yq

# The base commit is built with the configs in its own checkout, searched up
# to that checkout's root
# Usage: compare_searched <project> <base commit>
compare_searched() {
  reset_stub_log
  run build.sh WORKING_DIR="database/$1" OUTPUT_DIR="$WORK/dacpac" WORK_DIR="$WORK/build-work" SCRIPTS_BASE="$2" "${MISE_ENV_VARS[@]}" STUB_REAL_MISE=1
}
compare_searched Alpha "$SHARED_COMMIT"
expect "base commit: search, with a parent's config there, the scripts compare" "false" "$(output deployment-scripts-changed)"
expect "base commit: ... read up to its own root, not this checkout's" \
  "$(cd "$WORK" && pwd -P)/build-work $(cd "$WORK" && pwd -P)/build-work/base-tree" "$(tail -1 "$STUB_LOG/scope.log")"
expect "base commit: ... which this checkout's build doesn't leave" "$(dirname "$REPO") $REPO" "$(head -1 "$STUB_LOG/scope.log")"

# With mise-config, its own copy of that file
# Usage: compare <project> <base commit>
compare() {
  reset_stub_log
  shared build.sh "$1" OUTPUT_DIR="$WORK/dacpac" WORK_DIR="$WORK/build-work" SCRIPTS_BASE="$2" "${MISE_ENV_VARS[@]}" STUB_REAL_MISE=1
}
compare Alpha "$SHARED_COMMIT"
expect "base commit: with the shared config there, the scripts compare" "false" "$(output deployment-scripts-changed)"
expect "base commit: ... and it's the base's own copy" "true" "$(grep -q '/build-work/base-tree/database/mise.toml$' "$STUB_LOG/mise.log" && echo true)"
git rm -q --cached database/mise.toml
git commit -qm "no shared config yet"
compare_searched Alpha "$(git rev-parse HEAD)"
expect "base commit: search, with no dotnet in its configs, the scripts count as changed" "true" "$(output deployment-scripts-changed)"
expect_log "base commit: ... and the log says why" "doesn't pin dotnet for database/Alpha. Read: mise.toml."
compare Beta "$(git rev-parse HEAD)"
expect "base commit: without the shared config, the search finds the project's own" "false" "$(output deployment-scripts-changed)"
expect "base commit: ... not the pull request's copy" "/nonexistent/actions-mise/config.toml" "$(tail -1 "$STUB_LOG/mise.log")"
compare Alpha "$(git rev-parse HEAD)"
expect "base commit: with neither, the build still passes" "0" "$status"
expect "base commit: ... and the scripts count as changed" "true" "$(output deployment-scripts-changed)"
expect_log "base commit: ... with a warning" "didn't build, so the deployment scripts count as changed"

# A step that forgot to pass mise-config on would install or run other tools,
# and CI's calls never reach the apply. Prints the steps that did.
# Usage: steps_without_config <workflow>
PASSED_ON="\${{ inputs.mise-config }}"
steps_without_config() {
  yq -o json '.' "$REPO_ROOT/.github/workflows/$1" | jq -r --arg passed "$PASSED_ON" '
    .jobs[].steps[]? | select((.uses // "") | test("^\\$/(shared/setup|sqlproject/[a-z]+)$"))
    | select(.with["mise-config"] != $passed) | .name'
}
expect "sqlproject.yaml: every step that uses tools gets mise-config" "" "$(steps_without_config sqlproject.yaml)"
expect "sqlproject-deploy.yaml: so does every one of its steps" "" "$(steps_without_config sqlproject-deploy.yaml)"
# Likewise the search: without it, Set up tools reads only the project's own
expect "sqlproject*.yaml: every Set up tools step searches the parents" "4 of 4" \
  "$(for workflow in sqlproject sqlproject-deploy; do yq -o json '.' "$REPO_ROOT/.github/workflows/$workflow.yaml"; done | jq -rs '
    [.[].jobs[].steps[]? | select((.uses // "") | endswith("/shared/setup"))]
    | "\(map(select(.with["search-parents"] == true)) | length) of \(length)"')"
expect "shared/setup: its script gets search-parents, off by default" "false \${{ inputs.search-parents }}" \
  "$(yq -o json '.' "$REPO_ROOT/shared/setup/action.yaml" | jq -r '"\(.inputs["search-parents"].default) \(.runs.steps[] | select(.env.WORKING_DIR) | .env.SEARCH_PARENTS)"')"
for action in shared/setup sqlproject/deployments sqlproject/build sqlproject/plan sqlproject/apply; do
  expect "${action}: its script gets mise-config" "1" \
    "$(yq -o json '.' "$REPO_ROOT/$action/action.yaml" | jq --arg passed "$PASSED_ON" '[.runs.steps[] | select(.env.WORKING_DIR and (.run | contains("apply-preflight") | not) and .env.SHARED_MISE_CONFIG == $passed)] | length')"
done
expect "sqlproject/apply: so does its stale-plan check, with the search" "$PASSED_ON true \${{ inputs.working-directory }}" \
  "$(yq -o json '.' "$REPO_ROOT/sqlproject/apply/action.yaml" | jq -r '.runs.steps[] | select(.env.PREFLIGHT_PATHS) | .env | "\(.SHARED_MISE_CONFIG) \(.SEARCH_PARENTS) \(.WORKING_DIR)"')"
cd "$WORK"

# --- shared/pr-comment: blocked-reason ----------------------------------------------------------------

comment() {
  rm -f "$STUB_LOG/gh-body.json"
  run "../../shared/scripts/pr-comment.sh" GH_TOKEN=x GITHUB_REPOSITORY=org/repo PR_NUMBER=7 HEAD_SHA=abc1234def COMMENT_KEY=k APPLY_STATUS=blocked SUMMARY_FILE="$PLAN/summary.md" "$@"
  jq -r .body "$STUB_LOG/gh-body.json"
}
body="$(comment BLOCKED_REASON='Possible data loss (see the plan), so it cannot be applied.')"
expect "pr-comment: a blocked reason is shown" "1" "$(grep -c 'Possible data loss (see the plan), so it cannot be applied.' <<< "$body")"
expect "pr-comment: ... instead of the policy text" "0" "$(grep -c 'The policy check failed' <<< "$body" || true)"
body="$(comment)"
expect "pr-comment: without one, OpenTofu's text stays" "1" "$(grep -c 'The policy check failed' <<< "$body")"

if [ "$failures" -gt 0 ]; then
  log_error "${failures} of ${cases} test(s) failed"
  exit 1
fi
log_success "All ${cases} SQL project script tests passed"
