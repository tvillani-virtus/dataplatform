subscription_id = "17bab7a6-32a9-4ab6-b709-07df229cb51c" # test
environment     = "test"
location        = "uksouth"
address_space   = "10.252.0.0/16"

# Admin accounts only (Cyber Essentials A7.6: no elevated rights on day-to-day accounts).
platform_admin_object_ids = [
  "f5b6e6e7-da94-41f7-9e06-69200a8d9043", # adm-tommaso.villani@virtusdatacentres.onmicrosoft.com
]

# Same rights as dev (user decision 2026-12-10): engineers manage secrets in test too.
key_vault_secrets_officer_object_ids = [
  "692d3ee5-3735-4425-bce5-b76692c99ae1", # Data Platform (Test) - Data Engineers
]

# AzureDatabricks enterprise app (app ID 2ff814a6-3304-4ab8-85cb-cd0e6f879c1d):
# Key Vault Secrets User, for Key Vault-backed secret scopes. Same in every
# environment of this tenant.
databricks_first_party_object_id = "041e7fde-bea6-4412-93fd-b89a5b998795"

storage_data_owner_object_ids = [
  "f5b6e6e7-da94-41f7-9e06-69200a8d9043", # adm-tommaso.villani@virtusdatacentres.onmicrosoft.com
]

databricks_admin_group_object_ids = [
  "1cd1e229-9f56-4d51-aa2c-52cdc45afc38", # Data Platform (Test) - Databricks Administrators
]

# Enhanced Security and Compliance add-on, same as dev (Cyber Essentials A4.1.1,
# A5, A6.4, A8.1). Standards left empty = "None".
# NEVER add CYBER_ESSENTIAL_PLUS: it switches off the AI features we use.
databricks_enhanced_security = {
  compliance_security_profile  = true
  compliance_standards         = []
  enhanced_security_monitoring = true
  automatic_cluster_update     = true
}

# Zerobus landing storage (stlanding<env><location>): "Deny" (VIRTUS IPs only) since
# 22 Dec 2026. Databricks routes Zerobus writes through the NCC private endpoints
# (set up by Databricks for the test workspace on 22 Dec 2026; proven in dev,
# test-workspace write check pending an enabled test service principal), so the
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
