terraform {
  required_version = ">= 1.11"

  required_providers {
    azuread = {
      source  = "hashicorp/azuread"
      version = "~> 3.0"
    }
  }

  # Configured per environment: terraform init -backend-config=env/<environment>/s3.tfbackend
  # (docs/intune.md). The state holds no secret: the client secret isn't managed here.
  backend "s3" {}
}

# No arguments: the tenant and credentials come from `az login`, or from ARM_TENANT_ID,
# ARM_CLIENT_ID and ARM_CLIENT_SECRET.
provider "azuread" {}
