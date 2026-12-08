locals {
  # The SCEP permission is on "Microsoft Intune API", not on "Microsoft Intune" (0000000a-...),
  # which the bridge only uses for Graph's service discovery.
  intune_api_app_id = "c161e42e-d4df-4a3d-9b42-e7a3c31f59d4"
  graph_app_id      = "00000003-0000-0000-c000-000000000000"

  scep_challenge_provider = data.azuread_service_principal.intune_api.app_role_ids["scep_challenge_provider"]
  application_read_all    = data.azuread_service_principal.graph.app_role_ids["Application.Read.All"]

  # terraform-intune's permission (terraform-intune.tf).
  device_management_configuration = data.azuread_service_principal.graph.app_role_ids["DeviceManagementConfiguration.ReadWrite.All"]
}
