# Copy to terraform.tfvars and fill in. None of these values are secrets.

subscription_id            = "007e9f5f-f70e-486e-a792-5df4bc882dd8" # dev subscription; also holds the state storage for now
location                   = "uksouth"
location_short             = "uks"
resource_group_name        = "muks-vrtdp-dev-tfstate-001"
state_storage_account_name = "muksstvrtdptfstate001" # must be globally unique

# Add the platform service principal's object ID here once it exists,
# then re-run terraform apply.
state_contributor_object_ids = []

# Full control of the state container.
state_owner_object_ids = [
  "6ea0cffb-d4ed-4941-a2dc-e069feaff963", # tommaso.villani@virtusdcs.com
]

tags = {
  company = "VIRTUS"
  service = "Data Platform"
}
