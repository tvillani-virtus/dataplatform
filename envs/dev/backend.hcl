# Must match the bootstrap outputs.
subscription_id      = "007e9f5f-f70e-486e-a792-5df4bc882dd8" # subscription holding the state account
resource_group_name  = "rg-tfstate-dev-uksouth"
storage_account_name = "sttfstatedpdevuksouth"
container_name       = "tfstate"
key                  = "dev.tfstate"
use_azuread_auth     = true
