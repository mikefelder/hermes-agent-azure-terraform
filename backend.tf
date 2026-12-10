terraform {
  backend "azurerm" {
    resource_group_name  = "tfstate-rg"
    storage_account_name = "satfstate58fbd60142ea"
    container_name       = "tfstate"
    key                  = "hermes-agent-azure-terraform/terraform.tfstate"
    use_azuread_auth     = true
  }
}