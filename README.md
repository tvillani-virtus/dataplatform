# VIRTUS Data Platform

Infrastructure-as-code for the VIRTUS data platform on Azure, built with
Terraform. GitHub stores the code only: **infrastructure changes are always
applied by hand**, after reviewing a plan. Pushing or merging code never
changes Azure.

## Decisions so far

| Topic | Decision |
|---|---|
| Core services | Azure Databricks (Unity Catalog), ADLS Gen2, Key Vault. No Synapse, SQL Server or Data Factory. |
| Infrastructure-as-code | Terraform (`azurerm` now, `databricks` provider for Unity Catalog later) |
| Source control | GitHub Enterprise. One workflow checks formatting and validity; it has no Azure access. |
| Deployments | Manual `terraform plan` / `terraform apply` from a workstation, signed in as the platform service principal |
| Region | UK South (`uksouth`, at the end of every name) |
| Environments | dev, test and prod, each in its own subscription |
| Databricks | One central workspace per environment (catalogs per business area), serverless + classic compute. Serverless reaches the lake through a network connectivity configuration (NCC) private endpoint, because UK South serverless IPs change over time. |
| Resource groups | Two per environment: `rg-central-<env>-uksouth` (platform) and `rg-tfstate-<env>-uksouth` (Terraform state). Azure adds the Databricks managed group `rg-dbwmanaged-<env>-uksouth` and `NetworkWatcherRG` itself. |
| Networking | One /16 per environment, Databricks with VNet injection and no public IPs, private endpoints, NAT gateway for outbound |

### Address plan

| Environment | Address space |
|---|---|
| dev | 10.251.0.0/16 |
| test | 10.252.0.0/16 |
| prod | 10.253.0.0/16 |

Inside each /16 (dev shown):

| Range | Use |
|---|---|
| 10.251.0.0/24 | Private endpoints |
| 10.251.4.0/22 | Databricks `central` workspace - host subnet |
| 10.251.8.0/22 | Databricks `central` workspace - container subnet |
| 10.251.12.0 onwards | Free |

### Naming

VIRTUS convention: `<type>-<purpose>-<env>-<location>`, e.g. `vnet-central-dev-uksouth`,
`dbw-central-dev-uksouth`, `rg-central-dev-uksouth`. Storage accounts can't contain
hyphens: `st<purpose><env><location>`, e.g. `stdatalakedevuksouth`.

Resources that belong to another one add a suffix to its name:

| Resource | Name |
|---|---|
| Network security group | `<subnet>-nsg`, e.g. `snet-privateendpoints-dev-uksouth-nsg` (the two Databricks subnets share `snet-dbwcentral-dev-uksouth-nsg`) |
| NAT gateway public IP | `ng-central-dev-uksouth-pip` |
| Private endpoint | `<resource>[-<service>]-pep`, e.g. `stdatalakedevuksouth-dfs-pep`, `kv-central-dev-uksouth-pep` |
| Private endpoint network interface | `<endpoint>-nic`, e.g. `kv-central-dev-uksouth-pep-nic` |
| Private DNS zone link | `<zone>-to-<vnet>`, e.g. `privatelink.dfs.core.windows.net-to-vnet-central-dev-uksouth` |

Names Azure or Databricks choose and that can't be set: `NetworkWatcherRG`, the private
DNS zones (`privatelink.*`), and, inside the managed resource group, `dbmanagedidentity`,
`unity-catalog-access-connector`, the cluster VMs with their disks and network interfaces,
and the network intent policies. Event Grid system topics `<storage account>-<guid>` are
created by Microsoft Defender for Storage.

## Layout

```
bootstrap/<env>/      One-off per environment: storage account for Terraform state
modules/network/      VNet, subnets, NSGs, NAT gateway, private DNS zones
modules/platform/     Data lake, Key Vault, Databricks workspace + access connector, private endpoints
modules/allowed-ips/  VIRTUS public IP ranges allowed through service firewalls (edit here only)
envs/<env>/           One root per environment (dev, test, prod), copies with their own tfvars
scripts/              Tool install, service principal sign-in, Unity Catalog + serverless NCC setup
.github/workflows/    terraform-check: format + validate only, no Azure access
```

## What is deployed (prod)

Built 10 December 2026 in subscription `3e1c8207-886d-46d7-8fbb-eeafede0aa31`, the same
design as test with `prod` in every name and 10.253.0.0/16, plus the AI storage account.
Catalog names are plain in prod. Not yet used for project data.

| Item | Prod |
|---|---|
| State | `rg-tfstate-prod-uksouth` / `sttfstatedpproduksouth` (`bootstrap/prod`) |
| Platform | `rg-central-prod-uksouth` (`envs/prod`, 62 resources): `vnet-central-prod-uksouth`, `stdatalakeproduksouth`, `stlandingproduksouth` (firewall Deny since 23 Dec 2026, Zerobus via the NCC private endpoints), `staiserviceproduksouth` (AI catalog, firewall Deny + network security perimeter `nsp-central-prod-uksouth`, see Model serving below), `kv-central-prod-uksouth` (**purge protection on**), `dbac-central-prod-uksouth`, `log-central-prod-uksouth` (perimeter logs) |
| Workspace | `dbw-central-prod-uksouth`, ID 7405605053811178, https://adb-7405605053811178.18.azuredatabricks.net. Compliance security profile (standard None), enhanced security monitoring, automatic cluster update |
| Serverless | NCC `ncc-central-prod-uksouth` (d429330f-71a5-4848-aeae-d336df9faab1): dfs + blob private endpoints to the lake, landing and AI accounts. Serverless Starter Warehouse a8acb1e7a781c6e7 |
| Unity Catalog | `sc_lakehouse_prod`; `el_lakehouse_prod` + `virtus_lakehouse` (default catalog); `el_landing_prod` + `virtus_landing`; `el_ai_prod` + `virtus_ai_service` (schema `agents`). All bound to the prod workspace; `virtus_lakehouse` and `virtus_landing` also bound **read-only** to dev and test (below) |
| AI | Inference tables for `system.ai.claude-opus-5-5`, `-sonnet-5-5`, `-haiku-5-5` in `virtus_ai_service.agents.<model>_payload` (gateway setting is metastore-wide; only requests made through prod are logged) |
| Access | Databricks Administrators (Production) ADMIN, Data Engineers (Production) and `sp-databricks-prod-uksouth` USER; the service principal is in the Production Data Platform Engineers, Data Engineers and Databricks Administrators groups |
| Security | VIRTUS compute policies, Personal Compute restricted, weekly automatic cluster update, `system.access`; **personal access tokens off** |
| Secrets | Key Vault-backed scope `dbk_secret_scope` on `kv-central-prod-uksouth`: Data Engineers MANAGE, `sp-databricks-prod-uksouth` READ |

### Prod data from dev and test (read-only, no copies)

Dev and test read the prod lakehouse and the prod landing catalog live:
`virtus_lakehouse` and `virtus_landing` are bound `BINDING_TYPE_READ_ONLY` to the dev and
test workspaces, so nothing running there can write to them, whatever their grants
(checked 10 December 2026 for the lakehouse and 15 December 2026 for landing: SELECT
works, INSERT fails with "designated as read-only in current workspace", and path
access to the prod storage fails because `el_lakehouse_prod` / `el_landing_prod` stay
bound to prod).

- **Grants are per schema.** Data Engineers (Development) and (Test) and the dev/test
  service principals have only USE CATALOG on both catalogs. Schemas governance clears
  for non-prod get USE SCHEMA + SELECT with
  `.\scripts\setup-workspace-access.ps1 -Environment prod -ReadOnlySchemas <schema>,virtus_landing.<schema>`
  (a plain name is a `virtus_lakehouse` schema; `<catalog>.<schema>` for `virtus_landing`.
  Pass the full list each time; the script adds and never revokes). Restricted schemas
  get nothing. Never grant on the catalogs themselves: catalog grants inherit to every
  schema.
- **Network:** `remote_storage_accounts` in `envs/dev` and `envs/test` tfvars gives
  classic compute private endpoints to `stdatalakeproduksouth` and `stlandingproduksouth`
  (needed: once an account has private endpoints its name resolves to a `privatelink`
  address, and the VNet's private DNS zone only has records for endpoints in that VNet).
  `setup-serverless-ncc.ps1` adds NCC rules for serverless (approved on the prod accounts).
- Running the prod access script, or Terraform for test/prod, needs a VIRTUS IP: the
  state accounts allow only those. From elsewhere, add a temporary IP rule on
  `sttfstatedp<env>uksouth` and remove it straight afterwards.

## What is deployed (test)

Built 10 December 2026 in subscription `17bab7a6-32a9-4ab6-b709-07df229cb51c`, the same
design as dev (below) with `test` in every name and 10.252.0.0/16. Engineers have the
same rights as in dev.

| Item | Test |
|---|---|
| State | `rg-tfstate-test-uksouth` / `sttfstatedptestuksouth` (`bootstrap/test`) |
| Platform | `rg-central-test-uksouth` (`envs/test`, 49 resources): `vnet-central-test-uksouth`, `stdatalaketestuksouth`, `stlandingtestuksouth` (firewall Deny since 22 Dec 2026, Zerobus via the NCC private endpoints), `kv-central-test-uksouth`, `dbac-central-test-uksouth` |
| Workspace | `dbw-central-test-uksouth`, ID 7405607235512502, https://adb-7405607235512502.2.azuredatabricks.net. Compliance security profile (standard None), enhanced security monitoring, automatic cluster update. Geography enforcement for designated services: disabled |
| Serverless | NCC `ncc-central-test-uksouth` (ac408361-550f-497b-877a-748d71d7a3c6): dfs + blob private endpoints to the lake and landing account |
| Unity Catalog | `sc_lakehouse_test`, `el_lakehouse_test` + `virtus_lakehouse_test` (default catalog), `el_landing_test` + `virtus_landing_test`; all bound to the test workspace only. No AI catalog (prod only) |
| Access | Databricks Administrators (Test) ADMIN, Data Engineers (Test) and `sp-databricks-test-uksouth` USER; the service principal is in the Test Data Platform Engineers, Data Engineers and Databricks Administrators groups |
| Security | VIRTUS compute policies, Personal Compute restricted, weekly automatic cluster update (Sunday 01:00 UTC), `system.access`; tokens 90 days, **admins only** |
| Secrets | Key Vault-backed scope `dbk_secret_scope` on `kv-central-test-uksouth` (as in dev): secrets added to the Key Vault appear in Databricks straight away, `dbutils.secrets.get("dbk_secret_scope", "<name>")`. Data Engineers MANAGE, `sp-databricks-test-uksouth` READ. Add and change secrets in the Key Vault (engineers are Key Vault Secrets Officers), not with the Databricks CLI |

On a fresh workspace, token settings (`maxTokenLifetimeDays`, token permissions)
can't be set by API until a first token exists: create a 10-minute admin token,
re-run `setup-workspace-security.ps1`, then revoke the token.

`rg-billing-test-uksouth` (and `ag-billing-test-global`) in the test subscription
isn't part of the platform: don't touch it.

## What is deployed (dev)

| Resource group | Contents |
|---|---|
| `rg-tfstate-dev-uksouth` | Terraform state storage `sttfstatedpdevuksouth` (`sttfstatedevuksouth` was already taken in Azure) |
| `rg-central-dev-uksouth` | VNet `vnet-central-dev-uksouth` (10.251.0.0/16), subnets, NSGs, NAT gateway `ng-central-dev-uksouth`, private DNS zones; data lake `stdatalakedevuksouth` (ADLS Gen2); Zerobus landing storage `stlandingdevuksouth`; Key Vault `kv-central-dev-uksouth`; workspace `dbw-central-dev-uksouth` (Premium, VNet-injected, no public IPs, back-end private endpoint); access connector `dbac-central-dev-uksouth`; private endpoints |
| `rg-dbwmanaged-dev-uksouth` | Created and locked by Azure for the Databricks workspace, including its storage account `stdbwcentraldevuksouth` |

Unity Catalog (created by `scripts/setup-unity-catalog.ps1`, not Terraform, because the
Terraform Databricks provider is blocked by a Defender ASR rule on VIRTUS laptops):

| Object | Name | Notes |
|---|---|---|
| Storage credential | `sc_lakehouse_dev` | Access connector `dbac-central-dev-uksouth` |
| External location | `el_lakehouse_dev` | `abfss://lakehouse@stdatalakedevuksouth.dfs.core.windows.net/`. ALL PRIVILEGES: Databricks Administrators. CREATE EXTERNAL TABLE, READ FILES, WRITE FILES: Data Engineers |
| Catalog | `virtus_lakehouse_dev` | Managed tables (if any) go to `lakehouse/_managed/`. ALL PRIVILEGES: Databricks Administrators, Data Engineers |
| External location | `el_landing_dev` | `abfss://zerobus@stlandingdevuksouth.dfs.core.windows.net/`. ALL PRIVILEGES: Databricks Administrators. Created by `scripts/setup-landing-catalog.ps1` |
| Catalog | `virtus_landing_dev` | Zerobus Ingest target tables (managed, in `stlandingdevuksouth`). ALL PRIVILEGES: Databricks Administrators, Data Engineers |

All the catalogs are bound to the dev workspace only (ISOLATED). The new workspace's
default catalog is `virtus_lakehouse_dev`.

**Convention: use external tables** with an explicit folder, so we always know
where data lives and dropping a table never deletes files:

```sql
CREATE TABLE virtus_lakehouse_dev.<schema>.<table>
  LOCATION 'abfss://lakehouse@stdatalakedevuksouth.dfs.core.windows.net/<schema>/<table>'
  AS SELECT ...;
```

Don't use the `_managed/` folder for external tables: Unity Catalog doesn't allow
external tables inside managed storage.

**Exception: Zerobus Ingest.** It only writes to managed tables. Its target tables go in
`virtus_landing_<env>`, whose storage is the separate landing account
`stlanding<env><location>`, and pipelines copy the data on into the lakehouse.
This means the data lake's firewall never has to be opened. The landing account
has the same hardening as the lake (Entra ID only, no shared keys). Its firewall
default is `landing_network_default_action`: `Deny` in dev since 15 December 2026,
because Databricks now sends dev's Zerobus writes through the workspace's NCC private
endpoints (tested 15 December 2026: all writes private, none refused). Test is `Deny`
since 22 December 2026 (tested 23 December 2026: 60 of 60 rows written with the
firewall closed). Prod is `Deny` since 23 December 2026 (tested the same day: 60 of 60
rows written, every storage request from a private address). Note: IT keeps test and prod service principals
disabled in Entra ID until they are needed; a disabled one gets no Databricks tokens. Keep only Zerobus tables there.
For each feed: create the target table first, then grant its ingest service
principal USE CATALOG, USE SCHEMA, SELECT and MODIFY on that table only.

**Dev was rebuilt and cut over on 7 December 2026.** While the old dev and the new
one coexisted (shared metastore), the new objects had the suffix `_new`
(`-NameSuffix _new` on the scripts); at cutover `scripts/cutover-rename.ps1` swapped
the names and bound the new objects to the new workspace. The old `_old` objects
were dropped straight afterwards, so there is no rollback. Record and learnings:
[docs/migration-to-new-dev.md](docs/migration-to-new-dev.md), section 10. Removing
the old dev: [docs/decommission-old-dev.md](docs/decommission-old-dev.md) (done 8 December 2026: the old dev is
deleted). Renaming a catalog breaks everything that names it, so don't hard-code catalog
names (use job or pipeline parameters) and keep view definitions in code so they
can be recreated.

**Model serving is prod only (decided 7 December 2026).** Dev and test have no AI
catalog. Catalog names are `<base>_<env>` and plain in prod: `virtus_lakehouse`,
`virtus_landing`, `virtus_ai_service`.

**The AI catalog needs its own storage account.** The gateway writes its inference
tables from Databricks' own service, not through the workspace's NCC private
endpoints, so like Zerobus it can't get through the data lake's `Deny` firewall.
This is how dev's logging broke: after the cutover on 7 December 2026 the new dev
lake (`Deny`) refused every write, where the old one had been `Allow`. So in prod
the AI catalog goes on `staiservice<env><location>` (Terraform: `ai_storage_enabled =
true` in `envs/prod`, created by the platform module): Entra ID sign-in only, no shared
keys. `setup-ai-catalog.ps1` and `setup-serverless-ncc.ps1` pick the account up from
the Terraform outputs.

**Network security perimeter (prod, since 10 December 2026).** The AI account's firewall
is `Deny` (VIRTUS IPs only) and network security perimeter `nsp-central-prod-uksouth`
lets in what the gateway needs (`ai_network_security_perimeter_mode` in `envs/prod`).
It is in transition mode (`Learning` in Terraform): the perimeter's rules are checked
first and the storage firewall's own rules still apply. Its rules, from what the logs
showed while it only logged:

| Rule | Lets in | Why |
|---|---|---|
| `allow-databricks-serverless` | service tag `AzureDatabricksServerless.UKSouth` | The gateway writes the inference tables from Databricks serverless over the public endpoint (e.g. 51.140.90.9), not through the NCC |
| `allow-platform-subscription` | managed identities in the prod subscription | Access connector (user delegation keys, queues) and the Defender for Storage malware scanner |
| `allow-virtus-ips` | VIRTUS IP ranges | People, as on the firewall |

The service tag covers all Databricks serverless in UK South, not only ours, so the
real control there is Entra ID plus Unity Catalog credentials. Private endpoint traffic
(classic compute, the NCC) isn't affected. Logs go to Log Analytics workspace
`log-central-prod-uksouth` (`NSPAccessLogs`); check it for `NspPublicInbound*Denied`
after any change. Verified 14 December 2026: a Playground request was logged with the
firewall closed. Only Playground requests have been logged so far; calls through the
`databricks-claude-*` serving endpoints and `ai_query` weren't. The same pattern is the
planned route for Zerobus on the landing account.

Dev history (10 December 2026): the AI catalog was renamed `virtus_ai_service_dev`
(the gateway settings followed the rename) and then, because its logging couldn't
work on the dev lake, dropped with `el_ai_dev`, its files and the Opus, Sonnet and
Haiku 5.5 inference settings. The models are still available through the dev
gateway; only the logging is gone.

For test/prod: `.\scripts\setup-unity-catalog.ps1 -Environment test`
(uses your `az login`, or `-TokenFile <file>` for a token that is never printed;
reads settings from the environment's Terraform outputs).

Serverless compute reaches the data lake and the landing account through network
connectivity configuration `ncc-central-dev-uksouth`: private endpoints to each account's
`dfs` and `blob`, approved on the storage accounts, attached to the workspace. (Zerobus
Ingest doesn't use them.) Created by `scripts/setup-serverless-ncc.ps1`.
For test/prod: `.\scripts\setup-serverless-ncc.ps1 -Environment test -AccountId <databricks-account-id>`
(needs `az login` as a Databricks account admin; no token).

Access model: services inside Azure use private endpoints; people use the
public endpoints, restricted to the VIRTUS IP ranges and Entra ID sign-in.

### Grafana (not deployed)

A trial Azure Managed Grafana `amg-dp-dev-uksouth` ran in dev from 8 to 10 December
2026 and was removed. `modules/grafana` is kept for when Grafana is built, ideally
**once, in prod** (Grafana Enterprise is bought per instance). The module gives
Standard X1, Grafana 12, Entra ID sign-in, API keys off, fixed outbound IPs, Grafana
Admin / Editor roles and Monitoring Reader on the resource group for its identity.

Learned during the trial:

- Names are `amg-dp-<env>-<location>`: Grafana names are max 23 characters
  (`amg-central-prod-uksouth` would be 24).
- Register `Microsoft.Dashboard` on the subscription first
  (`az provider register -n Microsoft.Dashboard`).
- The Databricks data source needs **Grafana Enterprise**, sold by Grafana Labs
  through Azure Marketplace. It **can't be bought on a subscription billed through a
  Cloud Solution Provider** (ours is), not even the free trial, and Terraform can't set
  it (portal or REST only). Options: a Grafana Labs private offer through the CSP
  partner, a subscription billed directly by Microsoft for Grafana, or self-hosted
  open-source Grafana with the community Databricks plugin.
- Azure Managed Grafana only installs plugins from Microsoft's list; custom plugins
  can't be uploaded.

### Cyber Essentials settings

| Setting | Where | Why |
|---|---|---|
| Compliance security profile, standard **None** (empty list), enhanced security monitoring, automatic cluster update | Terraform `databricks_enhanced_security` (on in dev) | CIS-hardened Ubuntu Pro image, antivirus, file integrity monitoring, patching restarts (A4.1.1, A5, A6.4, A8.1). **Never select the UK Cyber Essentials Plus standard (`CYBER_ESSENTIAL_PLUS`)**: in UK South it switches off pay-per-token foundation models, `ai_query`, AI Playground, Knowledge Assistant, Supervisor Agent and most of Genie. Terraform refuses it. |
| Virtual network encryption (`AllowUnencrypted`) | Terraform, network module | Required by Databricks with the compliance profile from 1 June 2027 |
| Compute policies: LTS runtimes from 16.4 (Ubuntu 24.04), VNet-encryption VM sizes, no pools, idle shutdown; Personal Compute restricted the same way; Data Engineers create compute through the policies only | `scripts/setup-workspace-security.ps1` | Supported OS and patching (A6), secure configuration (A5) |
| Personal access tokens: 90 days max, admins + named users only (dev/test), off in prod | same script | MFA (A7.14, A7.16) |
| Automatic cluster update every week, always restart | same script | Patches within 14 days (A6.4) |
| Audit logs system schema `system.access` | same script | Antivirus and file integrity events to review |

Run after `terraform apply`, and again every few months to pick up new LTS runtimes:
`.\scripts\setup-workspace-security.ps1 -Environment dev -TokenUsers <email>,<email> -WhatIf`

The script **replaces** the token permissions, so always pass every named user. Dev
named token users now: `nick.cuckson@virtusdcs.com` (8 December 2026, for his own
AI Gateway token), i.e. `-TokenUsers nick.cuckson@virtusdcs.com`.

## Getting started

Prerequisites: run `scripts/install-tools.ps1` (no admin rights needed).

### 0. Sign in

Deployments run as a dedicated app registration (service principal). It
needs, on each platform subscription (dev for now): **Owner**, or
Contributor + Role Based Access Control Administrator. No Microsoft Graph /
API permissions are needed.

Prefer a certificate over a client secret. If you use a secret, give it a
short expiry and keep it in a password manager. Never put it in a file in
this repo.

Sign the session in before running Terraform (note the leading `. `):

```powershell
. .\scripts\connect-sp.ps1 -TenantId <tenant-id> -ClientId <app-client-id> -SubscriptionId <subscription-id>
```

Until the service principal exists, `az login` with a personal account that
has the same rights works too. Resources and state don't belong to whoever
created them, so switching to the service principal later needs no rework,
apart from giving it access to the state (step 1).

### 1. Bootstrap (once per environment)

Each environment has its own state account in its own subscription:
`bootstrap/dev` (`sttfstatedpdevuksouth`), `bootstrap/test` (`sttfstatedptestuksouth`),
`bootstrap/prod` (`sttfstatedpproduksouth`).

```powershell
cd bootstrap/<env>
terraform init "-backend-config=backend.hcl"
terraform plan -out=tfplan
terraform apply tfplan
```

This creates the state storage account and gives whoever ran it read/write
access to the state. To give the service principal access later, add its
object ID to `state_contributor_object_ids` and apply again.

The state account can't store its own state until it exists. On a first
run, create `backend_override.tf` (gitignored) containing
`terraform { backend "local" {} }`, run `terraform init` and apply, then delete
the file and run `terraform init -migrate-state "-backend-config=backend.hcl"`.
If the migration is retried before the new role assignment has taken effect, the
state blob can be left with a stale lease: break it with
`az storage blob lease break --auth-mode login ...` (nothing else uses it yet).

### 2. Deploy an environment

New subscription: register the resource providers first (azurerm only
registers some itself):
`az provider register -n Microsoft.Databricks` (and `Microsoft.KeyVault`,
`Microsoft.Network`, `Microsoft.Storage`, `Microsoft.Compute`).

Fill in `envs/<env>/backend.hcl` and `envs/<env>/terraform.tfvars`, then:

```powershell
cd envs/<env>
terraform init "-backend-config=backend.hcl"   # quotes needed in PowerShell
terraform plan -out=tfplan     # review this
terraform apply tfplan         # applies exactly what was reviewed
```

### 3. Set up the workspace (scripts, in this order)

```powershell
.\scripts\create-service-principals.ps1 -Environment <env>    # SP into the <env> Entra groups
.\scripts\setup-serverless-ncc.ps1 -Environment <env> -AccountId 77591c64-25ed-4a12-afb9-8dcf68c0e712
.\scripts\setup-workspace-access.ps1 -Environment <env> -ReadOnlyEnvironments @()  # groups into the Databricks account first
.\scripts\setup-unity-catalog.ps1 -Environment <env>
.\scripts\setup-landing-catalog.ps1 -Environment <env>
.\scripts\setup-ai-catalog.ps1 -Environment prod               # prod only
.\scripts\setup-workspace-access.ps1 -Environment <env>       # again, straight after the catalogs: bindings (+ prod: read-only to dev/test)
.\scripts\setup-workspace-security.ps1 -Environment <env>
.\scripts\setup-inference-table.ps1 -Environment prod -ModelService system.ai.claude-opus-5-5 -GrantManageTo <you>  # prod only, per model
```

The first access run puts the groups and service principal into the Databricks account
(the catalog grants need them there); its step 5 needs the catalogs, hence `@()` the
first time.

`setup-workspace-access.ps1` assigns the Databricks Administrators (ADMIN), Data
Engineers and the service principal (USER) to the workspace, binds the
environment's catalogs, external locations and credential to that workspace only,
and sets the default catalog, then creates the Key Vault-backed secret scope
`dbk_secret_scope`. Until it runs, a new catalog is visible to every
workspace on the shared metastore. All of them take `-WhatIf`.

## Still to decide

- Subscription layout
- Whether DNS zones stay here or live in a company-wide hub
