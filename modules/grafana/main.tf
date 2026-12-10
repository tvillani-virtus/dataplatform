# Azure Managed Grafana, Standard X1.
#
# Grafana Enterprise (needed for the Databricks data source) is NOT set here:
# Microsoft doesn't support changing the Enterprise plan through Terraform/ARM,
# to avoid accidental Marketplace billing. Turn it on in the portal
# (workspace > Settings > Grafana Enterprise), see README "Grafana".
# Terraform doesn't read or change the plan, so applies leave it alone.

resource "azurerm_dashboard_grafana" "this" {
  name                  = var.name
  resource_group_name   = var.resource_group_name
  location              = var.location
  grafana_major_version = "12"
  sku                   = "Standard"
  sku_size              = "X1"

  # People sign in with Entra ID over the public endpoint (Managed Grafana has
  # no IP firewall; access is by the Grafana roles below only).
  public_network_access_enabled = true
  api_key_enabled               = false

  # Fixed outbound IPs, so Databricks (and other firewalls) can allow Grafana
  # in by IP when the workspace IP access list is switched on.
  deterministic_outbound_ip_enabled = true

  zone_redundancy_enabled = false

  identity {
    type = "SystemAssigned"
  }

  tags = var.tags
}

# Read Azure Monitor metrics and logs of everything in the environment's resource group.
resource "azurerm_role_assignment" "monitoring_reader" {
  scope                = var.monitoring_reader_scope
  role_definition_name = "Monitoring Reader"
  principal_id         = azurerm_dashboard_grafana.this.identity[0].principal_id
}

resource "azurerm_role_assignment" "grafana_admin" {
  for_each = toset(var.admin_object_ids)

  scope                = azurerm_dashboard_grafana.this.id
  role_definition_name = "Grafana Admin"
  principal_id         = each.value
}

resource "azurerm_role_assignment" "grafana_editor" {
  for_each = toset(var.editor_object_ids)

  scope                = azurerm_dashboard_grafana.this.id
  role_definition_name = "Grafana Editor"
  principal_id         = each.value
}
