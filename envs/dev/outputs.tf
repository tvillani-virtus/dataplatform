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

output "location" {
  value = var.location
}

output "name_prefix" {
  description = "Prefix used at the start of resource names, e.g. muks."
  value       = local.prefix
}

output "key_vault_uri" {
  value = module.platform.key_vault_uri
}
