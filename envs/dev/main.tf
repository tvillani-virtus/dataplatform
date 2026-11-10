locals {
  # Naming: <prefix>-<type>-<workload>-<purpose>-001, e.g. muks-vnet-vrtdp-dev-central-001.
  # Storage accounts can't contain hyphens: muksstvrtdpdevlake001.
  prefix   = "m${var.location_short}" # m + region, e.g. muks
  workload = "vrtdp-${var.environment}"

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
  name     = "${local.prefix}-${local.workload}-central-001"
  location = var.location
  tags     = local.tags
}

# Full data access (read, write, delete, manage access) to every storage
# account and container in this subscription, including ones created later.
# Subscription Owner alone only manages storage accounts, not their data.
data "azurerm_subscription" "current" {}

resource "azurerm_role_assignment" "storage_data_owner" {
  for_each = toset(var.storage_data_owner_object_ids)

  scope                = data.azurerm_subscription.current.id
  role_definition_name = "Storage Blob Data Owner"
  principal_id         = each.value
}

# VIRTUS public IP ranges allowed through service firewalls.
module "allowed_ips" {
  source = "../../modules/allowed-ips"
}

module "network" {
  source = "../../modules/network"

  prefix                       = local.prefix
  workload                     = local.workload
  location                     = var.location
  resource_group_name          = azurerm_resource_group.central.name
  address_space                = var.address_space
  private_endpoint_subnet_cidr = local.private_endpoint_subnet_cidr
  databricks_subnets           = local.databricks_subnets
  tags                         = local.tags
}

module "platform" {
  source = "../../modules/platform"

  prefix              = local.prefix
  workload            = local.workload
  resource_group_name = azurerm_resource_group.central.name
  resource_group_id   = azurerm_resource_group.central.id
  location            = var.location
  tags                = local.tags

  lake_storage_account_name = "${local.prefix}stvrtdp${var.environment}lake001"
  key_vault_name            = "${local.prefix}-kv-${local.workload}-001"

  allowed_cidrs            = module.allowed_ips.cidrs
  allowed_storage_ip_rules = module.allowed_ips.storage_ip_rules
  admin_object_ids         = var.platform_admin_object_ids

  databricks_admin_group_object_ids = var.databricks_admin_group_object_ids

  vnet_id                    = module.network.vnet_id
  private_endpoint_subnet_id = module.network.private_endpoint_subnet_id
  private_dns_zone_ids       = module.network.private_dns_zone_ids
  databricks_network         = module.network.databricks["central"]
}
