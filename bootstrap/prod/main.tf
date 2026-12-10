# One-off setup: the storage account that holds Terraform state.
# Deployments run by hand from a workstation (see README); GitHub only stores code.

data "azurerm_client_config" "current" {}

module "allowed_ips" {
  source = "../../modules/allowed-ips"
}

locals {
  tags = merge(var.tags, {
    managed_by = "terraform"
    component  = "bootstrap"
  })

  # Whoever runs the bootstrap, plus any extra principals (e.g. the platform
  # service principal once it exists), may read and write state.
  state_users = toset(concat(
    [data.azurerm_client_config.current.object_id],
    var.state_contributor_object_ids,
  ))
}

resource "azurerm_resource_group" "tfstate" {
  name     = var.resource_group_name
  location = var.location
  tags     = local.tags
}

resource "azurerm_storage_account" "tfstate" {
  name                            = var.state_storage_account_name
  resource_group_name             = azurerm_resource_group.tfstate.name
  location                        = azurerm_resource_group.tfstate.location
  account_tier                    = "Standard"
  account_replication_type        = "LRS" # versioning + soft delete protect the state files
  min_tls_version                 = "TLS1_2"
  shared_access_key_enabled       = false # Entra ID auth only
  local_user_enabled              = false # no SFTP/local users
  allow_nested_items_to_be_public = false
  default_to_oauth_authentication = true

  # Reached from workstations over the internet, but only from the VIRTUS
  # IP ranges, and only with Entra ID sign-in.
  public_network_access_enabled = true

  network_rules {
    default_action = "Deny"
    bypass         = ["AzureServices"]
    ip_rules       = module.allowed_ips.storage_ip_rules
  }

  blob_properties {
    versioning_enabled = true

    delete_retention_policy {
      days = 30
    }

    container_delete_retention_policy {
      days = 30
    }
  }

  tags = local.tags
}

resource "azurerm_storage_container" "tfstate" {
  name                  = "tfstate"
  storage_account_id    = azurerm_storage_account.tfstate.id
  container_access_type = "private"
}

# Shared keys are disabled, so even subscription Owners need this data role
# to read/write state.
resource "azurerm_role_assignment" "state_contributor" {
  for_each = local.state_users

  scope                = azurerm_storage_container.tfstate.id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = each.value
}

# Full control of the state container's data (read, write, delete, manage
# access), for people who administer the platform.
resource "azurerm_role_assignment" "state_owner" {
  for_each = toset(var.state_owner_object_ids)

  scope                = azurerm_storage_container.tfstate.id
  role_definition_name = "Storage Blob Data Owner"
  principal_id         = each.value
}

# Lets the same people find and open the storage account in the Azure portal.
resource "azurerm_role_assignment" "state_owner_reader" {
  for_each = toset(var.state_owner_object_ids)

  scope                = azurerm_storage_account.tfstate.id
  role_definition_name = "Reader"
  principal_id         = each.value
}
