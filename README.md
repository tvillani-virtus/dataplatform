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
| Environments | dev only for now; test and prod later |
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
bootstrap/            One-off: storage account for Terraform state
modules/network/      VNet, subnets, NSGs, NAT gateway, private DNS zones
modules/platform/     Data lake, Key Vault, Databricks workspace + access connector, private endpoints
modules/allowed-ips/  VIRTUS public IP ranges allowed through service firewalls (edit here only)
envs/dev/             The dev environment (test/prod will be copies with their own tfvars)
scripts/              Tool install, service principal sign-in, Unity Catalog + serverless NCC setup
.github/workflows/    terraform-check: format + validate only, no Azure access
```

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
| External location | `el_ai_dev` | `abfss://ai-service@stdatalakedevuksouth.dfs.core.windows.net/`. Created by `scripts/setup-ai-catalog.ps1` |
| Catalog | `virtus_ai_service` | Unity Gateway inference tables (`agents.<model>_payload` for Opus, Sonnet and Haiku 5.5) |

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

**Exception: Zerobus Ingest.** It only writes to managed tables and can't write to
storage secured through a private endpoint. Its target tables therefore go in
`virtus_landing_<env>`, whose storage is the separate landing account
`stlanding<env><location>`, and pipelines copy the data on into the lakehouse.
This means the data lake's firewall never has to be opened. The landing account
has the same hardening as the lake (Entra ID only, no shared keys). Its firewall
default is `landing_network_default_action`: `Allow` in dev for now, because
Zerobus needs it, until Databricks confirms another way in (for example a network
security perimeter). Keep only Zerobus tables there.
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

**Model serving is prod only (decided 7 December 2026).** When test and prod are
built, create the AI catalog and the gateway inference tables in **prod only**
(`setup-ai-catalog.ps1` / `setup-inference-table.ps1 -Environment prod`), not in
test: models won't be served from non-prod. The inference table setting is
metastore-wide, so moving it from dev's `virtus_ai_service` to prod is a
`setup-inference-table.ps1 -MoveFrom virtus_ai_service.agents` (keeps the history).
After that, requests made through the dev gateway are no longer logged, because the
prod catalog is bound to the prod workspace.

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

### 1. Bootstrap (once)

```powershell
cd bootstrap
Copy-Item terraform.tfvars.example terraform.tfvars   # fill in
terraform init
terraform apply
```

This creates the state storage account and gives whoever ran it read/write
access to the state. To give the service principal access later, add its
object ID to `state_contributor_object_ids` and apply again.

The state account can't store its own state until it exists. On a first
run, comment out `backend "azurerm" {}` in `bootstrap/versions.tf`, apply,
then restore it and run `terraform init -migrate-state "-backend-config=backend.hcl"`.

### 2. Deploy an environment

Fill in `envs/dev/backend.hcl` and `envs/dev/terraform.tfvars`, then:

```powershell
cd envs/dev
terraform init "-backend-config=backend.hcl"   # quotes needed in PowerShell
terraform plan -out=tfplan     # review this
terraform apply tfplan         # applies exactly what was reviewed
```

## Still to decide

- Subscription layout
- Whether DNS zones stay here or live in a company-wide hub
