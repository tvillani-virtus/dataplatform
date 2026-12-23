subscription_id = "3e1c8207-886d-46d7-8fbb-eeafede0aa31" # prod
environment     = "prod"
location        = "uksouth"
address_space   = "10.253.0.0/16"

# Admin accounts only (Cyber Essentials A7.6: no elevated rights on day-to-day accounts).
platform_admin_object_ids = [
  "f5b6e6e7-da94-41f7-9e06-69200a8d9043", # adm-tommaso.villani@virtusdatacentres.onmicrosoft.com
]

# Same rights as dev/test (user decision 2026-12-10): engineers manage secrets in prod too.
key_vault_secrets_officer_object_ids = [
  "3d392e63-71c0-40fb-a108-820f9353f0a5", # Data Platform (Production) - Data Engineers
]

# AzureDatabricks enterprise app (app ID 2ff814a6-3304-4ab8-85cb-cd0e6f879c1d):
# Key Vault Secrets User, for Key Vault-backed secret scopes. Same in every
# environment of this tenant.
databricks_first_party_object_id = "041e7fde-bea6-4412-93fd-b89a5b998795"

storage_data_owner_object_ids = [
  "f5b6e6e7-da94-41f7-9e06-69200a8d9043", # adm-tommaso.villani@virtusdatacentres.onmicrosoft.com
]

databricks_admin_group_object_ids = [
  "5368b339-1111-4b76-847c-604d9016d409", # Data Platform (Production) - Databricks Administrators
]

# Enhanced Security and Compliance add-on, same as dev/test (Cyber Essentials
# A4.1.1, A5, A6.4, A8.1). Standards left empty = "None".
# NEVER add CYBER_ESSENTIAL_PLUS: it switches off the AI features we use.
databricks_enhanced_security = {
  compliance_security_profile  = true
  compliance_standards         = []
  enhanced_security_monitoring = true
  automatic_cluster_update     = true
}

# Prod Key Vault: a deleted vault or secret can't be purged during the retention
# period, even by an admin. Can't be switched off once on.
key_vault_purge_protection = true

# Zerobus landing storage (stlanding<env><location>): "Deny" (VIRTUS IPs only) since
# 23 Dec 2026. Databricks routes Zerobus writes through the NCC private endpoints
# (set up by Databricks for the prod workspace; tested 23 Dec 2026: 60 of 60 rows
# written with the firewall closed, all from private addresses), so the firewall
# can stay closed.
# Back to "Allow" if Zerobus writes fail.
landing_network_default_action = "Deny"

# AI catalog storage staiserviceproduksouth (gateway inference tables): the gateway
# writes from Databricks serverless over the public endpoint, not through the NCC.
# Firewall Deny (VIRTUS IPs only); the network security perimeter nsp-central-prod-uksouth,
# in transition ("Learning") mode, lets in what the firewall doesn't: Databricks
# serverless UK South (the gateway) and managed identities in this subscription
# (access connector, Defender scanner). In transition mode the firewall still
# applies too; "Enforced" would replace it with the perimeter's rules alone.
ai_storage_enabled                 = true
ai_network_default_action          = "Deny"
ai_network_security_perimeter_mode = "Learning"

tags = {
  company = "VIRTUS"
  service = "Data Platform"
}
