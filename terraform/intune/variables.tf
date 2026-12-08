variable "root_certificate_file" {
  description = "The PKI's root certificate, one PEM certificate (root_ca.crt from pki-setup.md)."
  type        = string

  validation {
    condition     = length(regexall("-----BEGIN CERTIFICATE-----", file(pathexpand(var.root_certificate_file)))) == 1
    error_message = "root_certificate_file must hold exactly one PEM certificate."
  }
}

variable "intermediate_certificate_file" {
  description = "The PKI's intermediate certificate, one PEM certificate (intermediate_ca.crt from pki-setup.md)."
  type        = string

  validation {
    condition     = length(regexall("-----BEGIN CERTIFICATE-----", file(pathexpand(var.intermediate_certificate_file)))) == 1
    error_message = "intermediate_certificate_file must hold exactly one PEM certificate."
  }
}

variable "scep_url" {
  description = "The SCEP provisioner's URL on the PKI hostname: https://<PKI_HOST>/scep/intune (docs/intune.md)."
  type        = string

  validation {
    condition     = startswith(var.scep_url, "https://")
    error_message = "scep_url must be an https:// URL: step-ca serves SCEP over HTTPS only."
  }
}

variable "group_ids" {
  description = "Object IDs of the Entra groups the three profiles are assigned to. Devices must be members, directly or by a dynamic rule."
  type        = list(string)

  validation {
    condition     = length(var.group_ids) > 0
    error_message = "Give at least one group: a profile assigned to no group reaches no device."
  }
}

variable "device_cert_days" {
  description = "The SCEP profile's validity period in days: DEVICE_CERT_DAYS, the value given to step-ca's --x509-default-dur (docs/intune.md)."
  type        = number

  validation {
    condition     = var.device_cert_days >= 1 && floor(var.device_cert_days) == var.device_cert_days
    error_message = "device_cert_days must be a whole number of days, 1 or more."
  }
}

variable "name_prefix" {
  description = "Prefix of the profiles' display names in Intune, e.g. your organization's name."
  type        = string
}

variable "subject_name" {
  description = "The SCEP profile's subject name format, with Intune's variables."
  type        = string
  default     = "CN={{DeviceName}}"
}

variable "extended_key_usages" {
  description = "Extended key usages of the device certificates."
  type = list(object({
    name = string
    oid  = string
  }))
  default = [{ name = "Client Authentication", oid = "1.3.6.1.5.5.7.3.2" }]

  validation {
    condition     = length(var.extended_key_usages) > 0
    error_message = "Give at least one extended key usage."
  }
}
