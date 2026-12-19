# Design: SQL database projects

- **Status:** approved (revision 6: mise configs are searched as mise does), 2026-12-18
- **Ships as:** `v0.5.0`

## Summary

A reusable workflow family, `sqlproject.yaml` (build once, resolve
deployments) calling `sqlproject-deploy.yaml` (plan, apply one deployment),
builds, plans and publishes SDK-style SQL database projects
(`Microsoft.Build.Sql`) from pull requests, the way the OpenTofu and Data
Factory workflows deploy theirs. The shape is that of Data Factory and
Synapse: a folder, one deployment per file, a plan reviewed on the PR, an
approval-gated apply of exactly that plan.

```text
sqlproject.yaml         build ───────┬─> deploy (per deployment) ──> result
                        deployments ─┘      │
                                            │
sqlproject-deploy.yaml                   plan ──> apply (after approval)
```

User documentation is in [`sqlproject/README.md`](../../sqlproject/README.md)
and [`sqlproject/source-of-truth.md`](../../sqlproject/source-of-truth.md);
this document records the decisions and why.

## Decisions

<!-- markdownlint-disable MD013 -->

| Topic | Decision |
| --- | --- |
| Deployment unit | The project's dacpac x one publish profile (`deployments/<env>.publish.xml`). The profile names the server and database; the deployment name is the file name. |
| Plan | SqlPackage `DeployReport` and `Script` against the live database, with the exact deploy options of the apply. The plan artifact is the dacpacs, the profile, the target and the report. |
| Apply | After environment approval: stale-plan preflight (shared), digest check, a fresh live `DeployReport` that must equal the planned one, then `Publish` of the planned dacpac. |
| Deploy mode | Input `deploy-mode`: `additive` (default; nothing outside the project is dropped, and the plan lists what is kept) or `truth` (drops what is not in the project, except `keep-object-types`). |
| Deployment scripts | Pre/post-deployment scripts do not show in a report. Input `deployment-scripts`: `changed` (default; compared with what is deployed) or `always`. |
| Possible data loss | `DataIssue` alerts block the plan unless `allow-data-loss` is on; then Publish uses `BlockOnPossibleDataLoss=False`. |
| Missing database | Fails the plan unless `create-database` is on (default off); then the plan says it creates the database, and Publish does. |
| Auth | `azure/login` (OIDC), then `az account get-access-token --resource https://database.windows.net/`, passed as `/AccessToken` inside a mode-600 response file, never on a command line. Or SQL authentication (added in `v0.12.0`): the `sql-user` input and `sql-password` secret, with an `apply-sql-user` / `apply-sql-password` pair for the apply, passed the same way. |
| Tools | Pinned in the project folder's `mise.toml`, or in one above it up to the repository root (since `v0.13.0`), the nearest winning: `dotnet`, `"dotnet:microsoft.sqlpackage"` (mise's dotnet backend), `yq`, plus `azure-cli` and `uv` for online plans. `mise-config` names one file to read instead of those above. Of the tools pinned outside the project folder, a job installs only what it needs. |
| Triggers | `pull_request` and `workflow_dispatch`; `push` to the default branch only with `apply-from-pr: false`. |
| Drift detection | Deferred. Every PR plan already shows drift (the kept list), and the apply refuses if the database changed after the plan. |

<!-- markdownlint-enable MD013 -->

## Why additive is the generic default

It is SqlPackage's own default. It is safe on the day a consumer points the
workflow at an existing database whose objects are not all in the project
yet (the usual adoption path). Destruction is an explicit opt-in. And the
plan's "kept" list shows exactly what `truth` mode would drop, so switching
later is an informed, reviewed one-line change.

## Plan and apply semantics

- **Exactly the reviewed plan.** The digest covers the dacpacs (schema and
  deployment scripts), the profile, the planned report, the deployment
  scripts comparison and the target. The apply builds its SqlPackage
  arguments only from the plan directory, so plan and apply cannot differ.
- **Stale plans.** The shared preflight: the PR is still open at the planned
  head, and none of `preflight-paths` changed on the target branch since the
  plan. A deployment's paths leave out the other profiles of the project (a
  sibling deployment's profile changing does not make this plan stale, as
  OpenTofu leaves out sibling var files) and always include its own, and the
  shared mise config. The
  live re-check: the database still yields the same report. This is
  SqlPackage's equivalent of OpenTofu's stale saved plan.
- **No changes, no approval.** `has-changes` false skips the apply job.
- **A missing database fails the plan, unless `create-database`.** A report
  does not show it (it lists only the object creates), but the generated
  script contains `CREATE DATABASE [$(DatabaseName)]`. Publish would create
  it, on Azure SQL with the profile's options or a default SKU, outside the
  infrastructure code, so by default the plan refuses. Not every target is
  Azure SQL with infrastructure code owning its databases, so
  `create-database: true` (added in `v0.11.0`) lets the plan pass: it records
  `creates_database` in `target.json` (so in the digest), counts it as a
  change and says so. The apply runs `Script` again and refuses if the
  database's existence differs from the plan's, in either direction: an
  empty database and a missing one give the same report, so the report
  check alone would let a database be created that no plan showed. Two
  limits remain: a database dropped between that check and `Publish` is
  still created (no SqlPackage option forbids it, and the report check has
  the same window); and the detection is the script's
  `CREATE DATABASE [$(DatabaseName)]` line, proven on SQL Server (the engine
  test) but not yet against Azure SQL's script.
- **When it applies.** A pull request run plans, then applies from the PR
  after approval (`apply: false`: plan only). Any other run on the default
  branch plans and applies after approval only if something changed; other
  branches only plan. `apply-from-pr: false` (as for OpenTofu, Data Factory
  and Synapse) makes a pull request run plan only and leaves the apply to a
  push trigger on the default branch, after merge. Applying from the PR
  stays the default: under a required check, the default branch only holds
  what was applied, so there is no push run to plan again for nothing.
- **Token lifetime.** Entra tokens last about an hour and SqlClient cannot
  refresh an `/AccessToken`; a publish that runs longer may fail on
  reconnect. A later version can switch to SqlClient's
  `Active Directory Default`, which refreshes, if it happens. SQL logins
  have no such limit.

## SQL authentication

Added in `v0.12.0`, for servers that can't use Entra ID (SQL Server on a VM
or on premises).

- **Inputs, like OpenTofu's credentials:** `sql-user` and the `sql-password`
  secret; setting either switches the call to SQL authentication (no
  `azure/login`, no `azure-cli`), and the scripts refuse one without the
  other. `apply-sql-user` and `apply-sql-password` override them for the
  apply as a pair, as `apply-azure-client-id` does, so the plan's login
  needn't be able to change anything. The apply job's expressions test which
  pair is in use one by one, so an empty half of the apply pair stays empty
  and is refused instead of falling back to the call's. The plan job also
  gets which half of the apply pair is set (never its password), so half a
  pair, or an apply login without the call's, fails before approval rather
  than after. Entra ID for the plan with a SQL login for the apply is
  refused: nobody asked for it, and allowing it later isn't breaking.
- **The password stays out of child processes.** The action gives it to
  the script's environment; the scripts un-export it at once, so only
  `sql_run` (in the same shell) reads it into the response file, and
  `mise`, `yq` and SqlPackage never see it in theirs.
- **One login per call.** A reusable workflow can't read the secrets of the
  environment its job runs in (see the OpenTofu design's constraints), so
  the caller passes repository or organization secrets, and every
  deployment of a call shares them. A login per deployment is a call per
  deployment (`deployments`); a per-deployment secret format of our own was
  not worth its write-only, unreviewable lines.
- **The trade-off:** a repository secret is readable by any workflow of the
  caller's repository, where a federated credential can be limited to one
  environment. The README says so and recommends Entra ID wherever it works.
- **Certificate trust is the profile's.** SqlPackage keeps a profile's
  `TrustServerCertificate=True` even with `/TargetServerName` on the command
  line (checked with SqlPackage 170.5.96 against SQL Server 2022: refused
  without it, connected with it). So it is per deployment, reviewed in the
  profile and covered by the plan's digest, and no input is needed. The
  workflow never trusts a certificate itself; the local `SQL_AUTH=sql` mode
  used to, and no longer does.
- **`id-token: write` stays requested:** a reusable workflow's job
  permissions can't depend on an input, so callers grant it either way.

## A shared mise config

Added in `v0.13.0`: dozens of projects in one repository meant dozens of
equal `mise.toml` files, and a version bump was an edit to each.

- **The default is mise's own search,** from the project folder up to the
  repository root, the nearest winning. Only the ceiling moved
  (`MISE_CEILING_PATHS`, now the repository root's parent): the search itself
  is mise's.
- **Why not opt-in only.** Revision 5 read the project's own config and
  nothing else, unless `mise-config` named a file. It ruled the search out
  because a forgotten file would fall back to the root's developer tools in
  jobs that hold database credentials, because it changed the default, and
  because callers that pick projects would have to watch more files. The
  owner reversed that before release: mise's
  [CI guide](https://mise.jdx.dev/continuous-integration.html) says to use
  the same `mise.toml` in CI and in development, and its docs show a parent
  folder's config shared by the projects below it, so a workflow that ignores
  it surprises people who know mise. Each objection got an answer instead:
  - the root's developer tools: a job never installs or runs them (next
    point), and a tool it needs that nothing pins still fails;
  - the default: a project that pins its own tools keeps those versions. What
    can change is listed in the
    [README](../../sqlproject/README.md#upgrading-from-before-v0130);
  - callers that pick projects must watch the parents' configs: documented.
- **Only the tools a job needs,** from outside the project folder: a big
  repository's root may pin dozens. `scope_mise_to_job` sets
  `MISE_ENABLE_TOOLS` to the job's tools, plus all the project's own configs
  pin, plus the runtime those need by their prefix (`uv`, `dotnet`, `node` and
  so on). mise then ignores every other tool, and the environment beats any
  config's `[settings]`. `mise install <tool>` alone isn't enough: `mise exec`
  installs whatever configured tool is missing. So each script names its
  tools, the same as its job's `required-tools` (a test compares them).
- **`mise-config` replaces the search** with one named file, relative to the
  repository root, for pins that mise wouldn't find, or to leave the root's
  config out. The project's own config still wins tool by tool.
- **How `mise-config` works:** the file goes into mise's global-config slot,
  which otherwise points at a path that doesn't exist. The ceiling stays at
  the project's parent, so nothing else is read. The global config root is
  set to the file's folder, so `{{config_root}}` and relative paths in its
  `[env]` mean what they mean locally, not the home directory.
- **Checked by us.** mise ignores a missing global config without a word, so
  the scripts check the path themselves: a file, inside the repository, also
  after following symlinks. The tools a job needs are checked against the
  merged result, so a missing pin still fails, naming the files read.
- **The whole repository is trusted** with the search: mise refuses a config
  with an `[env]` or a template that isn't. Only the project's folder and the
  folders above it are read, and they can already change the workflow.
- **They make plans stale,** whatever `preflight-paths` says: another SDK can
  build another dacpac, and another SqlPackage can plan differently. The
  apply's stale-plan check adds every name mise reads, in the project's
  folder and each one above it (with `mise-config`, that file and the
  project's folder), whether the file exists or not: one added since the plan
  counts. It's there, not in `deployments.sh`, so that callers of
  `sqlproject-deploy.yaml` or `sqlproject/apply` alone get it too.
- **The base-commit build** does the same search inside the base's checkout,
  or uses the base's own copy of `mise-config` (the search when it has none),
  and never the pull request's files. If they don't pin `dotnet`, the scripts
  count as changed.
- **A `dotnet` pin installs an SDK; it doesn't select it.** mise keeps every
  SDK in one folder, and without a `global.json` `dotnet` runs the highest
  one there. So a pinned SDK may not be the one that runs on a runner that
  keeps mise's data, or in the base-commit build when the pull request's is
  higher. That was so with a pin per project, and still is: an exact SDK
  needs a `global.json`.
- **SQL projects only, for now.** OpenTofu, Data Factory and Synapse still
  read only the module's own config. The shared scripts already support the
  rest: an area switches when its scripts name their tools
  (`cd_working_dir_for_tools`), its `shared/setup` steps set `search-parents`
  and its stale-plan check gets `SEARCH_PARENTS`. No default versions ship
  with the workflow: callers keep owning their pins.

## Deployment scripts

A report never shows pre- and post-deployment scripts: two dacpacs with the
same schema and a different post-deployment `MERGE` give a report with no
operations while the script still contains the `MERGE`. A plan that decided
"changes" from the report alone would never publish a change made only to
the scripts, so:

- `has-changes` is true when the schema changes, or when the dacpac has
  deployment scripts and they count as changed;
- `deployment-scripts: changed` compares them with **what is deployed**,
  which the model makes knowable: on a pull request, a build of the PR's
  base commit (PRs apply before merge under a required check; with
  `apply-from-pr: false` the base was applied after its own merge); on a
  push with `apply-from-pr: false`, a build of the commit before the push
  (each push applies); on a dispatch, nothing, so they count (a manual run
  is a request to deploy);
- `always` makes every plan of a project with scripts a change.

The comparison builds the base commit with the target branch's own code in
a throwaway `git worktree`, never a fork's. Scripts must be idempotent
either way: they also run with every schema change.

## Data loss and owned properties

- The source of truth is `DataIssue` alerts in the report. The alert
  appears whatever `BlockOnPossibleDataLoss` is and whether or not the
  table has rows; with the default (`True`), Publish additionally fails when
  rows are detected.
- Off by default: the plan step fails after writing its summary and
  outputs, the PR comment says "Apply: blocked" with the reason (the
  `blocked-reason` input of `shared/pr-comment`), nothing is uploaded, and
  the call's `Result` fails.
- `allow-data-loss: true`: the plan passes, says so, and both the plan and
  Publish use `BlockOnPossibleDataLoss=False`.
- The inputs own `BlockOnPossibleDataLoss`, `DropObjectsNotInSource` and
  `DoNotDropObjectTypes`: profiles and `properties` cannot set them, so
  there is one switch per call, visible in the calling workflow.
  `CreateNewDatabase=True` is refused outright: it drops and recreates an
  existing database, which `create-database` never does.

## SqlPackage and secrets

- SqlPackage reads arguments from a response file (`sqlpackage @file`), one
  per line. A value with spaces must be quoted, and unquoted, SqlPackage
  **echoes a malformed argument, a password included**. So every line is
  written double-quoted, values with a double quote or a line break are
  refused, and the output is scrubbed of the secret anyway.
- A command line beats the profile, so the server and database are read
  from the profile and passed explicitly with `/AccessToken`.
- `/UniversalAuthentication` is interactive and unusable in CI.
- A SQL login's password goes into the same response file as
  `/TargetPassword`. One with a double quote or a line break is refused
  without being printed, since the line couldn't be quoted safely.
- No caches: a NuGet cache restored into apply jobs would be a poisoning
  risk.

## Findings that shaped the implementation

Found while testing against a real SQL Server and recorded here because
they are easy to get wrong:

- **A publish profile needs the MSBuild namespace.** SqlPackage ignores the
  properties and SQLCMD variables of a profile whose `<Project>` has no
  `xmlns="http://schemas.microsoft.com/developer/msbuild/2003"` (IDE-made
  profiles have it). The workflow refuses such a profile, since it would
  silently deploy with the wrong options.
- **SqlPackage connects to a profile's `TargetConnectionString` even with
  `/TargetFile`,** and hangs on a server that does not exist. An offline
  plan (never applied) therefore uses a copy of the profile without it.
- **A refactorlog needs the `dac/Serialization/2012/02` namespace,** or the
  build succeeds and the dacpac silently carries no operations, so a rename
  plans as a drop and a create.
- **The dacpac name is the project's `SqlTargetName`** (`dotnet msbuild
  -getProperty:SqlTargetName`), which the build checks before keeping
  anything.

## Tests

- `tests/sqlproject/scripts-test.sh` (pre-commit and CI Lint): offline, with
  stubs for mise, dotnet, sqlpackage, az and gh, canned reports and scripts
  in `tests/sqlproject/fixtures/`, and throwaway Git repositories for the
  deployment-scripts comparison. The real mise says which configs and pins it
  reads, with the search and with `mise-config`; nothing is installed.
- `tests/sqlproject/engine-test.sh` (CI job "SQL project engine"): the real
  scripts against a SQL Server container, with SQL authentication as the
  workflow passes it, and the container's self-signed certificate trusted
  by the profile.
- CI end-to-end calls: "E2E sqlproject" (additive) and "E2E sqlproject
  truth", planning the fixture offline against `ci/baseline.dacpac`
  (`tests/sqlproject/make-baseline.sh` rebuilds it). "E2E sqlproject shared
  config" and "E2E sqlproject parent config" do the same for a project
  without a `mise.toml`, with `mise-config` and with the search; its parent's
  config also pins a tool that can't be installed, which fails any job that
  tries.
- Not feasible without Azure: OIDC sign-in, the token, private endpoints.

## Alternatives not taken

- **Publishing from the IDE or a blind pipeline step:** no review of what
  changes, no stale-plan protection.
- **Comparing the dacpac only (a model diff):** says nothing about the live
  database, so drift and out-of-band changes would be invisible.
- **Apply-after-merge as the default:** with a required check that
  applies from the PR, a push run would plan again for nothing. It is
  available as `apply-from-pr: false`, for teams that would rather merge
  first, as in the other areas.
