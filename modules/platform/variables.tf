variable "prefix" {
  description = "Company + region prefix used at the start of every name, e.g. muks."
  type        = string
}

variable "workload" {
  description = "Workload + environment part of names, e.g. vrtdp-dev."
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

variable "lake_containers" {
  description = "Containers to create in the data lake (names: 3-63 lowercase letters, numbers, hyphens)."
  type        = list(string)
  default     = ["lakehouse", "ai-service"]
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
