terraform {
  required_version = ">= 1.11"

  required_providers {
    msgraph = {
      source  = "microsoft/msgraph"
      version = "~> 0.6"
    }
  }

  # Configured per environment: terraform init -backend-config=env/<environment>/s3.tfbackend
  # (docs/intune.md, step 8). The state holds the profiles and the public CA certificates only.
  backend "s3" {}
}

# Authenticates as the terraform-intune app (terraform/entra, intune_terraform_app = true): the Azure
# CLI's own token can't manage Intune. Its credentials come from ARM_TENANT_ID, ARM_CLIENT_ID and
# ARM_CLIENT_SECRET.
provider "msgraph" {}
