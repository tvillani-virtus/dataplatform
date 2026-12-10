# None of these values are secrets.

subscription_id            = "3e1c8207-886d-46d7-8fbb-eeafede0aa31" # prod subscription; holds the prod state storage
location                   = "uksouth"
resource_group_name        = "rg-tfstate-prod-uksouth"
state_storage_account_name = "sttfstatedpproduksouth" # same pattern as dev (sttfstatedpdevuksouth)

# Add the platform service principal's object ID here once it exists,
# then re-run terraform apply.
state_contributor_object_ids = []

# Full control of the state container.
# Admin accounts only (Cyber Essentials A7.6). Whoever runs the bootstrap
# (adm account) already gets read/write through state_contributor.
state_owner_object_ids = []

tags = {
  company = "VIRTUS"
  service = "Data Platform"
}
