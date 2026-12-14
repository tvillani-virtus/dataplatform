variable "name_suffix" {
  description = "<environment>-<location> at the end of every name, e.g. dev-uksouth."
  type        = string
}

variable "resource_group_name" {
  description = "Resource group the platform is built in."
  type        = string
}

variable "resource_group_id" {
  description = "ID of the same resource group (for role assignments)."
  type        = string
}

variable "location" {
  type = string
}

variable "tags" {
  type    = map(string)
  default = {}
}

# --- Names that must be globally unique ---

variable "lake_storage_account_name" {
  description = "Data lake storage account name (3-24 lowercase letters/numbers)."
  type        = string
}

variable "key_vault_name" {
  description = "Key Vault name (3-24 characters)."
  type        = string
}

variable "databricks_root_storage_account_name" {
  description = "Name of the storage account Azure creates in the Databricks managed resource group for the workspace's own files (3-24 lowercase letters/numbers)."
  type        = string
}

variable "lake_containers" {
  description = "Containers to create in the data lake (names: 3-63 lowercase letters, numbers, hyphens)."
  type        = list(string)
  default     = ["lakehouse", "ai-service"]
}

variable "landing_storage_account_name" {
  description = "Landing storage account for Zerobus Ingest tables (3-24 lowercase letters/numbers)."
  type        = string
}

variable "landing_containers" {
  description = "Containers to create in the landing storage account."
  type        = list(string)
  default     = ["zerobus"]
}

variable "landing_network_default_action" {
  description = <<-EOT
    Firewall default for the landing storage account. Deny = only VIRTUS IPs,
    private endpoints and the access connector. Allow = any network (Entra ID
    sign-in still required): Zerobus Ingest needs this until Databricks
    confirms another way in.
  EOT
  type        = string
  default     = "Deny"

  validation {
    condition     = contains(["Allow", "Deny"], var.landing_network_default_action)
    error_message = "landing_network_default_action must be Allow or Deny."
  }
}

# --- Settings ---

variable "lake_replication_type" {
  description = "Data lake redundancy: LRS for dev; consider GRS for prod."
  type        = string
  default     = "LRS"
}

variable "key_vault_purge_protection" {
  description = "Block permanent deletion of the vault during its soft-delete period. Recommended for prod; off in dev so it can be rebuilt."
  type        = bool
  default     = false
}

variable "databricks_enhanced_security" {
  description = <<-EOT
    Databricks Enhanced Security and Compliance add-on (Cyber Essentials: hardened
    image, antivirus, file integrity monitoring, automatic patching restarts).
    Turning any of it on adds a usage-based charge. The compliance security
    profile is meant to be permanent on a workspace (Databricks support can only
    remove it if the workspace never processed regulated data).
    compliance_standards: leave empty for "None" (profile for its security
    benefits only). This provider doesn't accept the value NONE.
  EOT
  type = object({
    compliance_security_profile  = optional(bool, false)
    compliance_standards         = optional(list(string), [])
    enhanced_security_monitoring = optional(bool, false)
    automatic_cluster_update     = optional(bool, false)
  })
  default = {}

  validation {
    condition     = !contains(var.databricks_enhanced_security.compliance_standards, "CYBER_ESSENTIAL_PLUS")
    error_message = "Don't select the UK Cyber Essentials Plus standard: in UK South it switches off pay-per-token foundation models, ai_query and the AI functions, AI Playground, Knowledge Assistant, Supervisor Agent and most of Genie. Leave compliance_standards empty (None)."
  }

  validation {
    condition = (
      !var.databricks_enhanced_security.compliance_security_profile ||
      (var.databricks_enhanced_security.enhanced_security_monitoring && var.databricks_enhanced_security.automatic_cluster_update)
    )
    error_message = "The compliance security profile requires enhanced_security_monitoring and automatic_cluster_update to be true."
  }

  validation {
    condition     = var.databricks_enhanced_security.compliance_security_profile || length(var.databricks_enhanced_security.compliance_standards) == 0
    error_message = "compliance_standards can only be set when compliance_security_profile is true."
  }
}

# --- Access ---

variable "allowed_cidrs" {
  description = "Public IP ranges allowed through firewalls (CIDR form)."
  type        = list(string)
}

variable "allowed_storage_ip_rules" {
  description = "Same ranges in Azure Storage form (no /32)."
  type        = list(string)
}

variable "databricks_admin_group_object_ids" {
  description = "Entra groups whose members become Databricks workspace admins (Contributor on the workspace resource), plus Reader on the resource group."
  type        = list(string)
  default     = []
}

variable "admin_object_ids" {
  description = "People/groups who administer the platform: Key Vault Administrator, plus Reader on the platform resource group."
  type        = list(string)
  default     = []
}

variable "databricks_first_party_object_id" {
  description = "Object ID, in this tenant, of the AzureDatabricks enterprise application (app ID 2ff814a6-3304-4ab8-85cb-cd0e6f879c1d). Gets Key Vault Secrets User so Key Vault-backed secret scopes work. Null = no role."
  type        = string
  default     = null
}

variable "key_vault_secrets_officer_object_ids" {
  description = "People/groups who manage secrets in the Key Vault: Key Vault Secrets Officer, plus Reader on the vault."
  type        = list(string)
  default     = []
}

# --- Network (from the network module) ---

variable "vnet_id" {
  type = string
}

variable "private_endpoint_subnet_id" {
  type = string
}

variable "private_dns_zone_ids" {
  description = "Map of private DNS zone name => ID."
  type        = map(string)
}

variable "databricks_network" {
  description = "Subnet names and NSG association IDs for the workspace."
  type = object({
    host_subnet_name             = string
    container_subnet_name        = string
    host_nsg_association_id      = string
    container_nsg_association_id = string
  })
}

variable "ai_storage_account_name" {
  description = <<-EOT
    Separate storage account for the AI catalog (Unity Gateway inference tables),
    staiservice<env><location>. null = not created (the AI catalog, if any, uses the
    data lake's ai-service container). Needed because the gateway writes its
    inference tables from Databricks' own service, not through the workspace's
    private endpoints, so it can't reach a storage account whose firewall is Deny.
  EOT
  type        = string
  default     = null
}

variable "ai_containers" {
  description = "Containers to create in the AI storage account."
  type        = list(string)
  default     = ["ai-service"]
}

variable "ai_network_default_action" {
  description = <<-EOT
    Firewall default for the AI storage account. Allow for now (the gateway's
    inference logging needs it), Entra ID sign-in only, no shared keys. Switch to
    Deny once a network security perimeter lets the gateway in.
  EOT
  type        = string
  default     = "Deny"

  validation {
    condition     = contains(["Allow", "Deny"], var.ai_network_default_action)
    error_message = "ai_network_default_action must be Allow or Deny."
  }
}

variable "databricks_serverless_service_tag" {
  description = "Service tag of Databricks serverless in this region, allowed in by the network security perimeter."
  type        = string
  default     = "AzureDatabricksServerless.UKSouth"
}

variable "ai_network_security_perimeter_mode" {
  description = "Network security perimeter around the AI storage account: null (none), Learning (logs only, the firewall decides) or Enforced (the perimeter's rules replace the firewall). Also creates Log Analytics workspace log-central-<env>-<location> for its logs."
  type        = string
  default     = null

  validation {
    condition     = var.ai_network_security_perimeter_mode == null ? true : contains(["Learning", "Enforced"], var.ai_network_security_perimeter_mode)
    error_message = "ai_network_security_perimeter_mode must be null, Learning or Enforced."
  }
}

variable "remote_storage_accounts" {
  description = <<-EOT
    Storage accounts in OTHER environments that this environment's classic
    compute must reach privately (name => resource ID), e.g. the prod data lake
    for dev and test, which read virtus_lakehouse read-only. Gets dfs + blob
    private endpoints in this VNet (registered in this VNet's private DNS zones).
    Access is still decided by Unity Catalog: this environment's access connector
    gets no rights on them.
  EOT
  type        = map(string)
  default     = {}
}
