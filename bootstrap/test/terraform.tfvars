# None of these values are secrets.

subscription_id            = "17bab7a6-32a9-4ab6-b709-07df229cb51c" # test subscription; holds the test state storage
location                   = "uksouth"
resource_group_name        = "rg-tfstate-test-uksouth"
state_storage_account_name = "sttfstatedptestuksouth" # same pattern as dev (sttfstatedpdevuksouth)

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
