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

variable "location_short" {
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

variable "databricks_admin_group_object_ids" {
  description = "Entra groups whose members become Databricks workspace admins."
  type        = list(string)
  default     = []
}

variable "storage_data_owner_object_ids" {
  description = "Users/groups given Storage Blob Data Owner on the whole subscription."
  type        = list(string)
  default     = []
}

variable "tags" {
  type    = map(string)
  default = {}
}
