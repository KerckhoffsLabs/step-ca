output "tenant_id" {
  description = "intune.tenantId in helm/step-intune's values."
  value       = data.azuread_client_config.current.tenant_id
}

output "client_id" {
  description = "intune.clientId in helm/step-intune's values."
  value       = azuread_application.step_intune.client_id
}
