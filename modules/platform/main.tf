data "azurerm_client_config" "current" {}

# =====================================================================
# Data lake (ADLS Gen2)
# =====================================================================

resource "azurerm_storage_account" "lake" {
  name                            = var.lake_storage_account_name
  resource_group_name             = var.resource_group_name
  location                        = var.location
  account_kind                    = "StorageV2"
  account_tier                    = "Standard"
  account_replication_type        = var.lake_replication_type
  is_hns_enabled                  = true # hierarchical namespace = ADLS Gen2
  min_tls_version                 = "TLS1_2"
  shared_access_key_enabled       = false # Entra ID only
  default_to_oauth_authentication = true
  allow_nested_items_to_be_public = false
  local_user_enabled              = false

  # People reach it from VIRTUS IPs; Databricks reaches it through private
  # endpoints (classic compute), an NCC private endpoint (serverless) and
  # its access connector (Unity Catalog).
  public_network_access_enabled = true

  network_rules {
    default_action = "Deny"
    bypass         = ["AzureServices"]
    ip_rules       = var.allowed_storage_ip_rules

    private_link_access {
      endpoint_resource_id = azurerm_databricks_access_connector.this.id
    }
  }

  blob_properties {
    delete_retention_policy {
      days = 7
    }

    container_delete_retention_policy {
      days = 7
    }
  }

  tags = var.tags

  lifecycle {
    # Microsoft Defender for Cloud adds its own storage scanner rule here.
    # Leave it alone; Terraform still sets our access connector rule on create.
    ignore_changes = [network_rules[0].private_link_access]
  }
}

# Containers in the data lake. Created through Azure Resource Manager, so the
# lake's network rules don't get in the way.
#   lakehouse  - the lakehouse catalog and its external tables
#   ai-service - managed storage of the AI services catalog only
resource "azurerm_storage_container" "lake" {
  for_each = toset(var.lake_containers)

  name                  = each.value
  storage_account_id    = azurerm_storage_account.lake.id
  container_access_type = "private"
}

# =====================================================================
# Key Vault
# =====================================================================

resource "azurerm_key_vault" "this" {
  name                          = var.key_vault_name
  resource_group_name           = var.resource_group_name
  location                      = var.location
  tenant_id                     = data.azurerm_client_config.current.tenant_id
  sku_name                      = "standard"
  rbac_authorization_enabled    = true # Azure roles, not access policies
  purge_protection_enabled      = var.key_vault_purge_protection
  soft_delete_retention_days    = 7
  public_network_access_enabled = true

  network_acls {
    default_action = "Deny"
    bypass         = "AzureServices"
    ip_rules       = var.allowed_cidrs
  }

  tags = var.tags
}

# =====================================================================
# Databricks
# =====================================================================

# Managed identity Unity Catalog uses to read/write the data lake.
resource "azurerm_databricks_access_connector" "this" {
  name                = "${var.prefix}-dbac-${var.workload}-001"
  resource_group_name = var.resource_group_name
  location            = var.location

  identity {
    type = "SystemAssigned"
  }

  tags = var.tags
}

resource "azurerm_role_assignment" "connector_lake" {
  scope                = azurerm_storage_account.lake.id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = azurerm_databricks_access_connector.this.identity[0].principal_id
}

resource "azurerm_databricks_workspace" "this" {
  name                        = "${var.prefix}-dbw-${var.workload}-central-001"
  resource_group_name         = var.resource_group_name
  location                    = var.location
  sku                         = "premium"
  managed_resource_group_name = "${var.prefix}-${var.workload}-dbwmanaged-001" # created and locked by Azure

  # Web UI/API reachable over the internet (to be limited to VIRTUS IPs with
  # a workspace IP access list); cluster <-> control plane traffic goes
  # through the back-end private endpoint below.
  public_network_access_enabled         = true
  network_security_group_rules_required = "NoAzureDatabricksRules"

  custom_parameters {
    no_public_ip                                         = true
    virtual_network_id                                   = var.vnet_id
    public_subnet_name                                   = var.databricks_network.host_subnet_name
    private_subnet_name                                  = var.databricks_network.container_subnet_name
    public_subnet_network_security_group_association_id  = var.databricks_network.host_nsg_association_id
    private_subnet_network_security_group_association_id = var.databricks_network.container_nsg_association_id
  }

  tags = var.tags
}

# A new workspace takes a few minutes to register with the Databricks
# control plane; connecting its private endpoint too early fails with
# "Workspace Does Not Exist".
resource "time_sleep" "workspace_ready" {
  create_duration = "5m"

  triggers = {
    workspace_id = azurerm_databricks_workspace.this.id
  }
}

# =====================================================================
# Private endpoints
# =====================================================================

locals {
  private_endpoints = {
    lakedfs = {
      resource_id = azurerm_storage_account.lake.id
      subresource = "dfs"
      dns_zone    = "privatelink.dfs.core.windows.net"
    }
    lakeblob = {
      resource_id = azurerm_storage_account.lake.id
      subresource = "blob"
      dns_zone    = "privatelink.blob.core.windows.net"
    }
    kv = {
      resource_id = azurerm_key_vault.this.id
      subresource = "vault"
      dns_zone    = "privatelink.vaultcore.azure.net"
    }
    dbwbackend = {
      resource_id = time_sleep.workspace_ready.triggers["workspace_id"]
      subresource = "databricks_ui_api"
      dns_zone    = "privatelink.azuredatabricks.net"
    }
  }
}

resource "azurerm_private_endpoint" "this" {
  for_each = local.private_endpoints

  name                          = "${var.prefix}-pep-${var.workload}-${each.key}-001"
  resource_group_name           = var.resource_group_name
  location                      = var.location
  subnet_id                     = var.private_endpoint_subnet_id
  custom_network_interface_name = "${var.prefix}-nic-${var.workload}-pep${each.key}-001"

  private_service_connection {
    name                           = "${var.prefix}-psc-${var.workload}-${each.key}-001"
    private_connection_resource_id = each.value.resource_id
    subresource_names              = [each.value.subresource]
    is_manual_connection           = false
  }

  private_dns_zone_group {
    name                 = "default"
    private_dns_zone_ids = [var.private_dns_zone_ids[each.value.dns_zone]]
  }

  tags = var.tags
}

# =====================================================================
# Admin access
# =====================================================================

resource "azurerm_role_assignment" "admin_kv" {
  for_each = toset(var.admin_object_ids)

  scope                = azurerm_key_vault.this.id
  role_definition_name = "Key Vault Administrator"
  principal_id         = each.value
}

# Contributor on the workspace resource: members are made workspace admins
# the first time they open the workspace.
resource "azurerm_role_assignment" "databricks_admins_workspace" {
  for_each = toset(var.databricks_admin_group_object_ids)

  scope                = azurerm_databricks_workspace.this.id
  role_definition_name = "Contributor"
  principal_id         = each.value
}

resource "azurerm_role_assignment" "admin_reader" {
  for_each = toset(concat(var.admin_object_ids, var.databricks_admin_group_object_ids))

  scope                = var.resource_group_id
  role_definition_name = "Reader"
  principal_id         = each.value
}
