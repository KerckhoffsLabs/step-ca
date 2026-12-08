output "tenant_id" {
  description = "intune.tenantId in helm/step-intune's values."
  value       = data.azuread_client_config.current.tenant_id
}

output "client_id" {
  description = "intune.clientId in helm/step-intune's values."
  value       = azuread_application.step_intune.client_id
}

output "terraform_intune_client_id" {
  description = "Client ID terraform/intune authenticates as (ARM_CLIENT_ID); null unless intune_terraform_app."
  value       = one(azuread_application.terraform_intune[*].client_id)
}
