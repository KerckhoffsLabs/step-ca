# Tests against a mocked AWS provider: `terraform test` from this directory. `apply` runs only
# against the mock, so values AWS computes (ARNs) are known to the assertions.

mock_provider "aws" {
  # Realistic computed values where the provider checks their format.
  mock_resource "aws_iam_role" {
    defaults = {
      arn = "arn:aws:iam::111111111111:role/step-ca"
    }
  }
  mock_resource "aws_kms_key" {
    defaults = {
      arn = "arn:aws:kms:us-east-1:111111111111:key/mock"
    }
  }
  mock_resource "aws_db_instance" {
    defaults = {
      master_user_secret = [{ secret_arn = "arn:aws:secretsmanager:us-east-1:111111111111:secret:rds-mock" }]
    }
  }
  override_data {
    target = data.aws_eks_cluster.this
    values = {
      arn = "arn:aws:eks:us-east-1:111111111111:cluster/t"
      vpc_config = [{
        subnet_ids                = ["subnet-a", "subnet-b"]
        cluster_security_group_id = "sg-cluster"
        vpc_id                    = "vpc-1"
      }]
    }
  }
  override_data {
    target = data.aws_caller_identity.current
    values = {
      account_id = "111111111111"
    }
  }
  override_data {
    target = data.aws_partition.current
    values = {
      partition = "aws"
    }
  }
}

variables {
  cluster_name       = "t"
  ca_key_signer_arns = ["arn:aws:iam::111111111111:role/pki-ceremony"]
}

run "path_a_creates_both_keys" {
  command = apply

  assert {
    condition     = aws_kms_key.intermediate.multi_region && aws_kms_key.root[0].multi_region
    error_message = "Both keys must be multi-Region."
  }
  assert {
    condition     = aws_kms_key.intermediate.key_usage == "SIGN_VERIFY" && aws_kms_key.root[0].key_usage == "SIGN_VERIFY"
    error_message = "Both keys must be signing keys."
  }
  assert {
    condition     = aws_kms_key.root[0].is_enabled == false
    error_message = "The root key must be disabled by default."
  }
  assert {
    condition     = aws_kms_alias.root[0].name == "alias/step-ca-root" && aws_kms_alias.intermediate.name == "alias/step-ca-intermediate"
    error_message = "The aliases must be alias/step-ca-root and alias/step-ca-intermediate."
  }
  assert {
    condition     = output.intermediate_key_uri == "awskms:key-id=${aws_kms_key.intermediate.key_id}"
    error_message = "intermediate_key_uri must be the awskms URI of the intermediate key."
  }
}

run "root_enabled_for_ceremony" {
  command = apply

  variables {
    root_key_enabled = true
  }

  assert {
    condition     = aws_kms_key.root[0].is_enabled == true
    error_message = "root_key_enabled must enable the root key."
  }
}

run "path_b_has_no_root_key" {
  command = apply
  # A state of its own: in the shared one, dropping the root key would (rightly) hit prevent_destroy.
  state_key = "path_b"

  variables {
    create_root_key  = false
    root_key_enabled = true
  }

  assert {
    condition     = length(aws_kms_key.root) == 0 && length(aws_kms_alias.root) == 0
    error_message = "Path B must create no root key and no root alias."
  }
  assert {
    condition     = output.root_key_id == null && output.root_key_arn == null
    error_message = "Path B must output no root key."
  }
}

run "intermediate_policy_allows_step_ca_sign_only" {
  command = apply

  assert {
    condition = sort(one([
      for s in jsondecode(aws_kms_key.intermediate.policy).Statement : s.Action if s.Sid == "StepCaSigns"
    ])) == tolist(["kms:GetPublicKey", "kms:Sign"])
    error_message = "The intermediate key policy must let step-ca sign and read the public key, nothing else."
  }
  assert {
    condition = one([
      for s in jsondecode(aws_kms_key.intermediate.policy).Statement : s.Principal.AWS if s.Sid == "StepCaSigns"
    ]) == aws_iam_role.step_ca.arn
    error_message = "StepCaSigns must name the step-ca role."
  }
  assert {
    condition     = contains([for s in jsondecode(aws_kms_key.intermediate.policy).Statement : s.Sid], "EnableIamPolicies")
    error_message = "The intermediate key policy must keep EnableIamPolicies."
  }
}

run "root_policy_denies_step_ca" {
  command = apply

  assert {
    condition = one([
      for s in jsondecode(aws_kms_key.root[0].policy).Statement : s.Effect == "Deny" && s.Action == "kms:*" && s.Principal.AWS == aws_iam_role.step_ca.arn
      if s.Sid == "NeverStepCa"
    ])
    error_message = "The root key policy must deny the step-ca role everything."
  }
  assert {
    condition     = contains([for s in jsondecode(aws_kms_key.root[0].policy).Statement : s.Sid], "EnableIamPolicies")
    error_message = "The root key policy must keep EnableIamPolicies."
  }
}

run "role_policy_includes_replicas" {
  command = apply

  variables {
    intermediate_replica_key_arns = ["arn:aws:kms:eu-central-1:111111111111:key/x"]
  }

  assert {
    condition = toset(jsondecode(aws_iam_role_policy.step_ca_kms.policy).Statement[0].Resource) == toset([
      aws_kms_key.intermediate.arn, "arn:aws:kms:eu-central-1:111111111111:key/x"
    ])
    error_message = "The step-ca role must sign with the intermediate key and its replicas."
  }
  assert {
    condition     = sort(jsondecode(aws_iam_role_policy.step_ca_kms.policy).Statement[0].Action) == tolist(["kms:GetPublicKey", "kms:Sign"])
    error_message = "The step-ca role may only sign and read the public key."
  }
}

run "pod_identity_targets_namespace" {
  command = apply

  assert {
    condition     = aws_eks_pod_identity_association.step_ca.namespace == "kerckhoffslabs" && aws_eks_pod_identity_association.step_ca.service_account == "step-ca"
    error_message = "The association must be for kerckhoffslabs/step-ca by default."
  }
  assert {
    condition     = jsondecode(aws_iam_role.step_ca.assume_role_policy).Statement[0].Principal.Service == "pods.eks.amazonaws.com"
    error_message = "The step-ca role must trust EKS Pod Identity."
  }
}

run "db_defaults_to_cluster_network" {
  command = apply

  assert {
    condition     = aws_db_subnet_group.step_ca.subnet_ids == toset(["subnet-a", "subnet-b"])
    error_message = "The database must default to the cluster's subnets."
  }
  assert {
    condition     = [for r in aws_vpc_security_group_ingress_rule.postgres : r.referenced_security_group_id] == ["sg-cluster"]
    error_message = "Only the cluster security group may reach the database by default."
  }
  assert {
    condition     = alltrue([for r in aws_vpc_security_group_ingress_rule.postgres : r.from_port == 5432 && r.to_port == 5432])
    error_message = "The database must only be open on port 5432."
  }
}

run "db_overrides_win" {
  command = apply

  variables {
    db_subnet_ids                 = ["subnet-x", "subnet-y"]
    db_allowed_security_group_ids = ["sg-nodes"]
  }

  assert {
    condition     = aws_db_subnet_group.step_ca.subnet_ids == toset(["subnet-x", "subnet-y"])
    error_message = "db_subnet_ids must replace the cluster's subnets."
  }
  assert {
    condition     = [for r in aws_vpc_security_group_ingress_rule.postgres : r.referenced_security_group_id] == ["sg-nodes"]
    error_message = "db_allowed_security_group_ids must replace the cluster security group."
  }
}

run "db_instance_settings" {
  command = apply

  assert {
    condition     = aws_db_instance.step_ca.manage_master_user_password && aws_db_instance.step_ca.storage_encrypted
    error_message = "RDS must manage the master password and encrypt storage."
  }
  assert {
    condition     = aws_db_instance.step_ca.engine == "postgres" && aws_db_instance.step_ca.engine_version == "16"
    error_message = "The database must be PostgreSQL 16 by default."
  }
  assert {
    condition     = aws_db_instance.step_ca.skip_final_snapshot == false && aws_db_instance.step_ca.publicly_accessible == false
    error_message = "The database must keep a final snapshot and stay private."
  }
}

run "stepca_password_write_only" {
  command = apply

  assert {
    condition     = aws_secretsmanager_secret_version.stepca.secret_string == null && aws_secretsmanager_secret_version.stepca.secret_string_wo_version == 1
    error_message = "The stepca password must only be written through secret_string_wo."
  }
}

run "no_scep_secret_by_default" {
  command = apply

  assert {
    condition     = length(aws_secretsmanager_secret.scep_ra) == 0 && length(aws_iam_role_policy.step_ca_scep_ra) == 0
    error_message = "Without scep_enabled, there must be no RA key secret and no permission to read one."
  }
  assert {
    condition     = output.scep_ra_secret_arn == null
    error_message = "Without scep_enabled, scep_ra_secret_arn must be null."
  }
}

run "scep_ra_secret_readable_by_step_ca_only" {
  command = apply

  variables {
    scep_enabled = true
  }

  assert {
    condition     = aws_secretsmanager_secret.scep_ra[0].name == "step-ca/scep-ra-key"
    error_message = "The RA key secret must be step-ca/scep-ra-key, the chart's default."
  }
  assert {
    condition = jsondecode(aws_iam_role_policy.step_ca_scep_ra[0].policy).Statement == [{
      Effect   = "Allow"
      Action   = "secretsmanager:GetSecretValue"
      Resource = aws_secretsmanager_secret.scep_ra[0].arn
    }]
    error_message = "The step-ca role may only read the RA key secret."
  }
  assert {
    condition     = aws_iam_role_policy.step_ca_scep_ra[0].role == aws_iam_role.step_ca.id
    error_message = "The permission must be the step-ca role's."
  }
  assert {
    condition     = output.scep_ra_secret_arn == aws_secretsmanager_secret.scep_ra[0].arn
    error_message = "scep_ra_secret_arn must name the RA key secret."
  }
}

run "intermediate_signs_only_for_step_ca_and_signers" {
  command = apply

  assert {
    condition = one([
      for s in jsondecode(aws_kms_key.intermediate.policy).Statement : (
        s.Effect == "Deny" && s.Principal.AWS == "*" && s.Action == "kms:Sign" &&
        toset(s.Condition.ArnNotLike["aws:PrincipalArn"]) == toset([aws_iam_role.step_ca.arn, "arn:aws:iam::111111111111:role/pki-ceremony"])
      ) if s.Sid == "OnlyStepCaAndSignersSign"
    ])
    error_message = "The intermediate key must deny kms:Sign to everyone but step-ca and ca_key_signer_arns."
  }
}

run "root_signs_only_for_signers" {
  command = apply

  assert {
    condition = one([
      for s in jsondecode(aws_kms_key.root[0].policy).Statement : (
        s.Effect == "Deny" && s.Principal.AWS == "*" && s.Action == "kms:Sign" &&
        s.Condition.ArnNotLike["aws:PrincipalArn"] == ["arn:aws:iam::111111111111:role/pki-ceremony"]
      ) if s.Sid == "OnlySignersSign"
    ])
    error_message = "The root key must deny kms:Sign to everyone but ca_key_signer_arns."
  }
}

run "signers_required" {
  command = plan

  variables {
    ca_key_signer_arns = []
  }

  expect_failures = [var.ca_key_signer_arns]
}

run "step_ca_role_trusts_only_its_service_account" {
  command = apply

  assert {
    condition = jsondecode(aws_iam_role.step_ca.assume_role_policy).Statement[0].Condition.StringEquals == {
      "aws:SourceAccount"                         = "111111111111"
      "aws:RequestTag/eks-cluster-arn"            = "arn:aws:eks:us-east-1:111111111111:cluster/t"
      "aws:RequestTag/kubernetes-namespace"       = "kerckhoffslabs"
      "aws:RequestTag/kubernetes-service-account" = "step-ca"
    }
    error_message = "The step-ca role must be assumable only for its cluster, namespace and ServiceAccount."
  }
}

run "ocsp_disabled_by_default" {
  command = apply

  assert {
    condition     = length(aws_kms_key.ocsp) == 0 && length(aws_kms_alias.ocsp) == 0
    error_message = "Without ocsp_enabled, there must be no OCSP key."
  }
  assert {
    condition     = length(aws_iam_role.step_ocsp) == 0 && length(aws_iam_role_policy.step_ocsp_kms) == 0 && length(aws_eks_pod_identity_association.step_ocsp) == 0
    error_message = "Without ocsp_enabled, there must be no step-ocsp role, policy or association."
  }
  assert {
    condition     = length(aws_secretsmanager_secret.stepocsp) == 0 && length(aws_secretsmanager_secret_version.stepocsp) == 0
    error_message = "Without ocsp_enabled, there must be no stepocsp password."
  }
  assert {
    condition     = output.ocsp_key_arn == null && output.ocsp_key_uri == null && output.step_ocsp_role_arn == null && output.db_stepocsp_secret_arn == null
    error_message = "Without ocsp_enabled, the OCSP outputs must be null."
  }
}

run "ocsp_enabled" {
  command = apply
  # A state of its own: the OCSP key has prevent_destroy, so it can't leave the shared state.
  state_key = "ocsp"

  variables {
    ocsp_enabled = true
  }

  assert {
    condition = (aws_kms_key.ocsp[0].customer_master_key_spec == var.key_spec_intermediate &&
    aws_kms_key.ocsp[0].multi_region && aws_kms_key.ocsp[0].key_usage == "SIGN_VERIFY")
    error_message = "The OCSP key must be a multi-Region signing key of the intermediate's spec."
  }
  assert {
    condition     = aws_kms_alias.ocsp[0].name == "alias/step-ca-ocsp"
    error_message = "The alias must be alias/step-ca-ocsp."
  }
  assert {
    condition = one([
      for s in jsondecode(aws_kms_key.ocsp[0].policy).Statement : (
        s.Effect == "Deny" && s.Principal.AWS == "*" && s.Action == "kms:Sign" &&
        s.Condition.ArnNotLike["aws:PrincipalArn"] == concat([aws_iam_role.step_ocsp[0].arn], var.ca_key_signer_arns)
      ) if s.Sid == "OnlyStepOcspAndSignersSign"
    ])
    error_message = "The OCSP key must deny kms:Sign to everyone but the step-ocsp role and ca_key_signer_arns."
  }
  assert {
    condition = (one([
      for s in jsondecode(aws_kms_key.ocsp[0].policy).Statement : sort(s.Action) if s.Sid == "StepOcspSigns"
    ]) == tolist(["kms:GetPublicKey", "kms:Sign"]) && contains([for s in jsondecode(aws_kms_key.ocsp[0].policy).Statement : s.Sid], "EnableIamPolicies"))
    error_message = "The OCSP key policy must let step-ocsp sign and read the public key, and keep EnableIamPolicies."
  }
  assert {
    condition = jsondecode(aws_iam_role.step_ocsp[0].assume_role_policy).Statement[0].Condition.StringEquals == {
      "aws:SourceAccount"                         = "111111111111"
      "aws:RequestTag/eks-cluster-arn"            = "arn:aws:eks:us-east-1:111111111111:cluster/t"
      "aws:RequestTag/kubernetes-namespace"       = "kerckhoffslabs"
      "aws:RequestTag/kubernetes-service-account" = "step-ocsp"
    }
    error_message = "The step-ocsp role must be assumable only for its cluster, namespace and ServiceAccount."
  }
  assert {
    condition     = aws_eks_pod_identity_association.step_ocsp[0].namespace == var.namespace && aws_eks_pod_identity_association.step_ocsp[0].service_account == "step-ocsp"
    error_message = "The association must be for the release namespace and the step-ocsp ServiceAccount."
  }
  assert {
    condition     = aws_secretsmanager_secret.stepocsp[0].name == "step-ca/db-stepocsp"
    error_message = "The secret must be step-ca/db-stepocsp."
  }
  assert {
    condition     = aws_secretsmanager_secret_version.stepocsp[0].secret_string == null && aws_secretsmanager_secret_version.stepocsp[0].secret_string_wo_version == 1
    error_message = "The stepocsp password must only be written through secret_string_wo."
  }
  assert {
    condition     = output.ocsp_key_uri == "awskms:key-id=${aws_kms_key.ocsp[0].key_id}" && output.step_ocsp_role_arn == aws_iam_role.step_ocsp[0].arn && output.db_stepocsp_secret_arn == aws_secretsmanager_secret.stepocsp[0].arn
    error_message = "The OCSP outputs must name the key URI, the role and the secret."
  }
}
