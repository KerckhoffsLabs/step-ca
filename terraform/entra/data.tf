data "azuread_client_config" "current" {}

data "azuread_service_principal" "intune_api" {
  client_id = local.intune_api_app_id
}

data "azuread_service_principal" "graph" {
  client_id = local.graph_app_id
}
