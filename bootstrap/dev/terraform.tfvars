# Copy to terraform.tfvars and fill in. None of these values are secrets.

subscription_id            = "007e9f5f-f70e-486e-a792-5df4bc882dd8" # dev subscription; also holds the state storage for now
location                   = "uksouth"
resource_group_name        = "rg-tfstate-dev-uksouth"
state_storage_account_name = "sttfstatedpdevuksouth" # must be globally unique (sttfstatedevuksouth is taken)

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
