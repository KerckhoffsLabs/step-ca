# Tests against a mocked Microsoft Graph provider: `terraform test` from this directory. `apply`
# runs only against the mock. The fixtures are throwaway test certificates; *.der.b64 is their DER
# in base64, made with openssl, which Intune expects.

mock_provider "msgraph" {}

variables {
  root_certificate_file         = "tests/fixtures/root.crt"
  intermediate_certificate_file = "tests/fixtures/intermediate.crt"
  scep_url                      = "https://pki.example.com/scep/intune"
  group_ids                     = ["00000000-0000-0000-0000-000000000001", "00000000-0000-0000-0000-000000000002"]
  device_cert_days              = 30
  name_prefix                   = "Test PKI"
}

run "trusted_certificates_go_to_the_right_stores" {
  command = apply

  assert {
    condition     = msgraph_resource.trusted_root.body.trustedRootCertificate == trimspace(file("tests/fixtures/root.der.b64"))
    error_message = "The root profile must hold the root's DER, in base64."
  }
  assert {
    condition     = msgraph_resource.trusted_intermediate.body.trustedRootCertificate == trimspace(file("tests/fixtures/intermediate.der.b64"))
    error_message = "The intermediate profile must hold the intermediate's DER, in base64."
  }
  assert {
    condition     = msgraph_resource.trusted_root.body.destinationStore == "computerCertStoreRoot"
    error_message = "The root must go to the computer's Trusted Root store."
  }
  assert {
    condition     = msgraph_resource.trusted_intermediate.body.destinationStore == "computerCertStoreIntermediate"
    error_message = "The intermediate must go to the computer's Intermediate store."
  }
}

run "scep_profile_matches_step_ca" {
  command = apply

  assert {
    condition     = msgraph_resource.scep.body.scepServerUrls == ["https://pki.example.com/scep/intune"]
    error_message = "The SCEP profile must point at scep_url."
  }
  assert {
    condition     = msgraph_resource.scep.body.certificateValidityPeriodValue == 30 && msgraph_resource.scep.body.certificateValidityPeriodScale == "days"
    error_message = "The validity period must be device_cert_days days."
  }
  assert {
    condition     = msgraph_resource.scep.body.certificateStore == "machine" && msgraph_resource.scep.body.subjectNameFormatString == "CN={{DeviceName}}"
    error_message = "The SCEP profile must issue device certificates named after the device by default."
  }
  assert {
    condition     = msgraph_resource.scep.body.keySize == "size2048" && msgraph_resource.scep.body.hashAlgorithm == "sha2"
    error_message = "The SCEP profile must use RSA 2048 keys and SHA-2."
  }
  assert {
    condition     = msgraph_resource.scep.body.extendedKeyUsages == [{ name = "Client Authentication", objectIdentifier = "1.3.6.1.5.5.7.3.2" }]
    error_message = "The default extended key usage must be Client Authentication."
  }
  assert {
    condition     = strcontains(msgraph_resource.scep.body["rootCertificate@odata.bind"], "deviceConfigurations('${msgraph_resource.trusted_root.id}')")
    error_message = "The SCEP profile must check the chain against the root's trusted certificate profile."
  }
}

run "every_profile_goes_to_every_group" {
  command = apply

  assert {
    condition     = toset(keys(msgraph_resource_action.assign)) == toset(["trusted_root", "trusted_intermediate", "scep"])
    error_message = "All three profiles must be assigned."
  }
  assert {
    condition = alltrue([
      for a in msgraph_resource_action.assign :
      [for t in a.body.assignments : t.target.groupId] == ["00000000-0000-0000-0000-000000000001", "00000000-0000-0000-0000-000000000002"]
    ])
    error_message = "Each profile must be assigned to exactly the groups in group_ids."
  }
}

run "rejects_a_chain_file" {
  command = plan

  variables {
    root_certificate_file = "tests/fixtures/chain.crt"
  }

  expect_failures = [var.root_certificate_file]
}

run "rejects_no_group" {
  command = plan

  variables {
    group_ids = []
  }

  expect_failures = [var.group_ids]
}

run "rejects_plain_http" {
  command = plan

  variables {
    scep_url = "http://pki.example.com/scep/intune"
  }

  expect_failures = [var.scep_url]
}
