variable "app_name" {
  description = "Display name of the bridge's Entra app."
  type        = string
  default     = "step-intune"
}

variable "intune_terraform_app" {
  description = "Creates terraform-intune, the app terraform/intune authenticates as (docs/intune.md, step 8)."
  type        = bool
  default     = false
}
