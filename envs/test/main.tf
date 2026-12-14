locals {
  # Naming (VIRTUS convention): <type>-<purpose>-<environment>-<location>,
  # e.g. vnet-central-dev-uksouth. Storage accounts can't contain hyphens:
  # st<purpose><environment><location>, e.g. stdatalakedevuksouth.
  # Child resources add a suffix to their parent's name, e.g. ng-central-dev-uksouth-pip.
  name_suffix         = "${var.environment}-${var.location}"
  name_suffix_compact = "${var.environment}${var.location}"

  tags = merge(var.tags, {
    environment = var.environment
    managed_by  = "terraform"
    repository  = "virtus-data-platform"
  })

  # Address plan inside the environment's /16 (shown for dev, 10.251.0.0/16):
  #   x.x.0.0/24  private endpoints
  #   x.x.4.0/22  Databricks "central" workspace - host subnet
  #   x.x.8.0/22  Databricks "central" workspace - container subnet
  #   x.x.12.0 onwards: free
  private_endpoint_subnet_cidr = cidrsubnet(var.address_space, 8, 0)

  databricks_subnets = {
    central = {
      host_cidr      = cidrsubnet(var.address_space, 6, 1)
      container_cidr = cidrsubnet(var.address_space, 6, 2)
    }
  }
}

# Everything for this environment lives in one resource group.
# (Azure adds the Databricks managed resource group and NetworkWatcherRG itself.)
resource "azurerm_resource_group" "central" {
  name     = "rg-central-${local.name_suffix}"
  location = var.location
  tags     = local.tags
}

# Full data access (read, write, delete, manage access) to every storage
# account in this environment's resource group, including ones created later.
# Owner/Contributor alone only manage storage accounts, not their data.
# Scoped to the resource group, not the subscription, so environments that
# share a subscription don't collide (and for least privilege).
resource "azurerm_role_assignment" "storage_data_owner" {
  for_each = toset(var.storage_data_owner_object_ids)

  scope                = azurerm_resource_group.central.id
  role_definition_name = "Storage Blob Data Owner"
  principal_id         = each.value
}

# VIRTUS public IP ranges allowed through service firewalls.
module "allowed_ips" {
  source = "../../modules/allowed-ips"
}

module "network" {
  source = "../../modules/network"

  name_suffix                  = local.name_suffix
  location                     = var.location
  resource_group_name          = azurerm_resource_group.central.name
  address_space                = var.address_space
  private_endpoint_subnet_cidr = local.private_endpoint_subnet_cidr
  databricks_subnets           = local.databricks_subnets
  tags                         = local.tags
}

module "platform" {
  source = "../../modules/platform"

  name_suffix         = local.name_suffix
  resource_group_name = azurerm_resource_group.central.name
  resource_group_id   = azurerm_resource_group.central.id
  location            = var.location
  tags                = local.tags

  # Globally unique names (dev checked free on 2026-12-07, test and prod on 2026-12-10).
  lake_storage_account_name            = "stdatalake${local.name_suffix_compact}"
  key_vault_name                       = "kv-central-${local.name_suffix}"
  databricks_root_storage_account_name = "stdbwcentral${local.name_suffix_compact}"
  landing_storage_account_name         = "stlanding${local.name_suffix_compact}"

  landing_network_default_action = var.landing_network_default_action

  # AI catalog storage (gateway inference tables), only where the AI catalog lives (prod).
  ai_storage_account_name            = var.ai_storage_enabled ? "staiservice${local.name_suffix_compact}" : null
  ai_network_default_action          = var.ai_network_default_action
  ai_network_security_perimeter_mode = var.ai_network_security_perimeter_mode

  key_vault_purge_protection = var.key_vault_purge_protection

  # Other environments' storage reached privately (dev/test -> prod lake).
  remote_storage_accounts = var.remote_storage_accounts

  allowed_cidrs            = concat(module.allowed_ips.cidrs, [for ip in var.temporary_allowed_ips : "${ip}/32"])
  allowed_storage_ip_rules = concat(module.allowed_ips.storage_ip_rules, var.temporary_allowed_ips)
  admin_object_ids         = var.platform_admin_object_ids

  key_vault_secrets_officer_object_ids = var.key_vault_secrets_officer_object_ids
  databricks_first_party_object_id     = var.databricks_first_party_object_id

  databricks_admin_group_object_ids = var.databricks_admin_group_object_ids
  databricks_enhanced_security      = var.databricks_enhanced_security

  vnet_id                    = module.network.vnet_id
  private_endpoint_subnet_id = module.network.private_endpoint_subnet_id
  private_dns_zone_ids       = module.network.private_dns_zone_ids
  databricks_network         = module.network.databricks["central"]
}
