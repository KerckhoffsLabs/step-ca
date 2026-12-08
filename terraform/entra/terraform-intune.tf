# terraform-intune (intune_terraform_app = true): the identity terraform/intune runs as. Microsoft
# Graph doesn't let the Azure CLI's own token manage Intune configuration, so an app with an
# application permission, admin-consented here, does it. It only manages configuration profiles
# and their assignments: terraform/intune creates no group and reads no device.
#
# Its client secret isn't managed here either: create it with the Azure CLI (docs/intune.md, step 8).

locals {
  device_management_configuration = data.azuread_service_principal.graph.app_role_ids["DeviceManagementConfiguration.ReadWrite.All"]
}

resource "azuread_application" "terraform_intune" {
  count            = var.intune_terraform_app ? 1 : 0
  display_name     = "terraform-intune"
  sign_in_audience = "AzureADMyOrg"
  owners           = [data.azuread_client_config.current.object_id]

  required_resource_access {
    resource_app_id = local.graph_app_id
    resource_access {
      id   = local.device_management_configuration
      type = "Role"
    }
  }
}

resource "azuread_service_principal" "terraform_intune" {
  count     = var.intune_terraform_app ? 1 : 0
  client_id = azuread_application.terraform_intune[0].client_id
  owners    = [data.azuread_client_config.current.object_id]
}

resource "azuread_app_role_assignment" "terraform_intune" {
  count               = var.intune_terraform_app ? 1 : 0
  principal_object_id = azuread_service_principal.terraform_intune[0].object_id
  resource_object_id  = data.azuread_service_principal.graph.object_id
  app_role_id         = local.device_management_configuration
}
