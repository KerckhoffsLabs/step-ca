# Tests against a mocked Entra provider: `terraform test` from this directory. `apply` runs only
# against the mock, so the IDs Entra assigns are known to the assertions.

mock_provider "azuread" {
  # Entra's IDs are UUIDs, which the provider checks.
  mock_resource "azuread_application" {
    defaults = {
      client_id = "00000000-0000-0000-0000-00000000cccc"
    }
  }
  mock_resource "azuread_service_principal" {
    defaults = {
      object_id = "00000000-0000-0000-0000-00000000dddd"
    }
  }
  override_data {
    target = data.azuread_client_config.current
    values = {
      tenant_id = "00000000-0000-0000-0000-00000000aaaa"
      object_id = "00000000-0000-0000-0000-00000000bbbb"
    }
  }
  override_data {
    target = data.azuread_service_principal.intune_api
    values = {
      object_id    = "00000000-0000-0000-0000-000000000001"
      app_role_ids = { scep_challenge_provider = "00000000-0000-0000-0000-0000000000a1" }
    }
  }
  override_data {
    target = data.azuread_service_principal.graph
    values = {
      object_id = "00000000-0000-0000-0000-000000000002"
      app_role_ids = {
        "Application.Read.All"                        = "00000000-0000-0000-0000-0000000000b2"
        "DeviceManagementConfiguration.ReadWrite.All" = "00000000-0000-0000-0000-0000000000b3"
      }
    }
  }
}

run "bridge_app_has_the_two_permissions" {
  command = apply

  assert {
    condition     = azuread_application.step_intune.display_name == "step-intune"
    error_message = "The app's default name must be step-intune."
  }
  assert {
    condition     = azuread_application.step_intune.sign_in_audience == "AzureADMyOrg"
    error_message = "The app must be single-tenant."
  }
  assert {
    condition = anytrue([
      for r in azuread_application.step_intune.required_resource_access :
      r.resource_app_id == "c161e42e-d4df-4a3d-9b42-e7a3c31f59d4" &&
      anytrue([for a in r.resource_access : a.id == "00000000-0000-0000-0000-0000000000a1" && a.type == "Role"])
    ])
    error_message = "The app must request Microsoft Intune API's scep_challenge_provider application permission."
  }
  assert {
    condition = anytrue([
      for r in azuread_application.step_intune.required_resource_access :
      r.resource_app_id == "00000003-0000-0000-c000-000000000000" &&
      anytrue([for a in r.resource_access : a.id == "00000000-0000-0000-0000-0000000000b2" && a.type == "Role"])
    ])
    error_message = "The app must request Microsoft Graph's Application.Read.All application permission."
  }
  assert {
    condition     = length(azuread_application.step_intune.required_resource_access) == 2
    error_message = "The app must request no other API."
  }
}

run "admin_consent_is_granted" {
  command = apply

  assert {
    condition = (
      azuread_app_role_assignment.scep_challenge_provider.resource_object_id == "00000000-0000-0000-0000-000000000001" &&
      azuread_app_role_assignment.scep_challenge_provider.app_role_id == "00000000-0000-0000-0000-0000000000a1"
    )
    error_message = "scep_challenge_provider must be granted on Microsoft Intune API's service principal."
  }
  assert {
    condition = (
      azuread_app_role_assignment.application_read_all.resource_object_id == "00000000-0000-0000-0000-000000000002" &&
      azuread_app_role_assignment.application_read_all.app_role_id == "00000000-0000-0000-0000-0000000000b2"
    )
    error_message = "Application.Read.All must be granted on Microsoft Graph's service principal."
  }
  assert {
    condition = (
      azuread_app_role_assignment.scep_challenge_provider.principal_object_id == azuread_service_principal.step_intune.object_id &&
      azuread_app_role_assignment.application_read_all.principal_object_id == azuread_service_principal.step_intune.object_id
    )
    error_message = "Both permissions must be granted to the bridge's service principal."
  }
}

run "outputs_feed_the_chart" {
  command = apply

  assert {
    condition     = output.tenant_id == "00000000-0000-0000-0000-00000000aaaa"
    error_message = "tenant_id must be the tenant Terraform runs in."
  }
  assert {
    condition     = output.client_id == azuread_application.step_intune.client_id
    error_message = "client_id must be the bridge app's client ID."
  }
}

run "no_terraform_identity_by_default" {
  command = apply

  assert {
    condition     = length(azuread_application.terraform_intune) == 0 && output.terraform_intune_client_id == null
    error_message = "terraform-intune must only be created with intune_terraform_app."
  }
}

run "terraform_identity_manages_only_intune_configuration" {
  command = apply

  variables {
    intune_terraform_app = true
  }

  assert {
    condition = (
      length(azuread_application.terraform_intune[0].required_resource_access) == 1 &&
      alltrue([
        for r in azuread_application.terraform_intune[0].required_resource_access :
        r.resource_app_id == "00000003-0000-0000-c000-000000000000" &&
        length(r.resource_access) == 1 &&
        alltrue([for a in r.resource_access : a.id == "00000000-0000-0000-0000-0000000000b3" && a.type == "Role"])
      ])
    )
    error_message = "terraform-intune must request only Microsoft Graph's DeviceManagementConfiguration.ReadWrite.All."
  }
  assert {
    condition = (
      azuread_app_role_assignment.terraform_intune[0].principal_object_id == azuread_service_principal.terraform_intune[0].object_id &&
      azuread_app_role_assignment.terraform_intune[0].resource_object_id == "00000000-0000-0000-0000-000000000002" &&
      azuread_app_role_assignment.terraform_intune[0].app_role_id == "00000000-0000-0000-0000-0000000000b3"
    )
    error_message = "DeviceManagementConfiguration.ReadWrite.All must be granted to terraform-intune on Microsoft Graph."
  }
  assert {
    condition     = output.terraform_intune_client_id == azuread_application.terraform_intune[0].client_id
    error_message = "terraform_intune_client_id must be terraform-intune's client ID."
  }
}
