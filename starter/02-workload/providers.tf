terraform {
  required_version = ">= 1.9"
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.0"
    }
  }
  # Filled in at init by the pipeline (-backend-config): state account, project container, layer key.
  # Authentication comes from ARM_USE_OIDC / ARM_USE_AZUREAD in the workflow; no keys anywhere.
  backend "azurerm" {}
}

provider "azurerm" {
  features {}
  storage_use_azuread = true
}
