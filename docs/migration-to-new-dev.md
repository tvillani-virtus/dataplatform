# Migrating a project from the old to the new dev Databricks workspace

Handover brief for whoever (person or AI assistant) migrates a project's code,
data and pipelines into the rebuilt dev environment. Written 7 December 2026.

> **Status: the dev cutover is done (7 December 2026) and the old dev was deleted (8 December 2026).** The london14poc /
> Stockley Park RMU project was migrated and cut over between 22:09 and 22:55
> UTC (section 10). Straight afterwards the old `_old` catalogs, external
> locations and storage credential were **dropped**, so:
> - there is **no rollback** (`cutover-rename.ps1 -Rollback` refuses);
> - the old catalogs are **gone as a copy source**: section 3 no longer works for
>   any other project. Anything still needed from the old dev has to come from
>   the old workspace itself (its own catalog `muks_dbw_vrtdp_dev_central_001`,
>   workspace files, job definitions) before the old dev is deleted. Ask Tommaso.
>
> Sections 1-9 are kept as written for the record and as the pattern for any
> future rebuild; section 10 records what actually happened and what was learned.

The infrastructure is owned by the `virtus-data-platform` repository and changed
only through it. Your job is the project: notebooks, jobs, pipelines, tables,
dashboards, Genie spaces. **If something below doesn't fit what you need, stop
and ask Tommaso; don't work around it.**

## 1. The two environments side by side

| | Old dev (keep running until cutover) | New dev (migrate into) |
|---|---|---|
| Workspace URL | `https://adb-7405605808996756.16.azuredatabricks.net` | `https://adb-7405614369106985.5.azuredatabricks.net` |
| Workspace ID | `7405605808996756` | `7405614369106985` |
| Zerobus endpoint | `7405605808996756.zerobus.uksouth.azuredatabricks.net` | `7405614369106985.zerobus.uksouth.azuredatabricks.net` |
| Azure resource group | `muks-vrtdp-dev-central-001` | `rg-central-dev-uksouth` |
| Data lake (ADLS Gen2) | `muksstvrtdpdevlake001` | `stdatalakedevuksouth` |
| Zerobus landing storage | (none: Zerobus wrote into the lake) | `stlandingdevuksouth` |
| Key Vault | `muks-kv-vrtdp-dev-001` | `kv-central-dev-uksouth` (all 24 secrets copied, same names) |
| Secret scope | `dbk_secret_scope` (backed by the old Key Vault) | `dbk_secret_scope` (same name, backed by the new Key Vault), see section 7 |
| Classic compute outbound IP (NAT) | `172.167.86.150` | `40.120.51.7` |
| Serverless network config (NCC) | `muks-ncc-vrtdp-dev-001` | `ncc-central-dev-uksouth` (private endpoints to the lake and the landing storage) |
| Enhanced Security and Compliance | off | **on**: compliance security profile (no standard), enhanced security monitoring, automatic cluster update |

Both workspaces are in UK South, Premium, VNet-injected, no public IPs on
clusters, and attached to the **same Unity Catalog metastore**
(`metastore_azure_uksouth`).

## 2. Unity Catalog: old and new names

Catalog names are unique across the shared metastore, so until cutover the new
objects carry a `_new` suffix. **At cutover (section 5) the old objects are
renamed to `_old` and the new ones lose `_new`**, so the new environment ends
up with the plain names.

| Object | Old dev now | New dev now | After cutover: old | After cutover: new |
|---|---|---|---|---|
| Storage credential | `sc_lakehouse_dev` | `sc_lakehouse_dev_new` | `sc_lakehouse_dev_old` | `sc_lakehouse_dev` |
| External location (lakehouse) | `el_lakehouse_dev` → `abfss://lakehouse@muksstvrtdpdevlake001…` | `el_lakehouse_dev_new` → `abfss://lakehouse@stdatalakedevuksouth.dfs.core.windows.net/` | `el_lakehouse_dev_old` | `el_lakehouse_dev` |
| Lakehouse catalog | `virtus_lakehouse_dev` | `virtus_lakehouse_dev_new` | `virtus_lakehouse_dev_old` | `virtus_lakehouse_dev` |
| External location (AI) | `el_ai_dev` | `el_ai_dev_new` → `abfss://ai-service@stdatalakedevuksouth.dfs.core.windows.net/` | `el_ai_dev_old` | `el_ai_dev` |
| AI catalog | `virtus_ai_service` | `virtus_ai_service_new` | `virtus_ai_service_old` | `virtus_ai_service` |
| External location (landing) | - | `el_landing_dev` → `abfss://zerobus@stlandingdevuksouth.dfs.core.windows.net/` | - | unchanged |
| Landing catalog (Zerobus tables) | - | `virtus_landing_dev` | - | unchanged |
| Workspace's own catalog | `muks_dbw_vrtdp_dev_central_001` | `dbw_central_dev_uksouth` | unchanged | unchanged (not used for project data) |

Consequences for the code you migrate:

- **Never hard-code catalog names.** Pass them as job/pipeline parameters (or
  bundle variables): `virtus_lakehouse_dev_new` while testing,
  `virtus_lakehouse_dev` after cutover. Views store their SQL text, so keep
  view definitions in code and recreate them after cutover.
- **Before cutover, never write to the plain names** (`virtus_lakehouse_dev`,
  `virtus_ai_service`): until the rename they are still the old environment's
  catalogs.
- **Keep a list of everything that refers to a `_new` name** (jobs, pipelines,
  views, notebooks, volume paths `/Volumes/<catalog>/…`, dashboards, Genie
  spaces). It is the checklist for switching to the plain names at cutover.
- Convention in the lakehouse catalog: **external tables with an explicit
  folder**, e.g.
  `LOCATION 'abfss://lakehouse@stdatalakedevuksouth.dfs.core.windows.net/<schema>/<table>'`.
  Never put external tables under `lakehouse/_managed/` (that is the catalog's
  managed storage).
- You can create schemas, tables, views, volumes and functions in these
  catalogs (Data Engineers have ALL PRIVILEGES on `virtus_lakehouse_dev_new`
  and `virtus_landing_dev`; USE/EXECUTE/SELECT on `virtus_ai_service_new`).
  **Don't create catalogs, storage credentials or external locations**: those
  belong to the platform scripts. Ask if you need one.

## 3. Copying data

The new workspace can already see the old catalogs (same metastore), so copy
from the new workspace directly:

```sql
-- managed table
CREATE TABLE virtus_lakehouse_dev_new.<schema>.<table>
  DEEP CLONE virtus_lakehouse_dev.<schema>.<table>;

-- external table: give the new folder
CREATE TABLE virtus_lakehouse_dev_new.<schema>.<table>
  DEEP CLONE virtus_lakehouse_dev.<schema>.<table>
  LOCATION 'abfss://lakehouse@stdatalakedevuksouth.dfs.core.windows.net/<schema>/<table>';
```

Running the same `DEEP CLONE` again later copies only what changed since the
last run: that is the final top-up at cutover (section 5). Keep the list of
clone statements as a script so it can be re-run in one go.

This works because the old lake's firewall currently allows all networks.
**Don't change the old lake's firewall, and never apply the old dev's
Terraform**: it would set the firewall back to Deny and stop the live Zerobus
feeds.

## 4. Zerobus Ingest (the IoT/MQTT feeds)

What changed and why:

- Zerobus **can't write to storage secured through a private endpoint** and
  **only writes managed tables**. In the new dev the main lake is private, so
  all Zerobus target tables go in **`virtus_landing_dev`**, whose storage is the
  separate account `stlandingdevuksouth`. Pipelines then copy the data on into
  `virtus_lakehouse_dev_new`. Don't create Zerobus targets in the lakehouse
  catalog.
- Before the first MQTT connection, a workspace admin must turn on **Zerobus
  Ingest MQTT Endpoint** in the new workspace's **Previews** page (Beta). Ask
  Tommaso.
- Producers connect to the new endpoint
  `7405614369106985.zerobus.uksouth.azuredatabricks.net:8883` (MQTT v5, TLS),
  with an OAuth token from the new workspace scoped to the new table.
- Per feed: create the target table first (Zerobus never creates or alters
  tables), then grant the ingest service principal `USE CATALOG`,
  `USE SCHEMA`, `SELECT` and `MODIFY` on **that table only**.
- Classic compute in the VNet can resolve the Zerobus hostname: the
  `uksouth.service-direct` CNAME is already in the new private DNS zone.

The old feeds keep running until cutover (section 5). Before then, you can test
a feed end to end in the new dev with a test producer or a test table.

Don't rename, drop/recreate or replace a Zerobus target table while streams
are writing to it: buffered records are lost.

Known live workloads in the old dev (new IDs will differ after migration):

- RMU bridge job `334063659126353` (Zerobus MQTT; bronze_hivemq_london5..8 and london14)
- Lakeflow pipeline `52b2bc41-66cc-4da6-b310-f887425f0cb0`
- SQL warehouse `68a5032246a55083` (TDI Channel Health dashboard, Genie space)
- `gold_production_stockley_park_rmu` tables

If any external service (e.g. the HiveMQ brokers) allowlists the old outbound
IP `172.167.86.150`, it needs the new one, `40.120.51.7`, added before cutover.

## 5. Cutover: one clean cut

Everything switches over in one agreed window, not feed by feed. Agree the date
and time with Tommaso first.

**Before the window (you):**

1. Migrate and test everything in the new dev against the `_new` catalogs and
   `virtus_landing_dev`, with catalog names as parameters.
2. Do the initial data copy (section 3).
3. Have ready: the clone script for the top-up, the parameter values for the
   plain names, the view definitions, the producer settings for the new
   Zerobus endpoint, and the list of everything that refers to `_new`.

**In the window:**

1. **You: stop the old side.** Pause the old jobs' schedules and stop
   continuous jobs and pipelines. For Zerobus feeds: stop the producers, flush
   and close their streams, and confirm the last records reached the old
   tables.
2. **You: final top-up.** Re-run the clone script (section 3) so the new tables
   catch up with everything that arrived since the first copy. Check row counts
   or latest timestamps match.
3. **You: tell Tommaso the old side is stopped and topped up, and wait for his
   go for the rename.**
4. **You, after Tommaso's go: run the cutover script** from the platform repo,
   signed in with `az login` as the adm account:

   ```powershell
   cd C:\Projects\virtus-data-platform
   .\scripts\cutover-rename.ps1 -WhatIf   # show Tommaso the output first
   .\scripts\cutover-rename.ps1
   ```

   It renames the old objects to `_old` and the new ones to the plain names
   (table in section 2), then binds the new catalogs (and `virtus_landing_dev`)
   to the new workspace only, so nothing left in the old workspace can touch
   them. It checks every object first and changes nothing if anything looks
   unexpected; if it stops halfway, running it again finishes the job. Grants
   and ownership move with the objects. Don't rename anything by hand.
5. **You: switch the new side on.** Change the catalog parameters to the plain
   names, recreate the views, update volume paths, dashboards and Genie spaces,
   point the producers at the new Zerobus endpoint, and start the jobs and
   pipelines.
6. **You: check.** Data flows end to end, dashboards show current data,
   Zerobus records arrive.

After cutover the new workspace still sees the `_old` catalogs (read them for
any late backfill), while the old workspace no longer sees the new ones.

**Rollback:** if the new side doesn't work, stop the new jobs and producers,
run `.\scripts\cutover-rename.ps1 -Rollback` (after Tommaso's go; `-WhatIf`
first), then restart the old jobs and producers. Don't delete or change
anything else in the old workspace: it stays as it is until it's deleted later,
after a reviewed inventory.

The Opus inference table (in `virtus_ai_service.agents`) is repointed by the
platform side after the rename; it isn't part of your project.

## 6. Compute rules in the new workspace

The compliance security profile and the workspace policies mean:

- **Clusters only through the VIRTUS policies.** Data Engineers can't create
  unrestricted clusters or pools.
  - `VIRTUS - All-purpose compute` (policy ID `0015A0703656DE3D`)
  - `VIRTUS - Job compute` (`0018F638F07B0C89`): use it in job cluster specs
  - `VIRTUS - Pipeline compute` (`001D282A569B19E7`): for classic Lakeflow pipelines
  - `Personal Compute` is restricted the same way
- **Runtimes: LTS from 16.4** (16.4, 17.3, 18 LTS), or `auto:latest-lts`.
  Older runtimes and non-LTS ones are refused.
- **VM sizes: Azure VNet-encryption capable only**: D/E series v4 or later
  (e.g. `Standard_D4ds_v5`, the default) and Lsv3. No confidential (DC/EC) VMs.
- No instance pools, no SSH keys, no credential passthrough or legacy
  single-user access modes. All-purpose clusters stop after at most 120 idle
  minutes (default 30).
- **Automatic cluster update restarts running clusters every Sunday at 01:00
  UTC**, even if there are no updates. Long-running or continuous jobs (e.g.
  the RMU bridge) must survive a restart: use continuous jobs or retries, and
  check they come back.
- Serverless (SQL warehouses, jobs, notebooks, pipelines) reaches the new lake
  and the landing storage through the NCC; nothing to configure.

## 7. Identity, secrets, tokens

- Workspace access is by group: `Data Platform (Development) - Data Engineers`
  (users), `Data Platform (Development) - Databricks Administrators` (admins)
  and the service principal `sp-databricks-dev-uksouth`. People who were added
  individually to the old workspace (Colin Aurelius, Dave Menniss, Tim Peacock)
  are **not** in the new one yet: if dashboards or Genie spaces are shared with
  them, tell Tommaso.
- **Personal access tokens: admins only, 90 days maximum.** Use OAuth instead:
  user sign-in (U2M) for people, OAuth machine-to-machine for the service
  principal. The `DatabricksServicePrincipalOAuth` secret works in the new
  workspace (OAuth secrets are account-level); **`DatabricksServicePrincipalPAT`
  does not** (a PAT only works in the workspace that issued it).
- Key Vault-backed secret scope: **`dbk_secret_scope`**, same name as before,
  backed by `kv-central-dev-uksouth`, so
  `dbutils.secrets.get("dbk_secret_scope", "<name>")` keeps working with the
  same 24 secret names. Access: Data Engineers MANAGE, `sp-databricks-dev-uksouth`
  READ, admins. Unlike the old scope, the `users` group has no access, so a job
  must run as an engineer or the service principal to read secrets. New or
  changed secrets go into the Key Vault (Data Engineers are Key Vault Secrets
  Officers), not through the Databricks CLI.
- Never print or log secret or token values.

## 8. Don't

- Don't change any Azure resource, firewall, network or role (that's the
  platform repo, by plan → review → apply).
- Don't touch the old dev's resources or apply its Terraform. In the old
  workspace, the only change you make is stopping jobs, pipelines and producers
  in the cutover window; don't delete anything (deletion comes later, from the
  platform side, after a reviewed inventory).
- Don't create, rename or drop catalogs, storage credentials or external
  locations. The only renames are the ones `scripts/cutover-rename.ps1` does,
  run in the cutover window after Tommaso's go.
- Don't migrate `virtus_ai_service.agents` (platform logs) or
  `bronze_servicenow` (empty; Tommaso will recreate it).
- Don't change the `system.ai` model services or their inference table
  settings: they are shared by both workspaces (metastore-wide), so a change
  affects the old dev too.
- Never touch `rg-billing-dev-uksouth`.

## 9. What to hand back (as planned)

- What was migrated (old ID → new ID for jobs, pipelines, warehouses,
  dashboards, Genie spaces).
- Before cutover: the migration plan, the list of everything that refers to a
  `_new` catalog name (section 2), and a proposed cutover window with how long
  the old side will be stopped.
- After cutover: what was migrated (old ID → new ID for jobs, pipelines,
  warehouses, dashboards, Genie spaces) and the checks you ran.
- Anything that needed a platform change or didn't fit these rules.

## 10. What happened at the dev cutover (7 December 2026)

Project: london14poc / Stockley Park RMU. Full record (old → new IDs, timeline,
checks): `C:\Apps\london14poc\migration\MIGRATION_PLAN.md`, section 0.

**Timeline (UTC).** 22:09 old side stopped · 22:11 final top-up, all 10 tables
matched · 22:13 new bridge started (10-minute bronze gap) · 22:20
`cutover-rename.ps1` after Tommaso's go · 22:21 bundle redeployed with the plain
names · 22:23-22:36 pipelines refreshed · 22:38 metric views, dashboards, Genie,
schedules · checks passed (all 5 sites on Channel Health, Stockley gold live).

**Where it differed from sections 5 and 8:**

- **The new Zerobus bridge was started before the rename**, not after (step 5).
  Safe, because `virtus_landing_dev` isn't renamed; it cut the data gap from
  about an hour to 10 minutes. Fine to repeat for future feeds that write only to
  the landing catalog.
- **The `_old` objects were dropped straight after the cutover**, at Tommaso's
  request: catalogs `virtus_lakehouse_dev_old` and `virtus_ai_service_old`
  (CASCADE), external locations `el_lakehouse_dev_old` and `el_ai_dev_old`
  (FORCE), storage credential `sc_lakehouse_dev_old`. Checked first: they held
  only this project's schemas, the platform's `agents` schema and the empty
  `bronze_servicenow`; nothing else used the old lake. Because the external
  locations went with FORCE, Unity Catalog did **not** purge the files of the 39
  dropped managed tables: they stay in `muksstvrtdpdevlake001` (containers
  `lakehouse` and `ai-service`) until that account is deleted. Consequences: no
  rollback, and no copying from the old catalogs (see the status note at the top).
- **The gateway inference tables were moved by the project**, not the platform
  side: `system.ai.claude-opus-5-5`, `-sonnet-5-5` and `-haiku-5-5` now log to
  `virtus_ai_service.agents.<prefix>_payload`, with the history copied (0 rows
  missing). How, and why it takes several steps: `scripts/setup-inference-table.ps1`
  (`-MoveFrom`). Requests made through the old workspace are no longer logged,
  because `virtus_ai_service` is bound to the new workspace.
- Not migrated: LONDON9 (112 rows, feed removed) and LONDON11/12 (empty schemas);
  they went with the old catalog.
- The VIRTUS HiveMQ broker needed no allowlisting for the new NAT IP; the Zerobus
  MQTT preview was already on.

**Learnings for other projects:**

- **`DEEP CLONE` breaks `startingTimestamp`.** A clone's Delta history starts at
  clone time, so a streaming read with `startingTimestamp` (or
  `startingVersion`) before the clone fails or skips data. Filter on a data
  column instead (e.g. `received_time`).
- **Materialized views and streaming tables become unreadable by name after
  their catalog is renamed**: their hidden storage tables are referenced by the
  old catalog name. Rebuild them in the new catalog (refresh the pipeline) rather
  than relying on renamed ones; the `__materialization_mat_*` tables can still
  be read if you need the data.
- **Switching a pipeline to continuous starts an update straight away.** Do it
  only when you want it running.
- **Dashboards edited in the UI must be exported** (`.lvdash.json` from the old
  workspace) and deployed as is, not regenerated from scripts, or the UI edits
  are lost.
- A switched-off pipeline that reads a bronze table that keeps receiving data
  (e.g. a shared landing table) needs an explicit end (`history_end`), or it
  extends its outputs with new data.

**New-workspace objects created by the project:**
SQL warehouse `f18e4b635f86a082` "stockley_park_rmu" (serverless 2X-Small);
schemas `virtus_landing_dev.bronze_hivemq_london5/6/7/8/14` (Zerobus targets,
`sp-databricks-dev-uksouth` granted on those tables only);
`virtus_lakehouse_dev.silver_production`, `gold_production_stockley_park_rmu`,
`gold_production_london14` (pipeline tables managed, reference tables external
under `lakehouse/silver_production/<table>`); `virtus_ai_service.agents`.
Jobs and pipelines are a Databricks Asset Bundle, deployed as the adm account.
Dave Menniss was added by hand to the Stockley Park dashboard (to be moved to a
group).

**After the cutover (platform side):** the new workspace's default catalog is
`virtus_lakehouse_dev`. The external locations and the storage credential are
were left visible to the old workspace at cutover (only the catalogs were bound);
they were bound on 8 December 2026 (`cutover-rename.ps1` now does it). The old dev was deleted on
8 December 2026: see [decommission-old-dev.md](decommission-old-dev.md).
