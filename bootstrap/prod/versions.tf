terraform {
  required_version = ">= 1.9"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.0"
    }
  }

  # First run (the state account doesn't exist yet): create backend_override.tf with
  #   terraform { backend "local" {} }
  # (gitignored), init + apply, then delete it and run
  #   terraform init -migrate-state "-backend-config=backend.hcl"
  # to move the local state into the new account. Values come from backend.hcl.
  backend "azurerm" {}
}

provider "azurerm" {
  features {}

  subscription_id     = var.subscription_id
  storage_use_azuread = true # shared keys are disabled on the state account
}
