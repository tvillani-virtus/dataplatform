output "cidrs" {
  description = "All allowed ranges in CIDR form (Key Vault, Databricks IP access lists, NSGs)."
  value       = local.cidrs
}

output "storage_ip_rules" {
  description = "Same ranges in the form Azure Storage accepts: it rejects /31 and /32, so single addresses are given without a prefix."
  value       = [for c in local.cidrs : endswith(c, "/32") ? trimsuffix(c, "/32") : c]
}
