subscription_id      = "3e1c8207-886d-46d7-8fbb-eeafede0aa31" # prod subscription, holds the prod state account
resource_group_name  = "rg-tfstate-prod-uksouth"
storage_account_name = "sttfstatedpproduksouth"
container_name       = "tfstate"
key                  = "bootstrap.tfstate"
use_azuread_auth     = true
