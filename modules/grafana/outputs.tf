output "id" {
  value = azurerm_dashboard_grafana.this.id
}

output "name" {
  value = azurerm_dashboard_grafana.this.name
}

output "endpoint" {
  value = azurerm_dashboard_grafana.this.endpoint
}

output "outbound_ips" {
  description = "Fixed outbound IPs (deterministic_outbound_ip_enabled), to allow Grafana through firewalls."
  value       = azurerm_dashboard_grafana.this.outbound_ip
}

output "principal_id" {
  description = "Object ID of Grafana's managed identity."
  value       = azurerm_dashboard_grafana.this.identity[0].principal_id
}
