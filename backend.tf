terraform {
  backend "azurerm" {
    storage_account_name = ""
    container_name       = "tfstate"
    key                  = "hermes-agent/terraform.tfstate"
    use_azuread_auth     = true
  }
}