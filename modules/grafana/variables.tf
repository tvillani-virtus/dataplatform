variable "name" {
  description = "Workspace name, max 23 characters: amg-dp-<env>-<location>."
  type        = string

  validation {
    condition     = length(var.name) <= 23
    error_message = "Azure Managed Grafana names are at most 23 characters."
  }
}

variable "resource_group_name" {
  type = string
}

variable "location" {
  type = string
}

variable "tags" {
  type    = map(string)
  default = {}
}

variable "monitoring_reader_scope" {
  description = "Scope (resource group ID) where Grafana's managed identity gets Monitoring Reader, for Azure Monitor metrics and logs."
  type        = string
}

variable "admin_object_ids" {
  description = "Users/groups who get the Grafana Admin role (manage data sources, users, everything)."
  type        = list(string)
  default     = []
}

variable "editor_object_ids" {
  description = "Users/groups who get the Grafana Editor role (create and edit dashboards)."
  type        = list(string)
  default     = []
}
