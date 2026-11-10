output "vnet_id" {
  value = azurerm_virtual_network.this.id
}

output "vnet_name" {
  value = azurerm_virtual_network.this.name
}

output "private_endpoint_subnet_id" {
  value = azurerm_subnet.private_endpoints.id
}

output "databricks" {
  description = "Per workspace: subnet names and NSG association IDs, as the Databricks workspace resource expects them."
  value = {
    for ws in keys(var.databricks_subnets) : ws => {
      host_subnet_name             = azurerm_subnet.databricks["${ws}-host"].name
      container_subnet_name        = azurerm_subnet.databricks["${ws}-container"].name
      host_nsg_association_id      = azurerm_subnet_network_security_group_association.databricks["${ws}-host"].id
      container_nsg_association_id = azurerm_subnet_network_security_group_association.databricks["${ws}-container"].id
    }
  }
}

output "private_dns_zone_ids" {
  value = { for k, z in azurerm_private_dns_zone.this : k => z.id }
}
