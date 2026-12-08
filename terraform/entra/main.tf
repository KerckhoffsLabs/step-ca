# The step-intune bridge's Entra app (docs/intune.md, "Before you start"): it validates SCEP
# challenges with Intune, reports issued certificates, and carries out Intune's revocation
# requests. The revocation CronJob uses the same app.
#
# The client secret isn't managed here, so it's never in Terraform's state: create it with the
# Azure CLI when you create the bridge's Secret (docs/intune.md, step 3).

resource "azuread_application" "step_intune" {
  display_name     = var.app_name
  sign_in_audience = "AzureADMyOrg"
  owners           = [data.azuread_client_config.current.object_id]

  required_resource_access {
    resource_app_id = local.intune_api_app_id
    resource_access {
      id   = local.scep_challenge_provider
      type = "Role"
    }
  }

  required_resource_access {
    resource_app_id = local.graph_app_id
    resource_access {
      id   = local.application_read_all
      type = "Role"
    }
  }
}

resource "azuread_service_principal" "step_intune" {
  client_id = azuread_application.step_intune.client_id
  owners    = [data.azuread_client_config.current.object_id]
}

# Admin consent: the two application permissions, granted to the app's service principal.
resource "azuread_app_role_assignment" "scep_challenge_provider" {
  principal_object_id = azuread_service_principal.step_intune.object_id
  resource_object_id  = data.azuread_service_principal.intune_api.object_id
  app_role_id         = local.scep_challenge_provider
}

resource "azuread_app_role_assignment" "application_read_all" {
  principal_object_id = azuread_service_principal.step_intune.object_id
  resource_object_id  = data.azuread_service_principal.graph.object_id
  app_role_id         = local.application_read_all
}
