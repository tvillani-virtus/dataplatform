# Migrating a project from the old to the new dev Databricks workspace

Handover brief for whoever (person or AI assistant) migrates a project's code,
data and pipelines into the rebuilt dev environment. Written 7 December 2026.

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
| Secret scope | `dbk_secret_scope` (backed by the old Key Vault) | `dbk_secret_scope` (same name, backed by the new Key Vault), see section 6 |
| Classic compute outbound IP (NAT) | `172.167.86.150` | `40.120.51.7` |
| Serverless network config (NCC) | `muks-ncc-vrtdp-dev-001` | `ncc-central-dev-uksouth` (private endpoints to the lake and the landing storage) |
| Enhanced Security and Compliance | off | **on**: compliance security profile (no standard), enhanced security monitoring, automatic cluster update |

Both workspaces are in UK South, Premium, VNet-injected, no public IPs on
clusters, and attached to the **same Unity Catalog metastore**
(`metastore_azure_uksouth`).

## 2. Unity Catalog: old and new names

Catalog names are unique across the shared metastore, so while the old dev
exists, the new objects carry a `_new` suffix. **They will be renamed to the
plain names once the old dev is deleted.**

| Object | Old dev | New dev now | New dev after the rename |
|---|---|---|---|
| Storage credential | `sc_lakehouse_dev` | `sc_lakehouse_dev_new` | `sc_lakehouse_dev` |
| External location (lakehouse) | `el_lakehouse_dev` → `abfss://lakehouse@muksstvrtdpdevlake001…` | `el_lakehouse_dev_new` → `abfss://lakehouse@stdatalakedevuksouth.dfs.core.windows.net/` | `el_lakehouse_dev` |
| Lakehouse catalog | `virtus_lakehouse_dev` | `virtus_lakehouse_dev_new` | `virtus_lakehouse_dev` |
| External location (AI) | `el_ai_dev` | `el_ai_dev_new` → `abfss://ai-service@stdatalakedevuksouth.dfs.core.windows.net/` | `el_ai_dev` |
| AI catalog | `virtus_ai_service` | `virtus_ai_service_new` | `virtus_ai_service` |
| External location (landing) | - | `el_landing_dev` → `abfss://zerobus@stlandingdevuksouth.dfs.core.windows.net/` | unchanged |
| Landing catalog (Zerobus tables) | - | `virtus_landing_dev` | unchanged |
| Workspace's own catalog | `muks_dbw_vrtdp_dev_central_001` | `dbw_central_dev_uksouth` | (not used for project data) |

Consequences for the code you migrate:

- **Never hard-code catalog names.** Pass them as job/pipeline parameters (or
  bundle variables) so the rename is a one-line change. Views store their SQL
  text, so keep view definitions in code and be ready to recreate them.
- **Keep a list of everything that refers to a `_new` name** (jobs, pipelines,
  views, notebooks, volume paths `/Volumes/<catalog>/…`, dashboards, Genie
  spaces) and hand it to Tommaso. It becomes the checklist for the rename.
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

Cutover, feed by feed (agree the time with Tommaso first; the old feeds must
keep running until then):

1. Stop the producer, flush and close its streams; confirm the last records
   arrived in the old table.
2. Copy the history into the new table if needed (section 3).
3. Point the producer at the new endpoint, table name and token.
4. Check records arrive; only then switch off the old job.

Don't rename, drop/recreate or replace a Zerobus target table while streams
are writing to it: buffered records are lost.

Known live workloads in the old dev (new IDs will differ after migration):

- RMU bridge job `334063659126353` (Zerobus MQTT; bronze_hivemq_london5..8 and london14)
- Lakeflow pipeline `52b2bc41-66cc-4da6-b310-f887425f0cb0`
- SQL warehouse `68a5032246a55083` (TDI Channel Health dashboard, Genie space)
- `gold_production_stockley_park_rmu` tables

If any external service (e.g. the HiveMQ brokers) allowlists the old outbound
IP `172.167.86.150`, it needs the new one, `40.120.51.7`, added before cutover.

## 5. Compute rules in the new workspace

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

## 6. Identity, secrets, tokens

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

## 7. Don't

- Don't change any Azure resource, firewall, network or role (that's the
  platform repo, by plan → review → apply).
- Don't touch the old dev's resources or apply its Terraform; don't delete
  anything in the old workspace (deletion comes later, from the platform side,
  after a reviewed inventory).
- Don't create catalogs, storage credentials or external locations.
- Don't change the `system.ai` model services or their inference table
  settings: they are shared by both workspaces (metastore-wide), so a change
  affects the old dev too.
- Never touch `rg-billing-dev-uksouth`.

## 8. What to hand back

- What was migrated (old ID → new ID for jobs, pipelines, warehouses,
  dashboards, Genie spaces).
- The list of everything that refers to a `_new` catalog name (section 2).
- Anything that needed a platform change or didn't fit these rules.
