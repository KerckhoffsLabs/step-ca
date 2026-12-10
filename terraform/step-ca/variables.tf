variable "cluster_name" {
  description = "Name of the EKS cluster step-ca runs in (terraform/eks)."
  type        = string
}

variable "namespace" {
  description = "Kubernetes namespace of the step-ca release."
  type        = string
  default     = "kerckhoffslabs"
}

variable "service_account" {
  description = "ServiceAccount of the step-ca pods: the chart names it after the Helm release."
  type        = string
  default     = "step-ca"
}

variable "ca_name" {
  description = "Name of the CA, used in the KMS key descriptions."
  type        = string
  default     = "Example Corp"
}

# A key's type can't change once the key exists: choose before the first apply (docs/pki-setup.md).
variable "key_spec_root" {
  description = "Key type of the root CA key. RSA is required for Microsoft Intune."
  type        = string
  default     = "ECC_NIST_P256"

  validation {
    condition     = contains(["ECC_NIST_P256", "ECC_NIST_P384", "RSA_2048", "RSA_3072", "RSA_4096"], var.key_spec_root)
    error_message = "key_spec_root must be one of ECC_NIST_P256, ECC_NIST_P384, RSA_2048, RSA_3072, RSA_4096."
  }
}

variable "key_spec_intermediate" {
  description = "Key type of the intermediate CA key. RSA is required for Microsoft Intune."
  type        = string
  default     = "ECC_NIST_P256"

  validation {
    condition     = contains(["ECC_NIST_P256", "ECC_NIST_P384", "RSA_2048", "RSA_3072", "RSA_4096"], var.key_spec_intermediate)
    error_message = "key_spec_intermediate must be one of ECC_NIST_P256, ECC_NIST_P384, RSA_2048, RSA_3072, RSA_4096."
  }
}

variable "create_root_key" {
  description = "Create the root key in KMS (pki-setup.md path A). false for path B, where an existing root outside KMS signs the intermediate. Decide before the first apply."
  type        = bool
  default     = true
}

variable "root_key_enabled" {
  description = "Enable the root key: only for the ceremony and for renewals of the intermediate. Ignored without a root key."
  type        = bool
  default     = false
}

variable "ca_key_signer_arns" {
  description = <<-EOT
    IAM principals, besides step-ca, that may sign with the CA keys (and the OCSP key, for its
    certificate): whoever runs the key ceremony, the intermediate's renewal, the RA certificate and
    the OCSP responder certificate (docs/pki-setup.md, docs/intune.md, docs/ocsp.md). Role or
    user ARNs; wildcards allowed (ArnLike), e.g. an SSO permission set's role:
    arn:aws:iam::<account>:role/aws-reserved/sso.amazonaws.com/<region>/AWSReservedSSO_PkiAdmin_*.
    The key policies deny kms:Sign to every other principal, even one whose IAM policy allows it.
  EOT
  type        = list(string)

  validation {
    condition     = length(var.ca_key_signer_arns) > 0
    error_message = "ca_key_signer_arns needs at least one principal: without one, no one could sign the root or renew the intermediate."
  }
}

variable "intermediate_replica_key_arns" {
  description = "ARNs of replicas of the intermediate key in other regions (disaster recovery), which step-ca may also sign with."
  type        = list(string)
  default     = []
}

variable "scep_enabled" {
  description = "SCEP for Microsoft Intune (docs/intune.md): create the Secrets Manager secret for the SCEP RA key, step-ca/scep-ra-key, and let the step-ca role read it. The key itself is stored with the AWS CLI, never through Terraform."
  type        = bool
  default     = false
}

variable "db_engine_version" {
  description = "PostgreSQL version of the RDS instance."
  type        = string
  default     = "16"
}

variable "db_instance_class" {
  description = "Instance class of the RDS instance."
  type        = string
  default     = "db.t4g.micro"
}

variable "db_allocated_storage" {
  description = "Storage of the RDS instance, in GiB."
  type        = number
  default     = 20
}

variable "db_multi_az" {
  description = "Run the RDS instance with a standby in a second Availability Zone."
  type        = bool
  default     = false
}

variable "db_backup_retention_days" {
  description = "Days of automated backups of the RDS instance."
  type        = number
  default     = 7
}

variable "db_deletion_protection" {
  description = "Refuse to delete the RDS instance."
  type        = bool
  default     = true
}

variable "db_subnet_ids" {
  description = "Subnets of the RDS instance. Empty: the cluster's subnets."
  type        = list(string)
  default     = []
}

variable "db_allowed_security_group_ids" {
  description = "Security groups allowed to reach the database on port 5432. Empty: the cluster security group, which managed nodes carry."
  type        = list(string)
  default     = []
}

variable "tags" {
  description = "Tags added to every resource."
  type        = map(string)
  default     = {}
}

variable "ocsp_enabled" {
  description = "Create what step-ocsp (the OCSP responder, helm/step-ocsp) needs: its signing key, its role and its database password. Off by default."
  type        = bool
  default     = false
}

variable "ocsp_service_account" {
  description = "ServiceAccount of the step-ocsp pods: the chart's serviceAccount.name, step-ocsp by default (a fixed name, not the Helm release's)."
  type        = string
  default     = "step-ocsp"
}
