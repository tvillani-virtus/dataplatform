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
| Region | UK South (`uksouth`, `muks` prefix in names) |
| Environments | dev only for now; test and prod later |
| Databricks | One central workspace per environment (catalogs per business area), serverless + classic compute. Serverless reaches the lake through a network connectivity configuration (NCC) private endpoint, because UK South serverless IPs change over time. |
| Resource groups | Two per environment: `muks-vrtdp-<env>-central-001` (platform) and `muks-vrtdp-<env>-tfstate-001` (Terraform state). Azure adds the Databricks managed group and `NetworkWatcherRG` itself. |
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

`m<region>-<type>-vrtdp-<env>-<purpose>-001`, e.g. `muks-vnet-vrtdp-dev-central-001`,
`muks-dbw-vrtdp-dev-central-001`. Resource groups leave out the type:
`muks-vrtdp-dev-central-001`. Storage accounts can't contain hyphens:
`muksstvrtdpdevlake001`.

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
| `muks-vrtdp-dev-tfstate-001` | Terraform state storage `muksstvrtdptfstate001` |
| `muks-vrtdp-dev-central-001` | VNet `muks-vnet-vrtdp-dev-central-001` (10.251.0.0/16), subnets, NSGs, NAT gateway, private DNS zones; data lake `muksstvrtdpdevlake001` (ADLS Gen2); Key Vault `muks-kv-vrtdp-dev-001`; workspace `muks-dbw-vrtdp-dev-central-001` (Premium, VNet-injected, no public IPs, back-end private endpoint); access connector `muks-dbac-vrtdp-dev-001`; private endpoints |
| `muks-vrtdp-dev-dbwmanaged-001` | Created and locked by Azure for the Databricks workspace |

Unity Catalog (created by `scripts/setup-unity-catalog.ps1`, not Terraform, because the
Terraform Databricks provider is blocked by a Defender ASR rule on VIRTUS laptops):

| Object | Name | Notes |
|---|---|---|
| Storage credential | `sc_lakehouse_dev` | Access connector `muks-dbac-vrtdp-dev-001` |
| External location | `el_lakehouse_dev` | `abfss://lakehouse@muksstvrtdpdevlake001.dfs.core.windows.net/`. ALL PRIVILEGES: Databricks Administrators. CREATE EXTERNAL TABLE, READ FILES, WRITE FILES: Data Engineers |
| Catalog | `virtus_lakehouse_dev` | Managed tables (if any) go to `lakehouse/_managed/`. ALL PRIVILEGES: Databricks Administrators, Data Engineers |

**Convention: use external tables** with an explicit folder, so we always know
where data lives and dropping a table never deletes files:

```sql
CREATE TABLE virtus_lakehouse_dev.<schema>.<table>
  LOCATION 'abfss://lakehouse@muksstvrtdpdevlake001.dfs.core.windows.net/<schema>/<table>'
  AS SELECT ...;
```

Don't use the `_managed/` folder for external tables: Unity Catalog doesn't allow
external tables inside managed storage.

For test/prod: `.\scripts\setup-unity-catalog.ps1 -Environment test`
(uses your `az login`, or `-TokenFile <file>` for a token that is never printed;
reads settings from the environment's Terraform outputs).

Serverless compute reaches the data lake through network connectivity configuration
`muks-ncc-vrtdp-dev-001`: private endpoints to the lake's `dfs` and `blob`, approved on the
storage account, attached to the workspace. Created by `scripts/setup-serverless-ncc.ps1`.
For test/prod: `.\scripts\setup-serverless-ncc.ps1 -Environment test -AccountId <databricks-account-id>`
(needs `az login` as a Databricks account admin; no token).

Access model: services inside Azure use private endpoints; people use the
public endpoints, restricted to the VIRTUS IP ranges and Entra ID sign-in.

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
