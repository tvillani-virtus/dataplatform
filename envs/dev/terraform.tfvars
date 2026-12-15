subscription_id = "007e9f5f-f70e-486e-a792-5df4bc882dd8" # dev
environment     = "dev"
location        = "uksouth"
address_space   = "10.251.0.0/16"

# Admin accounts only (Cyber Essentials A7.6: no elevated rights on day-to-day accounts).
platform_admin_object_ids = [
  "f5b6e6e7-da94-41f7-9e06-69200a8d9043", # adm-tommaso.villani@virtusdatacentres.onmicrosoft.com
]

key_vault_secrets_officer_object_ids = [
  "af0cf714-473b-4ed1-8c82-43f43f561f39", # Data Platform (Development) - Data Engineers
]

# AzureDatabricks enterprise app (app ID 2ff814a6-3304-4ab8-85cb-cd0e6f879c1d):
# Key Vault Secrets User, for Key Vault-backed secret scopes. Same in every
# environment of this tenant.
databricks_first_party_object_id = "041e7fde-bea6-4412-93fd-b89a5b998795"

storage_data_owner_object_ids = [
  "f5b6e6e7-da94-41f7-9e06-69200a8d9043", # adm-tommaso.villani@virtusdatacentres.onmicrosoft.com
]

databricks_admin_group_object_ids = [
  "3ce19729-5c13-4138-94d7-8700bee46664", # Data Platform (Development) - Databricks Administrators
]

# Enhanced Security and Compliance add-on, on from day 1 in dev to test it before
# test/prod (Cyber Essentials A4.1.1, A5, A6.4, A8.1). Standards left empty = "None".
# NEVER add CYBER_ESSENTIAL_PLUS: it switches off the AI features we use.
databricks_enhanced_security = {
  compliance_security_profile  = true
  compliance_standards         = []
  enhanced_security_monitoring = true
  automatic_cluster_update     = true
}

# Zerobus landing storage (stlanding<env><location>): "Deny" (VIRTUS IPs only) since
# 15 Dec 2026. In dev, Databricks routes Zerobus writes through the NCC private
# endpoints (set up by Databricks for the dev workspace; tested 15 Dec 2026), so the
# firewall can stay closed. Back to "Allow" if Zerobus writes fail.
landing_network_default_action = "Deny"

tags = {
  company = "VIRTUS"
  service = "Data Platform"
}

# Other environments' storage read privately from here: the prod lake, through
# virtus_lakehouse and virtus_landing (bound read-only to this workspace). Private endpoints in this VNet.
remote_storage_accounts = {
  stdatalakeproduksouth = "/subscriptions/3e1c8207-886d-46d7-8fbb-eeafede0aa31/resourceGroups/rg-central-prod-uksouth/providers/Microsoft.Storage/storageAccounts/stdatalakeproduksouth"
  stlandingproduksouth  = "/subscriptions/3e1c8207-886d-46d7-8fbb-eeafede0aa31/resourceGroups/rg-central-prod-uksouth/providers/Microsoft.Storage/storageAccounts/stlandingproduksouth"
}
