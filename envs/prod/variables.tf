variable "subscription_id" {
  description = "Subscription this environment deploys into."
  type        = string
}

variable "environment" {
  type = string
}

variable "location" {
  type = string
}

variable "address_space" {
  description = "The environment's /16: dev 10.251.0.0/16, test 10.252.0.0/16, prod 10.253.0.0/16."
  type        = string
}

variable "platform_admin_object_ids" {
  description = "Entra object IDs of platform administrators (Key Vault Administrator + Reader on platform resource groups)."
  type        = list(string)
  default     = []
}

variable "key_vault_secrets_officer_object_ids" {
  description = "Entra groups/users who manage secrets in the Key Vault (Key Vault Secrets Officer)."
  type        = list(string)
  default     = []
}

variable "databricks_first_party_object_id" {
  description = "Object ID of the AzureDatabricks enterprise application in this tenant (for Key Vault-backed secret scopes)."
  type        = string
  default     = null
}

variable "databricks_admin_group_object_ids" {
  description = "Entra groups whose members become Databricks workspace admins."
  type        = list(string)
  default     = []
}

variable "storage_data_owner_object_ids" {
  description = "Users/groups given Storage Blob Data Owner on the environment's resource group."
  type        = list(string)
  default     = []
}

variable "databricks_enhanced_security" {
  description = "Databricks Enhanced Security and Compliance add-on; see modules/platform/variables.tf."
  type = object({
    compliance_security_profile  = optional(bool, false)
    compliance_standards         = optional(list(string), [])
    enhanced_security_monitoring = optional(bool, false)
    automatic_cluster_update     = optional(bool, false)
  })
  default = {}
}

variable "landing_network_default_action" {
  description = "Firewall default (Allow/Deny) for the Zerobus landing storage account; see modules/platform/variables.tf."
  type        = string
  default     = "Deny"
}

variable "temporary_allowed_ips" {
  description = <<-EOT
    Single public IPs (no /32) to allow through the service firewalls for one
    session only, e.g. when working from a connection outside the VIRTUS ranges.
    Never put this in terraform.tfvars: pass it on the command line,
      terraform plan "-var=temporary_allowed_ips=[\"x.x.x.x\"]" -out=tfplan
    and remove it afterwards with a plan/apply without it.
  EOT
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for ip in var.temporary_allowed_ips : can(regex("^\\d{1,3}(\\.\\d{1,3}){3}$", ip))])
    error_message = "temporary_allowed_ips takes single IPv4 addresses without /32."
  }
}

variable "tags" {
  type    = map(string)
  default = {}
}

variable "ai_storage_enabled" {
  description = "Create the AI storage account staiservice<env><location> for the AI catalog (prod only: models are served from prod)."
  type        = bool
  default     = false
}

variable "ai_network_default_action" {
  description = "Firewall default for the AI storage account: Allow until a network security perimeter lets the gateway in; see modules/platform/variables.tf."
  type        = string
  default     = "Allow"
}

variable "ai_network_security_perimeter_mode" {
  description = "Network security perimeter around the AI storage account: null (none), Learning or Enforced; see modules/platform/variables.tf."
  type        = string
  default     = null
}

variable "key_vault_purge_protection" {
  description = "Key Vault purge protection: on in prod (can't be switched off once on), off in dev/test so they can be rebuilt."
  type        = bool
  default     = false
}

variable "remote_storage_accounts" {
  description = "Other environments' storage accounts to reach privately (name => resource ID), e.g. the prod lake from dev/test; see modules/platform/variables.tf."
  type        = map(string)
  default     = {}
}
