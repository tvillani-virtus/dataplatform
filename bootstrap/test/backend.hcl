subscription_id      = "17bab7a6-32a9-4ab6-b709-07df229cb51c" # test subscription, holds the test state account
resource_group_name  = "rg-tfstate-test-uksouth"
storage_account_name = "sttfstatedptestuksouth"
container_name       = "tfstate"
key                  = "bootstrap.tfstate"
use_azuread_auth     = true
