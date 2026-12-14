output "vnet_id" {
  value = module.network.vnet_id
}

output "databricks_network" {
  value = module.network.databricks
}

output "databricks_workspace_url" {
  value = module.platform.databricks_workspace_url
}

output "databricks_workspace_id" {
  value = module.platform.databricks_workspace_id
}

output "access_connector_id" {
  value = module.platform.access_connector_id
}

output "lake_storage_account_name" {
  value = module.platform.lake_storage_account_name
}

output "lake_storage_account_id" {
  value = module.platform.lake_storage_account_id
}

output "landing_storage_account_name" {
  value = module.platform.landing_storage_account_name
}

output "landing_storage_account_id" {
  value = module.platform.landing_storage_account_id
}

output "location" {
  value = var.location
}

output "name_suffix" {
  description = "<environment>-<location> at the end of resource names, e.g. dev-uksouth."
  value       = local.name_suffix
}

output "key_vault_uri" {
  value = module.platform.key_vault_uri
}

output "ai_storage_account_name" {
  value = module.platform.ai_storage_account_name
}

output "ai_storage_account_id" {
  value = module.platform.ai_storage_account_id
}

output "remote_storage_account_ids" {
  description = "Other environments' storage accounts this one reaches privately (setup-serverless-ncc.ps1 adds NCC rules for them too)."
  value       = values(var.remote_storage_accounts)
}

output "log_analytics_workspace_id" {
  value = module.platform.log_analytics_workspace_id
}
