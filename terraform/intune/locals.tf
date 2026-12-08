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
