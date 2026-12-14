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
# Landing storage (Zerobus Ingest only)
# =====================================================================

# Zerobus Ingest can't write to storage secured through a private endpoint
# and only writes managed tables, so its tables live in this separate account
# and the main lake keeps its deny-by-default firewall. Pipelines copy the
# data on into the lake. Nothing else goes in here.
# Same hardening as the lake (Entra ID only, no shared keys, no public blobs),
# but its firewall default is a variable: Zerobus needs it open until
# Databricks confirms another way in (e.g. a network security perimeter).
resource "azurerm_storage_account" "landing" {
  name                            = var.landing_storage_account_name
  resource_group_name             = var.resource_group_name
  location                        = var.location
  account_kind                    = "StorageV2"
  account_tier                    = "Standard"
  account_replication_type        = var.lake_replication_type
  is_hns_enabled                  = true
  min_tls_version                 = "TLS1_2"
  shared_access_key_enabled       = false
  default_to_oauth_authentication = true
  allow_nested_items_to_be_public = false
  local_user_enabled              = false
  public_network_access_enabled   = true

  network_rules {
    default_action = var.landing_network_default_action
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
    # As for the lake: Defender for Cloud adds its own rule here.
    ignore_changes = [network_rules[0].private_link_access]
  }
}

#   zerobus - managed storage of the landing catalog (Zerobus target tables)
resource "azurerm_storage_container" "landing" {
  for_each = toset(var.landing_containers)

  name                  = each.value
  storage_account_id    = azurerm_storage_account.landing.id
  container_access_type = "private"
}

# =====================================================================
# AI storage (Unity Gateway inference tables), optional
# =====================================================================

# Same hardening as the landing account (Entra ID only, no shared keys, no
# public containers). The gateway writes the inference tables from Databricks'
# own service, not through the workspace's private endpoints, so this account's
# firewall default is a variable: Allow until a network security perimeter lets
# the gateway in (then Deny). Created only when ai_storage_account_name is set.
resource "azurerm_storage_account" "ai" {
  count = var.ai_storage_account_name == null ? 0 : 1

  name                            = var.ai_storage_account_name
  resource_group_name             = var.resource_group_name
  location                        = var.location
  account_kind                    = "StorageV2"
  account_tier                    = "Standard"
  account_replication_type        = var.lake_replication_type
  is_hns_enabled                  = true
  min_tls_version                 = "TLS1_2"
  shared_access_key_enabled       = false
  default_to_oauth_authentication = true
  allow_nested_items_to_be_public = false
  local_user_enabled              = false
  public_network_access_enabled   = true

  network_rules {
    default_action = var.ai_network_default_action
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
    # As for the lake: Defender for Cloud adds its own rule here.
    ignore_changes = [network_rules[0].private_link_access]
  }
}

#   ai-service - managed storage of the AI catalog
resource "azurerm_storage_container" "ai" {
  for_each = var.ai_storage_account_name == null ? toset([]) : toset(var.ai_containers)

  name                  = each.value
  storage_account_id    = azurerm_storage_account.ai[0].id
  container_access_type = "private"
}

# Network security perimeter around the AI storage account, so its firewall can
# be closed while the gateway still writes the inference tables. Off unless
# ai_network_security_perimeter_mode is set:
#   Learning - the storage firewall still decides; the perimeter only logs what
#              it would allow or deny (to Log Analytics), to find the rules needed
#   Enforced - the perimeter's rules replace the storage firewall for public traffic
# Private endpoint traffic (classic compute, the serverless NCC) isn't affected.
locals {
  ai_nsp = var.ai_storage_account_name != null && var.ai_network_security_perimeter_mode != null
}

resource "azurerm_log_analytics_workspace" "this" {
  count = local.ai_nsp ? 1 : 0

  name                = "log-central-${var.name_suffix}"
  resource_group_name = var.resource_group_name
  location            = var.location
  sku                 = "PerGB2018"
  retention_in_days   = 30

  tags = var.tags
}

resource "azurerm_network_security_perimeter" "this" {
  count = local.ai_nsp ? 1 : 0

  name                = "nsp-central-${var.name_suffix}"
  resource_group_name = var.resource_group_name
  location            = var.location

  tags = var.tags
}

resource "azurerm_network_security_perimeter_profile" "ai" {
  count = local.ai_nsp ? 1 : 0

  name                          = "ai-service"
  network_security_perimeter_id = azurerm_network_security_perimeter.this[0].id
}

# People: the same VIRTUS IP ranges as the storage firewall.
resource "azurerm_network_security_perimeter_access_rule" "ai_allowed_ips" {
  count = local.ai_nsp ? 1 : 0

  name                                  = "allow-virtus-ips"
  network_security_perimeter_profile_id = azurerm_network_security_perimeter_profile.ai[0].id
  direction                             = "Inbound"
  address_prefixes                      = var.allowed_cidrs
}

# Managed identities in this subscription: the access connector (user delegation
# keys, queues) and the Defender for Storage malware scanner (seen 10 Dec 2026).
resource "azurerm_network_security_perimeter_access_rule" "ai_subscription" {
  count = local.ai_nsp ? 1 : 0

  name                                  = "allow-platform-subscription"
  network_security_perimeter_profile_id = azurerm_network_security_perimeter_profile.ai[0].id
  direction                             = "Inbound"
  subscription_ids                      = ["/subscriptions/${data.azurerm_client_config.current.subscription_id}"]
}

# Databricks serverless in this region: the gateway writes the inference tables
# from here over the public endpoint (seen 10 Dec 2026: PutBlob from 51.140.90.9,
# in AzureDatabricksServerless.UKSouth), not through the NCC. Databricks
# recommends the same rule for Zerobus. Covers all Databricks serverless in the
# region, not only ours: Entra ID + Unity Catalog credentials remain the real
# control.
resource "azurerm_network_security_perimeter_access_rule" "ai_databricks_serverless" {
  count = local.ai_nsp ? 1 : 0

  name                                  = "allow-databricks-serverless"
  network_security_perimeter_profile_id = azurerm_network_security_perimeter_profile.ai[0].id
  direction                             = "Inbound"
  service_tags                          = [var.databricks_serverless_service_tag]
}

resource "azurerm_network_security_perimeter_association" "ai" {
  count = local.ai_nsp ? 1 : 0

  name                                  = var.ai_storage_account_name
  network_security_perimeter_profile_id = azurerm_network_security_perimeter_profile.ai[0].id
  resource_id                           = azurerm_storage_account.ai[0].id
  access_mode                           = var.ai_network_security_perimeter_mode
}

resource "azurerm_monitor_diagnostic_setting" "nsp" {
  count = local.ai_nsp ? 1 : 0

  name                       = "to-${azurerm_log_analytics_workspace.this[0].name}"
  target_resource_id         = azurerm_network_security_perimeter.this[0].id
  log_analytics_workspace_id = azurerm_log_analytics_workspace.this[0].id

  enabled_log {
    category_group = "allLogs"
  }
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
  name                = "dbac-central-${var.name_suffix}"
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

resource "azurerm_role_assignment" "connector_landing" {
  scope                = azurerm_storage_account.landing.id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = azurerm_databricks_access_connector.this.identity[0].principal_id
}

resource "azurerm_role_assignment" "connector_ai" {
  count = var.ai_storage_account_name == null ? 0 : 1

  scope                = azurerm_storage_account.ai[0].id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = azurerm_databricks_access_connector.this.identity[0].principal_id
}

resource "azurerm_databricks_workspace" "this" {
  name                        = "dbw-central-${var.name_suffix}"
  resource_group_name         = var.resource_group_name
  location                    = var.location
  sku                         = "premium"
  managed_resource_group_name = "rg-dbwmanaged-${var.name_suffix}" # created and locked by Azure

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

    # Workspace's own storage account, in the managed resource group (Azure
    # would otherwise name it dbstorage<random>).
    storage_account_name = var.databricks_root_storage_account_name
  }

  # Enhanced Security and Compliance add-on (see the variable for details).
  # Cluster VM sizes must support Azure virtual network encryption when the
  # compliance security profile is on: the cluster policies enforce that.
  dynamic "enhanced_security_compliance" {
    for_each = anytrue([
      var.databricks_enhanced_security.compliance_security_profile,
      var.databricks_enhanced_security.enhanced_security_monitoring,
      var.databricks_enhanced_security.automatic_cluster_update,
    ]) ? [var.databricks_enhanced_security] : []

    content {
      compliance_security_profile_enabled   = enhanced_security_compliance.value.compliance_security_profile
      compliance_security_profile_standards = length(enhanced_security_compliance.value.compliance_standards) > 0 ? enhanced_security_compliance.value.compliance_standards : null
      enhanced_security_monitoring_enabled  = enhanced_security_compliance.value.enhanced_security_monitoring
      automatic_cluster_update_enabled      = enhanced_security_compliance.value.automatic_cluster_update
    }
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

# Named after the resource they connect to: <resource>[-<service>]-pep, with
# the network interface <endpoint>-nic.
locals {
  # Classic compute reaches the AI account privately too (the gateway's logging
  # doesn't use these).
  ai_private_endpoints = var.ai_storage_account_name == null ? {} : {
    aidfs = {
      name        = "${var.ai_storage_account_name}-dfs-pep"
      resource_id = azurerm_storage_account.ai[0].id
      subresource = "dfs"
      dns_zone    = "privatelink.dfs.core.windows.net"
    }
    aiblob = {
      name        = "${var.ai_storage_account_name}-blob-pep"
      resource_id = azurerm_storage_account.ai[0].id
      subresource = "blob"
      dns_zone    = "privatelink.blob.core.windows.net"
    }
  }

  # Other environments' storage this environment reads privately (e.g. the prod
  # lake from dev/test): <account>-dfs-pep / <account>-blob-pep in this VNet.
  # Auto-approved when whoever applies also has rights on the target account.
  remote_private_endpoints = merge({}, [
    for name, id in var.remote_storage_accounts : {
      "remote-${name}-dfs" = {
        name        = "${name}-dfs-pep"
        resource_id = id
        subresource = "dfs"
        dns_zone    = "privatelink.dfs.core.windows.net"
      }
      "remote-${name}-blob" = {
        name        = "${name}-blob-pep"
        resource_id = id
        subresource = "blob"
        dns_zone    = "privatelink.blob.core.windows.net"
      }
    }
  ]...)

  private_endpoints = merge(local.ai_private_endpoints, local.remote_private_endpoints, {
    lakedfs = {
      name        = "${var.lake_storage_account_name}-dfs-pep"
      resource_id = azurerm_storage_account.lake.id
      subresource = "dfs"
      dns_zone    = "privatelink.dfs.core.windows.net"
    }
    lakeblob = {
      name        = "${var.lake_storage_account_name}-blob-pep"
      resource_id = azurerm_storage_account.lake.id
      subresource = "blob"
      dns_zone    = "privatelink.blob.core.windows.net"
    }
    # Classic compute reaches the landing account privately too (Zerobus
    # itself doesn't use these).
    landingdfs = {
      name        = "${var.landing_storage_account_name}-dfs-pep"
      resource_id = azurerm_storage_account.landing.id
      subresource = "dfs"
      dns_zone    = "privatelink.dfs.core.windows.net"
    }
    landingblob = {
      name        = "${var.landing_storage_account_name}-blob-pep"
      resource_id = azurerm_storage_account.landing.id
      subresource = "blob"
      dns_zone    = "privatelink.blob.core.windows.net"
    }
    kv = {
      name        = "${var.key_vault_name}-pep"
      resource_id = azurerm_key_vault.this.id
      subresource = "vault"
      dns_zone    = "privatelink.vaultcore.azure.net"
    }
    dbwbackend = {
      name        = "${azurerm_databricks_workspace.this.name}-pep"
      resource_id = time_sleep.workspace_ready.triggers["workspace_id"]
      subresource = "databricks_ui_api"
      dns_zone    = "privatelink.azuredatabricks.net"
    }
  })
}

resource "azurerm_private_endpoint" "this" {
  for_each = local.private_endpoints

  name                          = each.value.name
  resource_group_name           = var.resource_group_name
  location                      = var.location
  subnet_id                     = var.private_endpoint_subnet_id
  custom_network_interface_name = "${each.value.name}-nic"

  private_service_connection {
    name                           = "${each.value.name}-connection"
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

# Secret managers: add, read, update and delete secrets (not keys, certificates
# or access). Reader on the vault so they can find it in the Azure portal.
resource "azurerm_role_assignment" "kv_secrets_officer" {
  for_each = toset(var.key_vault_secrets_officer_object_ids)

  scope                = azurerm_key_vault.this.id
  role_definition_name = "Key Vault Secrets Officer"
  principal_id         = each.value
}

# Databricks reads Key Vault-backed secret scopes as its first-party app
# "AzureDatabricks" (app ID 2ff814a6-3304-4ab8-85cb-cd0e6f879c1d).
resource "azurerm_role_assignment" "kv_databricks_secret_scopes" {
  count = var.databricks_first_party_object_id == null ? 0 : 1

  scope                = azurerm_key_vault.this.id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = var.databricks_first_party_object_id
}

resource "azurerm_role_assignment" "kv_secrets_officer_reader" {
  for_each = toset(var.key_vault_secrets_officer_object_ids)

  scope                = azurerm_key_vault.this.id
  role_definition_name = "Reader"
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
