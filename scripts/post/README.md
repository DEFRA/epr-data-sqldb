# Release post-deployment scripts

One file per release, named after the release (e.g. `17_16.sql`). This folder is the
history of post-deployment scripts; files are never compiled as schema objects.

## How a script gets deployed

1. Add `scripts/post/<release>.sql` here through a normal PR to `main`.
2. Run the **epr-data-sqldb-build** pipeline (defined in the epr-data-pipelines repo;
   it always builds this repo's `main`) with `postDeployScript = <release>.sql`.
   The build copies that file over `scripts/script.postdeployment.sql` (on the build
   agent only) and compiles it into the dacpac. The run is tagged `post-<release>.sql`.
3. Deploy that build with the **epr-data-sqldb-release** pipeline. The script runs
   automatically after the schema deployment in every environment the dacpac goes to.

Builds run with `postDeployScript` left blank contain no post-deployment script.

## Rolling back a release script

1. Add `scripts/post/<release>_rollback.sql` **in the same PR** as `<release>.sql`.
   It must undo the release script and follow the same rules (below).
2. When the build runs with `postDeployScript = <release>.sql`, it also packages
   `<release>_rollback.sql` alongside the dacpac (not compiled into it). The run is
   tagged `rollback-<release>_rollback.sql`. If there is no rollback script, the build
   warns that the release can't be rolled back from the pipeline.
3. To roll back, start a **new** run of **epr-data-sqldb-release**, pick the **same build**
   under *Resources*, set **Action** to `Roll back post-deployment script only`, and run
   the affected environment stages. Each stage skips the dacpac deploy and runs only the
   rollback script - **the schema is not changed**. Environment approvals still apply.

Don't pass a `_rollback.sql` file as `postDeployScript`; the build rejects it.

## Rules for scripts

- **Make them safe to re-run.** The script runs on every deployment of that dacpac,
  including re-deployments and re-running a release stage. Guard statements, e.g.
  `IF OBJECT_ID('dbo.MyTable', 'U') IS NOT NULL DROP TABLE dbo.MyTable;`.
- **One script per build.** If an environment skips a release, that release's script
  will not run there unless a later script also covers it.
- **Environment-specific logic** must be guarded inside the script, e.g.
  `IF DB_NAME() IN ('preepdsp1401', 'preepdsp2401') BEGIN ... END`.
- **Scripts run on the Synapse dedicated SQL pool**, so only T-SQL supported there
  works - e.g. no `@@ROWCOUNT`. Test unfamiliar statements against TST first.
- **Report progress with `PRINT`.** SqlPackage doesn't show result sets or
  "(n rows affected)" in the deployment log, but it does show `PRINT` messages.
- `GO` batch separators are allowed.
- Do not edit `scripts/script.postdeployment.sql`; it is a placeholder.
