# Local development on Floci (docs/local-development.md).
cluster_name = "step-ca-local"
# RSA: the Intune walkthrough needs it (Windows and Intune can't verify ECDSA CA signatures).
key_spec_root         = "RSA_2048"
key_spec_intermediate = "RSA_2048"
# Floci's administrator (docs/local-development.md) runs the ceremony and signs the RA certificate.
ca_key_signer_arns = ["arn:aws:iam::000000000000:user/admin"]
# The Intune walkthrough's RA key secret.
scep_enabled = true
# Local data is thrown away with Floci's volume.
db_deletion_protection   = false
db_backup_retention_days = 0
# The OCSP responder's key, role and database password.
ocsp_enabled = true
