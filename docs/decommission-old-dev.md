# Decommissioning the old dev environment

Plan and reviewed inventory, written 7 December 2026 after the dev cutover
([migration-to-new-dev.md](migration-to-new-dev.md), section 10).

> **DONE on 8 December 2026, 08:45-09:05 UTC**, on Tommaso's go. What was done:
> - Step 0: Claude Code already on the new gateway. Nothing left in the old
>   workspace was needed, but as a precaution everything not migrated was
>   exported to `C:\Projects\old-dev-export-2026-12-08` (2.6 MB): the AI Gateway
>   Usage Analytics dashboard and folder, the Drafts folders (Tommaso's two
>   accounts, Dave Menniss), the two projects' workspace folders, and the
>   definitions of all 4 dashboards, 4 jobs and 2 pipelines. The old lake held
>   only the unpurged Unity Catalog storage of the tables dropped on 7 December
>   (already cloned to the new dev); the old Key Vault had no secret missing
>   from the new one.
> - Step 1 (8 Dec, before), step 2: old workspace catalog, its external location
>   and credential dropped (empty). Step 3: workspace deleted (6 minutes, the
>   managed group went with it).
> - Step 4: the NCC first refused (still "attached" right after the workspace
>   deletion, then "has private endpoint rules"): the 2 rules were deleted first,
>   then the NCC.
> - Step 5: `muks-vrtdp-dev-central-001` deleted. The old Key Vault is
>   soft-deleted and purges itself on 15 December 2026 (left to expire).
> - Step 6: the state files were copied to
>   `sttfstatedpdevuksouth/tfstate/retired/old-dev-2026-12-08/` (bootstrap and
>   dev), then `muks-vrtdp-dev-tfstate-001` deleted.
> - Step 7: `DatabricksServicePrincipalPAT` deleted from the new Key Vault
>   (soft-deleted); the Claude Code settings backup deleted. Still there by choice:
>   `C:\Projects\virtus-data-platform-backup-2026-12-07` and the export folder.
>
> Checked afterwards: the new bridge job and pipeline running, Zerobus rows
> arriving, only `ncc-central-dev-uksouth` left in the account, resource groups
> left: `rg-central-dev-uksouth`, `rg-dbwmanaged-dev-uksouth`,
> `rg-tfstate-dev-uksouth`, `NetworkWatcherRG`, `rg-billing-dev-uksouth`.
>
> The plan below is kept as written, for the record.

Never touch `rg-billing-dev-uksouth`, the new dev (`rg-central-dev-uksouth`,
`rg-dbwmanaged-dev-uksouth`, `rg-tfstate-dev-uksouth`) or `NetworkWatcherRG`
(shared with the new dev).

## Inventory (read on 7 December 2026, subscription "Databricks Development Subscription")

| What | Where | Notes |
|---|---|---|
| Workspace `muks-dbw-vrtdp-dev-central-001` (ID `7405605808996756`) | `muks-vrtdp-dev-central-001` | RUNNING; all its jobs, pipelines and warehouses stopped or paused at cutover, nothing deleted |
| Managed resource group `muks-vrtdp-dev-dbwmanaged-001` | (Azure-managed) | Deleted by Azure with the workspace. Holds the workspace root storage `dbstoragexk2mecn36i45u`, which also holds the old workspace catalog |
| Data lake `muksstvrtdpdevlake001` | `muks-vrtdp-dev-central-001` | Firewall **Allow** (left so since 13 Nov). Still holds the files of the 39 managed tables dropped with the `_old` catalogs (containers `lakehouse`, `ai-service`): not referenced by Unity Catalog any more |
| Key Vault `muks-kv-vrtdp-dev-001` | `muks-vrtdp-dev-central-001` | All 24 secrets already copied to `kv-central-dev-uksouth`. Soft delete 7 days, no purge protection |
| Access connector `muks-dbac-vrtdp-dev-001` | `muks-vrtdp-dev-central-001` | Its storage credential `sc_lakehouse_dev_old` is already dropped |
| VNet `muks-vnet-vrtdp-dev-central-001`, NSGs `muks-nsg-vrtdp-dev-dbwcentral-001` and `-privend-001`, NAT gateway `muks-ng-vrtdp-dev-001` + IP `muks-pip-vrtdp-dev-nat-001` (172.167.86.150), 4 private endpoints + NICs (lake dfs/blob, Key Vault, workspace back end), 4 private DNS zones + VNet links, 2 network intent policies | `muks-vrtdp-dev-central-001` | Nothing in the new dev uses them (separate VNet and DNS zones) |
| Event Grid system topic `muksstvrtdpdevlake001-…` | `muks-vrtdp-dev-central-001` | Created by Defender for Storage; goes with the lake |
| 2 role assignments scoped to the resource group | `muks-vrtdp-dev-central-001` | Go with the resource group |
| Terraform state account `muksstvrtdptfstate001` + Event Grid topic | `muks-vrtdp-dev-tfstate-001` | Old dev and bootstrap state. Firewall blocks the laptop's home IP |
| NCC `muks-ncc-vrtdp-dev-001` (`e5361a2f-101a-4fb0-91e9-916ca804a140`) | Databricks account | 2 private endpoint rules (old lake dfs, blob), attached to the old workspace |
| Workspace catalog `muks_dbw_vrtdp_dev_central_001`, with its external location and storage credential of the same name | Unity Catalog metastore | ISOLATED to the old workspace; schemas `default` and `information_schema` only. Storage in `dbstoragexk2mecn36i45u` |
| Old code | git tag `dev-deployed-2026-12-07`, folder `C:\Projects\virtus-data-platform-backup-2026-12-07` | Kept for reference |
| Secret `DatabricksServicePrincipalPAT` | `kv-central-dev-uksouth` (new) | Only works in the old workspace; useless once it's gone |

Already gone: the `_old` catalogs, external locations and storage credential
(dropped 7 December).

## Order

### 0. Before anything (checks)

- **Claude Code no longer goes through the old gateway.** `~/.claude/settings.json`
  `ANTHROPIC_BASE_URL` must not contain `7405605808996756`, and no Claude Code
  session started before 7 December 22:30 may still be open (they keep the old
  setting). **Refuse to continue otherwise.**
- **Nobody needs anything from the old workspace any more:** ask the project
  owners (london14poc has signed off). Look for other users' workspace files
  (`/Users/*`), notebooks, job and dashboard definitions, Genie spaces,
  experiments and models; export what's wanted. After deletion they're gone.
- **Nobody needs the old lake's files**, including the 39 unpurged tables. If in
  doubt, copy what's wanted elsewhere first (`azcopy` to the new lake, into a
  folder such as `archive/`).
- Nothing outside Azure uses the old NAT IP `172.167.86.150` or the old Zerobus
  endpoint (`7405605808996756.zerobus…`): the HiveMQ producers were switched.
- `az account show` = the adm account (Owner on the subscription); `databricks
  current-user me` in the old workspace shows a metastore admin.

### 1. Bind the new external locations and storage credential (DONE 8 December 2026)

The old workspace still sees `el_lakehouse_dev`, `el_ai_dev`, `el_landing_dev`
and `sc_lakehouse_dev` (only the catalogs were bound at cutover):

```powershell
.\scripts\cutover-rename.ps1 -WhatIf   # shows the 4 bindings
.\scripts\cutover-rename.ps1
```

Check: the new jobs, pipelines and dashboards still run.

### 2. Drop the old workspace catalog (in the old workspace)

It's ISOLATED to the old workspace, so it can only be dropped from there, and
deleting the workspace would leave it orphaned in the metastore.

```powershell
$env:DATABRICKS_HOST = 'https://adb-7405605808996756.16.azuredatabricks.net'; $env:DATABRICKS_AUTH_TYPE = 'azure-cli'
databricks catalogs delete muks_dbw_vrtdp_dev_central_001 --force
databricks external-locations delete muks_dbw_vrtdp_dev_central_001 --force
databricks storage-credentials delete muks_dbw_vrtdp_dev_central_001 --force
```

Check before: the catalog holds only `default` (empty) and `information_schema`.
Check after: none of the three appears in `catalogs list`, `external-locations
list` or `storage-credentials list` (from the new workspace).

### 3. Delete the old workspace

```powershell
az databricks workspace delete -g muks-vrtdp-dev-central-001 -n muks-dbw-vrtdp-dev-central-001   # or: az resource delete --ids <id>
```

Azure deletes the managed resource group `muks-vrtdp-dev-dbwmanaged-001` with it
(takes 10-20 minutes). Check: the managed group is gone; the metastore no longer
lists workspace `7405605808996756`; the new workspace is unaffected.

### 4. Delete the old NCC (Databricks account)

Only possible once no workspace uses it (step 3). Account admin, no PAT:

```powershell
$t = az account get-access-token --resource 2ff814a6-3304-4ab8-85cb-cd0e6f879c1d --query accessToken -o tsv
Invoke-RestMethod -Method Delete -Headers @{ Authorization = "Bearer $t" } `
  -Uri 'https://accounts.azuredatabricks.net/api/2.0/accounts/77591c64-25ed-4a12-afb9-8dcf68c0e712/network-connectivity-configs/e5361a2f-101a-4fb0-91e9-916ca804a140'
```

Check: only `ncc-central-dev-uksouth` remains, still attached to the new workspace.

### 5. Delete the old resource group

```powershell
az resource list -g muks-vrtdp-dev-central-001 -o table   # must match the inventory above, minus the workspace
az group delete -n muks-vrtdp-dev-central-001
```

This deletes the lake (with the unpurged files), the Key Vault (soft-deleted for
7 days; purge with `az keyvault purge -n muks-kv-vrtdp-dev-001` if you want it gone
straight away), the network, the private endpoints and DNS zones, and the 2 role
assignments.

### 6. Retire the old Terraform state

The old state is not used for anything; don't run Terraform against it (no
`destroy`: the resources are already gone by step 5, and the old code would also
need firewall changes).

1. Optional: keep a copy of the state files for the record. That needs a temporary
   IP rule on `muksstvrtdptfstate001`; copy them into the new state account (only
   the adm account has access), e.g. container `tfstate`, folder `retired/`.
   State files can contain secrets: never into the repo or OneDrive.
2. `az group delete -n muks-vrtdp-dev-tfstate-001`.

### 7. Tidy up

- Delete the secret `DatabricksServicePrincipalPAT` from `kv-central-dev-uksouth`
  (it was a token for the old workspace).
- Delete `~/.claude/settings.json.bak-2026-12-07` (holds the old workspace token;
  the token dies with the workspace anyway).
- Delete `C:\Projects\virtus-data-platform-backup-2026-12-07` once nobody needs it
  (the git tag keeps the code).
- Update `docs/migration-to-new-dev.md` (old environment: deleted) and the README.
