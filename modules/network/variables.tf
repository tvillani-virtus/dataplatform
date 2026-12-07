variable "name_suffix" {
  description = "<environment>-<location> at the end of every name, e.g. dev-uksouth."
  type        = string
}

variable "location" {
  type = string
}

variable "resource_group_name" {
  type = string
}

variable "address_space" {
  description = "Address space for the environment's virtual network, e.g. 10.251.0.0/16."
  type        = string
}

variable "private_endpoint_subnet_cidr" {
  description = "Subnet that holds all private endpoints."
  type        = string
}

variable "databricks_subnets" {
  description = "One host/container subnet pair per Databricks workspace, keyed by workspace short name."
  type = map(object({
    host_cidr      = string
    container_cidr = string
  }))
}

variable "private_dns_zones" {
  description = "Private DNS zones to create and link to the virtual network."
  type        = set(string)
  default = [
    "privatelink.azuredatabricks.net",
    "privatelink.dfs.core.windows.net",
    "privatelink.blob.core.windows.net",
    "privatelink.vaultcore.azure.net",
  ]
}

variable "tags" {
  type    = map(string)
  default = {}
}
