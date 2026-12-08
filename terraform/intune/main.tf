# Intune profiles that deploy the PKI to Windows devices (docs/intune.md, step 8): the root and the
# intermediate as trusted certificates, and a device certificate over SCEP from step-ca, all three
# assigned to the same groups. The settings that must match step-ca's setup are fixed here; the
# ones that are a choice are variables.

locals {
  # Intune wants the certificates as base64 DER: the PEM body, without its armor.
  der_base64 = {
    for name, path in {
      root         = var.root_certificate_file
      intermediate = var.intermediate_certificate_file
    } :
    name => join("", [for line in split("\n", trimspace(file(pathexpand(path)))) : trimspace(line) if !startswith(trimspace(line), "-----")])
  }
}

resource "msgraph_resource" "trusted_root" {
  url         = "deviceManagement/deviceConfigurations"
  api_version = "beta"
  body = {
    "@odata.type"          = "#microsoft.graph.windows81TrustedRootCertificate"
    displayName            = "${var.name_prefix} - Root CA"
    description            = "The PKI's root, in the computer's Trusted Root store. Managed by terraform/intune."
    trustedRootCertificate = local.der_base64.root
    certFileName           = "root_ca.cer"
    destinationStore       = "computerCertStoreRoot"
  }
}

resource "msgraph_resource" "trusted_intermediate" {
  url         = "deviceManagement/deviceConfigurations"
  api_version = "beta"
  body = {
    "@odata.type"          = "#microsoft.graph.windows81TrustedRootCertificate"
    displayName            = "${var.name_prefix} - Intermediate CA"
    description            = "The PKI's intermediate, in the computer's Intermediate store. Managed by terraform/intune."
    trustedRootCertificate = local.der_base64.intermediate
    certFileName           = "intermediate_ca.cer"
    destinationStore       = "computerCertStoreIntermediate"
  }
}

resource "msgraph_resource" "scep" {
  url         = "deviceManagement/deviceConfigurations"
  api_version = "beta"
  body = {
    "@odata.type"              = "#microsoft.graph.windows81SCEPCertificateProfile"
    displayName                = "${var.name_prefix} - Device certificate (SCEP)"
    description                = "A device certificate from step-ca over SCEP. Managed by terraform/intune."
    certificateStore           = "machine"
    keyStorageProvider         = "useTpmKspOtherwiseUseSoftwareKsp"
    subjectNameFormat          = "custom"
    subjectNameFormatString    = var.subject_name
    subjectAlternativeNameType = "none"
    # The RA key and the CA keys are RSA (docs/intune.md): RSA device keys, SHA-2 signatures.
    keySize                        = "size2048"
    keyUsage                       = "keyEncipherment,digitalSignature"
    hashAlgorithm                  = "sha2"
    renewalThresholdPercentage     = 20
    certificateValidityPeriodValue = var.device_cert_days
    certificateValidityPeriodScale = "days"
    extendedKeyUsages              = [for eku in var.extended_key_usages : { name = eku.name, objectIdentifier = eku.oid }]
    scepServerUrls                 = [var.scep_url]
    # The trusted root profile the device checks the issued certificate's chain against.
    "rootCertificate@odata.bind" = "https://graph.microsoft.com/beta/deviceManagement/deviceConfigurations('${msgraph_resource.trusted_root.id}')"
  }
  # Graph doesn't return the bind in the profile; don't plan a change for it on every run.
  ignore_missing_property = true
}

# Intune's assign action sets a profile's whole assignment list, so running it again is harmless.
# (A single assignment can be created but not read back by ID, which msgraph_resource needs.)
resource "msgraph_resource_action" "assign" {
  for_each = {
    trusted_root         = msgraph_resource.trusted_root.id
    trusted_intermediate = msgraph_resource.trusted_intermediate.id
    scep                 = msgraph_resource.scep.id
  }
  resource_url = "deviceManagement/deviceConfigurations/${each.value}"
  action       = "assign"
  method       = "POST"
  api_version  = "beta"
  body = {
    assignments = [for group_id in var.group_ids : {
      target = {
        "@odata.type" = "#microsoft.graph.groupAssignmentTarget"
        groupId       = group_id
      }
    }]
  }
}
