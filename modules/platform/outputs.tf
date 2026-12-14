output "databricks_workspace_url" {
  value = "https://${azurerm_databricks_workspace.this.workspace_url}"
}

output "databricks_workspace_id" {
  description = "Numeric workspace ID (used by Databricks account-level settings)."
  value       = azurerm_databricks_workspace.this.workspace_id
}

output "databricks_workspace_resource_id" {
  value = azurerm_databricks_workspace.this.id
}

output "access_connector_id" {
  value = azurerm_databricks_access_connector.this.id
}

output "lake_storage_account_name" {
  value = azurerm_storage_account.lake.name
}

output "lake_storage_account_id" {
  value = azurerm_storage_account.lake.id
}

output "landing_storage_account_name" {
  value = azurerm_storage_account.landing.name
}

output "landing_storage_account_id" {
  value = azurerm_storage_account.landing.id
}

output "key_vault_uri" {
  value = azurerm_key_vault.this.vault_uri
}

output "key_vault_id" {
  value = azurerm_key_vault.this.id
}

output "ai_storage_account_name" {
  description = "AI storage account (null if not created)."
  value       = try(azurerm_storage_account.ai[0].name, null)
}

output "ai_storage_account_id" {
  value = try(azurerm_storage_account.ai[0].id, null)
}

output "log_analytics_workspace_id" {
  description = "Log Analytics workspace of the network security perimeter (null if none)."
  value       = try(azurerm_log_analytics_workspace.this[0].id, null)
}
