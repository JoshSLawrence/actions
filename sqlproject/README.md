# SQL project

Build, plan and deploy an SDK-style SQL database project
([`Microsoft.Build.Sql`][sdk], as created by the VS Code SQL Database
Projects extension) from pull requests, with the plan and the result posted
on the PR. The project is built to a dacpac once; each database it deploys
to is planned with SqlPackage's `DeployReport` and `Script` against the live
database, approved by the environment's reviewers, and published exactly as
planned.

How to treat the project as the source of truth for a database, and what
that means for renames, data and deployment scripts, is in
[`source-of-truth.md`](source-of-truth.md).

[sdk]: https://learn.microsoft.com/sql/tools/sql-database-projects/concepts/sdk-style-projects

## Contents

- [Why](#why)
- [Quick start](#quick-start)
- [Concepts](#concepts)
- [How it works](#how-it-works)
- [Setup](#setup)
- [Sharing one mise config](#sharing-one-mise-config)
- [Reference](#reference)
- [Deploy modes](#deploy-modes)
- [Deployment scripts](#deployment-scripts)
- [Data loss](#data-loss)
- [Missing databases](#missing-databases)
- [SQL authentication](#sql-authentication)
- [Composite actions](#composite-actions)
- [Security notes](#security-notes)
- [Limitations](#limitations)

## Why

A database project is the schema in Git, but a deployment is usually a
person publishing from an IDE or a pipeline that publishes blind. These
workflows give a database the review that infrastructure code gets: the PR
shows what SqlPackage would change in each database (and the T-SQL it would
run), an approval gates the publish, and the publish does exactly what was
reviewed or nothing at all.

## Quick start

```yaml
name: Database

on:
  pull_request:
    branches: [main]
    paths: [database/core/**]
  workflow_dispatch:

permissions: {}

jobs:
  core:
    uses: JoshSLawrence/actions/.github/workflows/sqlproject.yaml@v0.5.0
    permissions:
      actions: read
      contents: read
      id-token: write
      pull-requests: write
    with:
      working-directory: database/core
      deployments: deployments/*.publish.xml
      apply-environment: "core-{deployment}"
```

The caller must grant the four permissions shown: a reusable workflow's jobs
can only narrow them. There is no `push` trigger: a PR's plans are applied
from the PR (before merge, under a required check), so the default branch
only holds what was applied. To apply after merge instead, set
`apply-from-pr: false` and add a `push` trigger for the default branch
(below). A complete caller, with the setup it needs, is in
[`examples/sqlproject.yaml`](../examples/sqlproject.yaml); one signing in
with SQL logins is in
[`examples/sqlproject-sql-auth.yaml`](../examples/sqlproject-sql-auth.yaml).

## Concepts

- **Project folder:** the folder with exactly one `*.sqlproj`. Its tools are
  pinned in its own `mise.toml`, or in one above it that several projects
  share ([Sharing one mise config](#sharing-one-mise-config)).
- **Deployment:** the project's dacpac with one publish profile, e.g.
  `deployments/dev.publish.xml`. The profile names the server and the
  database; the deployment is named after the file (`dev.publish.xml` is
  `dev`). `apply-environment`, `plan-environment` and `variables` take
  `{deployment}`.
- **Publish profile:** the standard SqlPackage `*.publish.xml`, the same
  file VS Code and Visual Studio use to publish. The workflow needs
  `TargetDatabaseName` and a `TargetConnectionString` with only the server
  (`Data Source=myserver.database.windows.net;Encrypt=True`), and refuses
  anything it owns or that could leak (see [Data loss](#data-loss) and
  [Security notes](#security-notes)). Two things trip people up:
  - the root element must carry the MSBuild namespace,
    `<Project ToolsVersion="Current"
    xmlns="http://schemas.microsoft.com/developer/msbuild/2003">`, as
    profiles made by the IDEs do: SqlPackage ignores a profile's properties
    and SQLCMD variables without it, so the workflow refuses such a profile;
  - SQLCMD variables for an environment go in the profile
    (`ItemGroup/SqlCmdVariable/Value`) or the `variables` input.
- **Environments:** `plan-environment` scopes the plan jobs' credentials
  (no reviewers); `apply-environment` is the approval gate (required
  reviewers). Every environment must exist before a run.
- **Modes:** `additive` (the default) never drops what is not in the
  project; `truth` makes the project the source of truth. See
  [Deploy modes](#deploy-modes).

## How it works

```text
sqlproject.yaml         build ───────┬─> deploy (per deployment) ──> result
                        deployments ─┘      │
                                            │
sqlproject-deploy.yaml                   plan ──> apply (after approval)
```

- **build** builds the dacpac once and uploads it, with a record of whether
  the pre- and post-deployment scripts changed. It needs no credentials, so
  PRs from forks run it too.
- **deployments** checks every input (all problems at once), resolves the
  profiles into a matrix, and checks the GitHub environments exist.
- **plan** (per deployment) asks SqlPackage for the report and the script
  against the live database, with the exact options the apply will use. A
  database that does not exist fails the plan, unless `create-database` is
  on ([Missing databases](#missing-databases)). The plan holds the dacpacs,
  the profile, the target, the report, the script and a summary, and is
  uploaded when there is something to apply; the summary is commented on
  the PR. Plans of fork and Dependabot PRs are skipped (no OIDC token).
- **apply** (per deployment) runs only when the plan has changes, so a plan
  with nothing to do asks for no approval. After the environment's approval
  it:
  1. refuses a stale plan: the PR moved on, or the project's files changed
     on the target branch since (every mise config it reads counts; a
     sibling deployment's profile does not), or the target branch was
     rewritten;
  2. checks the plan's SHA-256;
  3. plans again against the live database and refuses if the report is not
     the reviewed one, or the database was created or dropped since: someone
     changed it after the plan;
  4. publishes with the plan's own dacpac, profile and options.
- **result** rolls everything up into one check to require in branch
  protection: `<caller job> / Result`.

By default (`apply-from-pr: true`) a pull request run applies from the PR,
after approval, before merge. With `apply-from-pr: false` a pull request run
only plans, and the comment says the apply happens after merge: add a
`push` trigger for the default branch, whose run plans and applies. A push,
`workflow_dispatch` (or any other run) on the default branch plans and
applies after approval only if something changed; other branches only plan.
One publish runs at a time per database, from whichever workflow or PR.

## Setup

1. **Pin the project's tools** in its folder:

   ```bash
   mise use dotnet@10.0.401 dotnet:microsoft.sqlpackage@170.5.96 \
     yq@4.53.6 azure-cli@2.90.0 uv@0.12.19
   ```

   `dotnet` builds, SqlPackage (installed by mise as a dotnet tool) plans
   and publishes, `yq` reads profiles and reports, `azure-cli` (installed
   with `uv`) gets the Entra token. With `target-dacpac` or
   [SQL authentication](#sql-authentication) no `azure-cli` is used. Keep
   these names: mise matches tools by name, so `aqua:mikefarah/yq` isn't
   `yq`. With many projects, pin them once in a folder above:
   [Sharing one mise config](#sharing-one-mise-config).
2. **The database identity.** By default the workflow signs in with an
   Entra token, so the identity of `AZURE_CLIENT_ID` must be a user of each
   database, able to deploy: e.g. the server's Entra administrator. For an
   application, Azure SQL's administrator ID is its client (application) ID.
   For a server that can't use Entra ID (SQL Server on a VM or on premises),
   sign in with a SQL login instead: see
   [SQL authentication](#sql-authentication).
3. **Databases are created by your infrastructure code**, before the
   workflow plans them: a plan against a missing database fails, telling you
   so. Or turn on `create-database` to let the publish create them
   ([Missing databases](#missing-databases)).
4. **Runners that reach the databases.** Private endpoints need runners in
   the network: use `plan-runs-on` and `apply-runs-on` for a runner group
   that can reach the servers.
5. **Environments** with required reviewers, one per deployment with
   `apply-environment: "core-{deployment}"` (or one shared). The apply warns
   when its environment has no required reviewers.
6. **Azure OIDC** (unless SQL authentication). No secrets are needed: set
   the variables
   `AZURE_CLIENT_ID`, `AZURE_TENANT_ID` and `AZURE_SUBSCRIPTION_ID`
   (environment-scoped ones win in that environment's jobs), and add a
   federated credential for each subject the jobs present, as for
   [Data Factory](../datafactory/README.md#setup). `azure/login` needs a
   subscription ID; the token for the database does not.
7. **Branch protection:** require `<caller job> / Result`.
8. **Dependabot** runs get no OIDC token or secrets, so their plans are
   skipped and their `Result` reports that.

## Sharing one mise config

With many projects, pin the tools once, in a `mise.toml` in a folder above
them (since `v0.13.0`). There is nothing to set: the workflow reads mise
configs as mise does on your machine.

```text
mise.toml                the repository's own tools: node, terraform, ...
database/
├── mise.toml            the SQL projects' pins, once
├── Alpha/               no mise.toml
├── Beta/                no mise.toml
└── Gamma/
    ├── global.json      asks for SDK 10.0.403
    └── mise.toml        only what differs: dotnet = "10.0.403"
```

```yaml
on:
  pull_request:
    paths: [database/**, mise.toml] # the parents' mise configs too

jobs:
  database:
    strategy:
      fail-fast: false
      matrix:
        project: [Alpha, Beta, Gamma]
    uses: JoshSLawrence/actions/.github/workflows/sqlproject.yaml@v0.13.0
    permissions:
      actions: read
      contents: read
      id-token: write
      pull-requests: write
    with:
      working-directory: database/${{ matrix.project }}
      deployments: deployments/*.publish.xml
      apply-environment: "{deployment}"
```

**What is read:** the project folder's mise config, then that of each folder
above it, up to and including the repository root. They merge, and the
nearest wins tool by tool. Every
[name mise reads](https://mise.jdx.dev/configuration.html#mise-toml) counts,
not just `mise.toml`. Nothing above the repository root is read, nor the
runner's global config (your own machine's mise reads both).

**Which tools are installed:**

- From the project folder's own config: everything it pins. That's how a
  project asks for an extra tool, e.g. `node` for a build target.
- From the configs above it, or `mise-config`: only what the job needs, so a
  root `mise.toml` may pin as much as it likes. That is `dotnet` to build;
  `dotnet`, `dotnet:microsoft.sqlpackage` and `yq` to plan and publish, with
  `azure-cli` for Entra ID. A build target that runs any other tool doesn't
  find it, even if the root pins it.
- The runtime any of those needs, whichever config pins it:

  | Tool | Runtime |
  | --- | --- |
  | `cargo:…` | `rust` |
  | `dotnet:…` | `dotnet` |
  | `gem:…` | `ruby` |
  | `go:…` | `go` |
  | `npm:…` | `node` |
  | `pypi:…`, `pipx:…`, `azure-cli` | `uv` |

  If the project pins any other tool that needs a runtime, or one of these by
  a short name, pin the runtime in the project's own file too.

This list is the workflow's: a config's own `enable_tools` and
`disable_tools` settings don't change it, except that they can leave out a
pin from a version file, such as `.nvmrc`.

**Everything else in those files applies too:** `[env]`, `[vars]`,
`[settings]`, hooks and `min_version`, from the repository root down, for
every tool the jobs run. An `[env]` in the root's `mise.toml` reaches `dotnet
build` and SqlPackage. A parent's `[env]` that runs a tool pinned there won't
find it; `mise-config` is the way around that. A file mise can't read, or a
`min_version` newer than `mise-version`, fails the run.

**Changing one of those files** can change a plan, so it makes the pending
plans of every project that reads it stale, the project's own file included,
whatever `preflight-paths` says. So does adding or deleting one. Other files
they lead to aren't watched: a `mise.lock`, a file an `[env]` loads, a
`global.json` above the project. Pin exact versions, and add such files to
`preflight-paths`.

**If the caller decides which projects run,** it must watch the parents'
configs too: add them to the workflow's `paths`, and to any script or job
that picks the projects. The workflow can't do that for you, as it runs
after that choice.

**The deployment-scripts comparison** builds the base commit with the configs
in that commit, searched the same way. If they don't pin `dotnet`, the
scripts count as changed, with a warning.

### Naming the file: mise-config

`mise-config` names one file to read instead of the folders above:

```yaml
    with:
      working-directory: database/Alpha
      mise-config: .github/sql-tools.toml
```

Use it when the pins are somewhere mise doesn't look, or to keep the
repository root's `[env]` and settings out of the jobs.

- **What is read:** the project's own config, then that file. No search.
- **The path** is relative to the repository root. It must name a file in
  the repository: a missing file, a folder or a path that leads outside
  (through a symlink too) fails the run before any tool is installed.
- **On your machine** mise doesn't know about the input: it finds only a
  `mise.toml` (or another of its names) in a folder above the project.
- **Stale plans and path filters:** the same as above, for that file and the
  project's own.
- **The deployment-scripts comparison** uses the base commit's copy of the
  file. When the base has none yet, it searches as if `mise-config` weren't
  set.

### Upgrading from before v0.13.0

Until `v0.13.0` only the project folder's own config was read, and it had to
pin every tool. A project that does still gets exactly those versions,
because the nearest config wins. What can change for it, if the repository
has mise configs above the project:

- their `[env]`, `[vars]`, `[settings]`, hooks and `min_version` now apply,
  and one that mise can't read fails the run;
- a change to one makes pending plans stale;
- a tool missing from the project's config may now come from them, where it
  was an error before.

Whatever is above it, a change to the project's own config makes pending plans
stale even if `preflight-paths` leaves it out, its `enable_tools` and
`disable_tools` settings no longer have a say, and the deployment scripts
count as changed when the base commit pins no `dotnet` for the project (it was
built with any `dotnet` the runner had).

To keep the folders above out, point `mise-config` at the project's own
`mise.toml`.

### Which .NET SDK runs

The `dotnet` pin, shared or the project's own, installs an SDK but doesn't
select it. mise keeps every SDK in one folder, and without a `global.json`,
`dotnet` runs the highest one there. On a fresh runner that is usually the
pinned one. On a runner that keeps mise's data between jobs, on your machine,
or when the deployment-scripts comparison builds a base commit that pins a
lower SDK, a higher one can run instead. If a project needs an exact SDK,
give it a `global.json` with that version and `"rollForward": "disable"`.

**A project with a `global.json`** needs an SDK installed that satisfies it,
and mise ignores `global.json` by default. Either:

- pin that SDK in the project's own `mise.toml`, with only that tool (Gamma
  above);
- or let mise read every project's `global.json`, which then beats the
  shared pin (a project's `mise.toml` still beats both), by adding this to
  the shared file:

  ```toml
  [settings]
  idiomatic_version_file_enable_tools = ["dotnet"]
  ```

- or raise the shared pin: when the version `global.json` asks for isn't
  installed, `dotnet` by default accepts a later patch of the same feature
  band (10.0.404 for 10.0.402).

## Reference

Paths are relative to the repository root, except `deployments`,
`target-dacpac` and `preflight-paths` entries that name files in the project
folder (as noted), which are relative to the working directory. List inputs
accept spaces or newlines. `{deployment}` is replaced where noted.

<!-- markdownlint-disable MD013 -->

| Input | Default | Description |
| --- | --- | --- |
| `working-directory` | `.` | The project folder (exactly one `*.sqlproj`) |
| `stack-name` | working directory | Display name in PR comments and summaries |
| `deployments` | required | Publish profiles, one deployment each; globs match within the folder |
| `deploy-mode` | `additive` | `additive` or `truth` ([Deploy modes](#deploy-modes)) |
| `keep-object-types` | users, logins, roles, permissions, credentials, keys | `truth` only: object types never dropped, `;`- or newline-separated |
| `deployment-scripts` | `changed` | When pre/post-deployment scripts alone make a change: `changed` or `always` |
| `properties` | none | Deploy properties every deployment uses, one `Name=Value` per line, after the profile's |
| `variables` | none | SQLCMD variables, one `Name=Value` per line, after the profile's; `{deployment}` |
| `plan-environment` | none | Environment for plan jobs; `{deployment}` |
| `plan-retention-days` | `7` | Dacpac and plan artifact retention |
| `pr-comment` | `true` | Comment the plan and apply result on the PR |
| `target-dacpac` | none | Plan against this dacpac instead of the database: no Azure access; needs `apply: false` |
| `allow-data-loss` | `false` | Let a plan with possible data loss be applied |
| `create-database` | `false` | Let the publish create a database that doesn't exist ([Missing databases](#missing-databases)) |
| `apply` | `true` | Include the apply job (`false` = plan only) |
| `apply-from-pr` | `true` | Publish from the PR before merge; `false` = on the default branch only (add a `push` trigger) |
| `apply-environment` | none | Environment with required reviewers; `{deployment}`; required with `apply` |
| `preflight-paths` | working directory | What plans depend on; each profile and every mise config the project reads are added, the other profiles left out |
| `runs-on` | `ubuntu-latest` | Runner of every job without its own: a label, or JSON (below) |
| `build-runs-on` | `runs-on` | Runner of the build job |
| `plan-runs-on` | `runs-on` | Runner of each deployment's plan job; must reach the database |
| `apply-runs-on` | `runs-on` | Runner of each deployment's apply job; must reach the database |
| `timeout-minutes` | `30` | Timeout for each job |
| `max-parallel` | `4` | Most deployments at once |
| `mise-version` | `2026.9.12` | mise version |
| `mise-config` | none | A mise config to read instead of those above the project, under the project's own ([Sharing one mise config](#sharing-one-mise-config)) |
| `azure-client-id` | `vars.AZURE_CLIENT_ID` | Azure identity for OIDC |
| `apply-azure-client-id` | `azure-client-id` | Separate (write) identity for apply |
| `azure-tenant-id` | `vars.AZURE_TENANT_ID` | Azure tenant |
| `azure-subscription-id` | `vars.AZURE_SUBSCRIPTION_ID` | Azure subscription |
| `sql-user` | none | SQL login of plan and apply, with `sql-password`: [SQL authentication](#sql-authentication) instead of Entra ID |
| `apply-sql-user` | `sql-user` when neither `apply-sql-*` is set | Separate (write) SQL login for apply, with `apply-sql-password`; needs `sql-user` too |

| Secret | Description |
| --- | --- |
| `sql-password` | Password of `sql-user`; setting it or `sql-user` switches the call to SQL authentication |
| `apply-sql-password` | Password of `apply-sql-user` |

| Workflow | Output | Description |
| --- | --- | --- |
| `sqlproject.yaml` | `deployments` | JSON array of the deployment names |
| `sqlproject-deploy.yaml` | `has-changes`, `data-loss`, `applied` | Whether the plan had changes / possible data loss / was applied |

<!-- markdownlint-enable MD013 -->

With Entra ID there are no secrets. The default `keep-object-types` is
`Users;Logins;DatabaseRoles;ApplicationRoles;RoleMembership;ServerRoles;
ServerRoleMembership;Permissions;Credentials;DatabaseScopedCredentials;
MasterKeys` (written without the line breaks).

The build, plan and apply jobs run on `runs-on` unless given their own
runner. Each runner input takes a label, or JSON when it starts with `{` or
`[`: an array of labels (the runner needs all of them), or a runner group,
with or without labels:

```yaml
    with:
      plan-runs-on: '{"group": "private-network"}'
      apply-runs-on: '{"group": "private-network", "labels": ["linux-x64"]}'
```

`sqlproject-deploy.yaml` is the building block: plan and apply of one
deployment, taking a `dacpac-artifact` (sqlproject/build's output) and the
deployment's resolved `profile`. Called directly, its `preflight-paths` gets
only the mise configs the project reads added: if you set it, include the
profile.

## Deploy modes

- **`additive`** (the default) publishes with `DropObjectsNotInSource=False`:
  objects in the database that are not in the project stay, untouched. The
  plan lists them ("Kept: in the database, not in the project"), so drift
  and the effect of `truth` are visible without risk. It is SqlPackage's own
  default, and safe on the day you point the workflow at an existing
  database whose objects are not all in the project yet.
- **`truth`** publishes with `DropObjectsNotInSource=True` and
  `DoNotDropObjectTypes=<keep-object-types>`: everything not in the project
  is dropped after a reviewed plan, except the kept types. Table and column
  drops are possible data loss, so they are blocked unless `allow-data-loss`;
  views, procedures, functions, indexes and constraints drop without an
  alert, but are in the plan.

The `keep-object-types` default is what DBA tooling usually manages outside
a project. "Do not drop" never stops the project's own users, roles or
grants from deploying; it only keeps what others created. Add types (e.g.
`Indexes` if DBAs tune indexes), or set it empty to drop everything not in
the project.

`DropObjectsNotInSource`, `DoNotDropObjectTypes` and
`BlockOnPossibleDataLoss` belong to the inputs: a profile or `properties`
that sets them is refused, so there is one switch, visible in the calling
workflow.

## Deployment scripts

Pre- and post-deployment scripts run on every publish, but a deployment
report never shows them. So a plan is a change when the schema changes, or
when the project has deployment scripts that count as changed:

<!-- markdownlint-disable MD013 -->

| Run | `deployment-scripts: changed` compares them with | Why |
| --- | --- | --- |
| Pull request | A build of the PR's base commit | PRs apply before merge under a required check (or, with `apply-from-pr: false`, the base was applied after its merge), so the base is what is deployed |
| Push, with `apply-from-pr: false` | A build of the commit before the push | Each push applies after merge, so the previous commit is what is deployed |
| Dispatch (and anything else) | Nothing: they count | A manual run is a request to deploy |

<!-- markdownlint-enable MD013 -->

`deployment-scripts: always` makes every plan of a project with scripts a
change (and every PR ask for approval), for projects whose scripts must run
on every deployment. The plan comment shows the scripts, collapsed, and why
they count. Scripts must be idempotent either way: they also run with every
schema change.

## Data loss

A `DataIssue` alert in the report (a dropped table or column, a narrowed
type, a new `NOT NULL` column without a default) blocks the plan: the plan
step fails after writing its summary, the PR comment says "Apply: blocked"
with the reason, nothing is uploaded and the call's `Result` fails. With
`allow-data-loss: true` the plan passes, says "possible data loss, allowed
by allow-data-loss", and both the plan and the publish use
`BlockOnPossibleDataLoss=False` (otherwise SqlPackage's own row check would
abort the publish). The environment's approval still gates every apply. A
caller can wire the input to a PR label, e.g.
`allow-data-loss: ${{ contains(github.event.pull_request.labels.*.name,
'sql-allow-data-loss') }}`; changing the label re-runs the plans.

`CreateNewDatabase=True` in a profile is refused outright: it drops and
recreates the database.

## Missing databases

By default a database must exist before the workflow plans it, created by
your infrastructure code (on Azure SQL, that is where its SKU, backups and
networking belong): a plan against a missing database fails and says so.

With `create-database: true` the plan of a missing database passes instead.
It counts as a change, its headline says "create the database", and its
deployment script shows the `CREATE DATABASE` statement; the publish creates
the database, then deploys the project into it. The apply checks that the
database still doesn't exist (and, for every plan, that a database that
existed still does) and refuses otherwise, so a database is only ever
created by a plan that said so.

- The database is created with the profile's database options, e.g.
  `DatabaseEdition`, `DatabaseServiceObjective` and `DatabaseMaximumSize` on
  Azure SQL, or else the server's defaults.
- The identity must be allowed to create databases: on Azure SQL, the
  server's administrator or a member of `dbmanager` in `master`; on SQL
  Server, a login with `CREATE ANY DATABASE` (e.g. `dbcreator`).
- With a separate apply identity (`apply-azure-client-id` or
  `apply-sql-user`), the plan
  identity must still be able to connect to `master` (to see that the
  database is missing), and, once the apply identity has created the
  database, become a user of it before the next plan: only the creator is
  `dbo`. Using the server's Entra administrator for both avoids this.
- This is not `CreateNewDatabase`, which drops and recreates an existing
  database on every publish and stays refused.

## SQL authentication

For servers that can't use Entra ID, such as SQL Server on a VM or on
premises, the workflow signs in with a SQL login: set `sql-user` and pass
the `sql-password` secret. There is then no Azure sign-in, and `azure-cli`
needn't be pinned. `apply-sql-user` and `apply-sql-password` give the apply
job its own login, so the plan's login needn't be able to change anything:
when either is set, the apply needs both and never falls back to
`sql-user`. The plan checks this before anyone approves the apply, and it
refuses an apply login without `sql-user` and `sql-password`: a plan with
Entra ID and an apply with a SQL login isn't supported.

One login serves every deployment of a call, and a caller's
`${{ secrets.X }}` resolves at repository or organization level, since a
reusable workflow can't read the secrets of the environment it runs in. For
a login per environment, make one call per deployment with `deployments`
and its own secrets:

```yaml
jobs:
  dev:
    uses: JoshSLawrence/actions/.github/workflows/sqlproject.yaml@v0.12.0
    permissions:
      actions: read
      contents: read
      id-token: write # requested by the workflow; unused with SQL logins
      pull-requests: write
    with:
      working-directory: database/core
      deployments: deployments/dev.publish.xml
      apply-environment: dev
      sql-user: ${{ vars.DEV_SQL_PLAN_USER }}
      apply-sql-user: ${{ vars.DEV_SQL_DEPLOY_USER }}
    secrets:
      sql-password: ${{ secrets.DEV_SQL_PLAN_PASSWORD }}
      apply-sql-password: ${{ secrets.DEV_SQL_DEPLOY_PASSWORD }}
  # prod: the same, with deployments/prod.publish.xml and the PROD_ names
```

- **Certificates are validated** unless the profile says otherwise. For a
  server with a self-signed certificate, add `TrustServerCertificate=True`
  to the profile's `TargetConnectionString`, e.g.
  `Data Source=sqlvm-dev.contoso.internal;Encrypt=True;TrustServerCertificate=True`.
  It is per deployment and reviewed like the rest of the profile; prefer a
  certificate the runner trusts.
- **The password is a repository (or organization) secret,** so any
  workflow in the caller's repository can read it, not only the jobs the
  environment's reviewers approve. Entra ID doesn't have this gap (a
  federated credential can be limited to `environment:prod`): prefer it
  wherever the server supports it, and give the plan its own login that
  can't change anything.
- **The password** may not contain a double quote or a line break, which
  can't be passed to SqlPackage safely. It reaches only the plan and
  apply steps, where the scripts take it out of the environment of every
  process they start; it is masked, written only into the mode-600
  response file, and scrubbed from SqlPackage's output, like the token.
- **The login's name** (not its password) is in error messages, so a
  failed plan's PR comment can show it.
- **Credentials stay out of profiles**: a profile with a user or password is
  still refused.
- **Callers still grant `id-token: write`**: the plan and apply jobs request
  it for Entra ID, and a reusable workflow's permissions can't depend on an
  input. With SQL authentication it is never used.

## Composite actions

The workflows are made of these; use them directly for a different job
layout. Each action's inputs are documented in its `action.yaml`. Run
[`shared/setup`](../shared/setup/action.yaml) first in every job that runs a
tool (it installs the project's mise tools), with `search-parents: true`:
the `sqlproject/*` actions read the mise configs above the project, so it
must too. With `mise-config`, pass the same one to it and to every
`sqlproject/*` action.

<!-- markdownlint-disable MD013 -->

| Action | Does |
| --- | --- |
| [`sqlproject/build`](build/action.yaml) | Build the dacpac, offline, and compare the deployment scripts with the base commit's |
| [`sqlproject/deployments`](deployments/action.yaml) | Check the inputs and resolve the profiles into a matrix; check the environments exist |
| [`sqlproject/plan`](plan/action.yaml) | DeployReport and Script against the database, the kept list, the summary |
| [`sqlproject/apply`](apply/action.yaml) | Environment check, stale-plan preflight, digest check, live re-check, then Publish |
| [`shared/pr-comment`](../shared/pr-comment/action.yaml) | Create or update the PR comment for one deployment |
| [`shared/result`](../shared/result/action.yaml) | Roll a workflow's jobs up into one check |

<!-- markdownlint-enable MD013 -->

The logic is in [`scripts/`](scripts/) and the shared library,
[`../shared/scripts/`](../shared/scripts/). Every script runs locally too,
e.g. an offline plan against a baseline dacpac, from the repository root:

```bash
WORKING_DIR=tests/fixtures/sqlproject/basic sqlproject/scripts/build.sh
WORKING_DIR=tests/fixtures/sqlproject/basic \
  DACPAC_DIR=$TMPDIR/sqlproject-dacpac \
  PROFILE=deployments/dev.publish.xml TARGET_DACPAC=ci/baseline.dacpac \
  sqlproject/scripts/plan.sh
```

For a database in a local container, set `SQL_USER` and `SQL_PASSWORD`,
with `TrustServerCertificate=True` in the profile for the container's
self-signed certificate, as the repository's engine test does.

## Security notes

- **OIDC by default,** no client secrets. The token comes from
  `az account get-access-token` per SqlPackage call, is masked, and is
  written only into a mode-600 response file in a private temp directory,
  deleted on exit. It is never on a command line, in the environment of
  other steps, in an output, an artifact or a summary, and it is scrubbed
  from SqlPackage's output (which echoes malformed arguments).
- **SQL authentication** passes the password the same way, only to the
  plan and publish steps; see [SQL authentication](#sql-authentication) for
  why it is weaker than OIDC.
- **The plan artifact** holds the dacpacs (schema and deployment scripts),
  the committed profile, server and database names, the reports and the
  script. Profiles with credentials are refused. SQLCMD variables are in the
  script and the PR comment: not for secrets. Artifacts of a public
  repository can be downloaded by any signed-in user.
- **Least privilege:** the build has `contents: read` only; plan and apply
  are the only jobs with `id-token: write`, and the only ones given SQL
  passwords.
- **No caches:** NuGet packages are not cached, so nothing restored into an
  apply job can have been poisoned by another run.
- **A mise config is code:** its `[env]` templates and hooks can run in every
  job, the plan and apply with their credentials included. The ones read are
  the project's and those above it up to the repository root (or the one
  `mise-config` names), so protect them like the workflow (e.g. with
  `CODEOWNERS`).
- **The base-commit build** runs the target branch's own code, never a
  fork's.
- **Destructive operations** are explicit: databases are created only with
  `create-database`, `CreateNewDatabase` is refused, additive mode drops
  nothing, and in truth mode drops are in the plan, table and column drops
  are blocked as data loss, and security objects are kept by default.

## Limitations

- One SQL project per folder.
- Databases must exist (create them with your infrastructure code first),
  unless `create-database` is on.
- No secret SQLCMD variables.
- An Entra token lasts about an hour and SqlPackage cannot refresh it, so a
  publish longer than that may fail when it reconnects.
- No drift workflow yet: every PR plan shows drift in additive mode's "Kept"
  list, and the apply refuses if the database changed after the plan.
- One SQL login (and apply login) per call: make a call per deployment for
  more.
- The deployment-scripts comparison assumes PRs apply before they merge
  under a required check.
- SqlPackage ignores a profile's properties without the MSBuild namespace on
  its root element; such profiles are refused.
