variable "subscription_id" {
  description = "Subscription that holds the Terraform state storage."
  type        = string
}

variable "location" {
  description = "Azure region for the bootstrap resources."
  type        = string
  default     = "uksouth"
}

variable "location_short" {
  description = "Short region code used in resource names."
  type        = string
  default     = "uks"
}

variable "state_storage_account_name" {
  description = "Globally unique name for the Terraform state storage account (3-24 lowercase letters/numbers)."
  type        = string
}

variable "state_contributor_object_ids" {
  description = "Extra Entra object IDs (users, groups, service principals) allowed to read/write state. Whoever runs the bootstrap is always included."
  type        = list(string)
  default     = []
}

variable "state_owner_object_ids" {
  description = "Entra object IDs given full control (Storage Blob Data Owner) of the state container, plus Reader on the storage account so they can open it in the portal."
  type        = list(string)
  default     = []
}

variable "tags" {
  description = "Tags applied to every bootstrap resource."
  type        = map(string)
  default     = {}
}

variable "resource_group_name" {
  description = "Resource group for the Terraform state storage."
  type        = string
}
