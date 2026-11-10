locals {
  # Flatten the workspace map into one entry per subnet.
  databricks_subnets = merge([
    for ws, cfg in var.databricks_subnets : {
      "${ws}-host"      = { workspace = ws, role = "host", cidr = cfg.host_cidr }
      "${ws}-container" = { workspace = ws, role = "container", cidr = cfg.container_cidr }
    }
  ]...)
}

resource "azurerm_virtual_network" "this" {
  name                = "${var.prefix}-vnet-${var.workload}-central-001"
  location            = var.location
  resource_group_name = var.resource_group_name
  address_space       = [var.address_space]
  tags                = var.tags
}

# --- Private endpoints ---

resource "azurerm_network_security_group" "private_endpoints" {
  name                = "${var.prefix}-nsg-${var.workload}-privend-001"
  location            = var.location
  resource_group_name = var.resource_group_name
  tags                = var.tags
}

resource "azurerm_subnet" "private_endpoints" {
  name                              = "${var.prefix}-snet-${var.workload}-privend-001"
  resource_group_name               = var.resource_group_name
  virtual_network_name              = azurerm_virtual_network.this.name
  address_prefixes                  = [var.private_endpoint_subnet_cidr]
  private_endpoint_network_policies = "Enabled"
  default_outbound_access_enabled   = false
}

resource "azurerm_subnet_network_security_group_association" "private_endpoints" {
  subnet_id                 = azurerm_subnet.private_endpoints.id
  network_security_group_id = azurerm_network_security_group.private_endpoints.id
}

# --- Databricks (VNet injection, no public IPs on cluster nodes) ---

# Databricks adds the rules it needs to these NSGs itself.
resource "azurerm_network_security_group" "databricks" {
  for_each = var.databricks_subnets

  name                = "${var.prefix}-nsg-${var.workload}-dbw${each.key}-001"
  location            = var.location
  resource_group_name = var.resource_group_name
  tags                = var.tags
}

resource "azurerm_subnet" "databricks" {
  for_each = local.databricks_subnets

  name                            = "${var.prefix}-snet-${var.workload}-dbw${each.value.workspace}${each.value.role}-001"
  resource_group_name             = var.resource_group_name
  virtual_network_name            = azurerm_virtual_network.this.name
  address_prefixes                = [each.value.cidr]
  default_outbound_access_enabled = false

  delegation {
    name = "databricks"

    service_delegation {
      name = "Microsoft.Databricks/workspaces"
      actions = [
        "Microsoft.Network/virtualNetworks/subnets/join/action",
        "Microsoft.Network/virtualNetworks/subnets/prepareNetworkPolicies/action",
        "Microsoft.Network/virtualNetworks/subnets/unprepareNetworkPolicies/action",
      ]
    }
  }
}

resource "azurerm_subnet_network_security_group_association" "databricks" {
  for_each = local.databricks_subnets

  subnet_id                 = azurerm_subnet.databricks[each.key].id
  network_security_group_id = azurerm_network_security_group.databricks[each.value.workspace].id
}

# --- Outbound internet for cluster nodes (they have no public IPs) ---

# Non-zonal, to match the non-zonal NAT gateway.
resource "azurerm_public_ip" "nat" {
  name                = "${var.prefix}-pip-${var.workload}-nat-001"
  location            = var.location
  resource_group_name = var.resource_group_name
  allocation_method   = "Static"
  sku                 = "Standard"
  tags                = var.tags
}

resource "azurerm_nat_gateway" "this" {
  name                = "${var.prefix}-ng-${var.workload}-001"
  location            = var.location
  resource_group_name = var.resource_group_name
  sku_name            = "Standard"
  tags                = var.tags
}

resource "azurerm_nat_gateway_public_ip_association" "this" {
  nat_gateway_id       = azurerm_nat_gateway.this.id
  public_ip_address_id = azurerm_public_ip.nat.id
}

resource "azurerm_subnet_nat_gateway_association" "databricks" {
  for_each = local.databricks_subnets

  subnet_id      = azurerm_subnet.databricks[each.key].id
  nat_gateway_id = azurerm_nat_gateway.this.id
}

# --- Private DNS ---

resource "azurerm_private_dns_zone" "this" {
  for_each = var.private_dns_zones

  name                = each.value
  resource_group_name = var.resource_group_name
  tags                = var.tags
}

resource "azurerm_private_dns_zone_virtual_network_link" "this" {
  for_each = var.private_dns_zones

  name                  = "link-${azurerm_virtual_network.this.name}"
  resource_group_name   = var.resource_group_name
  private_dns_zone_name = azurerm_private_dns_zone.this[each.key].name
  virtual_network_id    = azurerm_virtual_network.this.id
  registration_enabled  = false
  tags                  = var.tags
}
