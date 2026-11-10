terraform {
  required_version = ">= 1.9"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.0"
    }
  }

  # First run: comment out the backend block (state stays local), apply,
  # then restore it and run terraform init -migrate-state. Values come from backend.hcl.
  backend "azurerm" {}
}

provider "azurerm" {
  features {}

  subscription_id     = var.subscription_id
  storage_use_azuread = true # shared keys are disabled on the state account
}
