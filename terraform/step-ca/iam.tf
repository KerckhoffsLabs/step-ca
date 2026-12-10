# step-ca's identity in AWS: a role its pods get through EKS Pod Identity, with no static keys.

# Only for the cluster, namespace and ServiceAccount of the association below: EKS Pod Identity tags
# each session with them. Without these conditions, anyone allowed to create a Pod Identity
# association for this role, in any cluster of the account, could give it to their own pods.
resource "aws_iam_role" "step_ca" {
  name = "step-ca"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "pods.eks.amazonaws.com" }
      Action    = ["sts:AssumeRole", "sts:TagSession"]
      Condition = {
        StringEquals = {
          "aws:SourceAccount"                         = data.aws_caller_identity.current.account_id
          "aws:RequestTag/eks-cluster-arn"            = data.aws_eks_cluster.this.arn
          "aws:RequestTag/kubernetes-namespace"       = var.namespace
          "aws:RequestTag/kubernetes-service-account" = var.service_account
        }
      }
    }]
  })
}

# Signing with the intermediate key (and its disaster-recovery replicas), nothing else. It takes
# effect because the key policy keeps EnableIamPolicies.
resource "aws_iam_role_policy" "step_ca_kms" {
  name = "step-ca-kms"
  role = aws_iam_role.step_ca.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["kms:Sign", "kms:GetPublicKey"]
      Resource = concat([aws_kms_key.intermediate.arn], var.intermediate_replica_key_arns)
    }]
  })
}

# Binds the role to the chart's ServiceAccount, named after the Helm release.
resource "aws_eks_pod_identity_association" "step_ca" {
  cluster_name    = var.cluster_name
  namespace       = var.namespace
  service_account = var.service_account
  role_arn        = aws_iam_role.step_ca.arn
}

# step-ocsp's identity in AWS (only with ocsp_enabled): its own role, so that it can't use the
# intermediate key and step-ca can't use the OCSP key. Trust scoped like step-ca's, to the
# ServiceAccount of the association below.
resource "aws_iam_role" "step_ocsp" {
  count = var.ocsp_enabled ? 1 : 0

  name = "step-ocsp"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "pods.eks.amazonaws.com" }
      Action    = ["sts:AssumeRole", "sts:TagSession"]
      Condition = {
        StringEquals = {
          "aws:SourceAccount"                         = data.aws_caller_identity.current.account_id
          "aws:RequestTag/eks-cluster-arn"            = data.aws_eks_cluster.this.arn
          "aws:RequestTag/kubernetes-namespace"       = var.namespace
          "aws:RequestTag/kubernetes-service-account" = var.ocsp_service_account
        }
      }
    }]
  })
}

# Signing with the OCSP key, nothing else. It takes effect because the key policy keeps
# EnableIamPolicies.
resource "aws_iam_role_policy" "step_ocsp_kms" {
  count = var.ocsp_enabled ? 1 : 0

  name = "step-ocsp-kms"
  role = aws_iam_role.step_ocsp[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["kms:Sign", "kms:GetPublicKey"]
      Resource = aws_kms_key.ocsp[0].arn
    }]
  })
}

# Binds the role to the step-ocsp chart's ServiceAccount (its serviceAccount.name, step-ocsp by
# default; not named after the Helm release).
resource "aws_eks_pod_identity_association" "step_ocsp" {
  count = var.ocsp_enabled ? 1 : 0

  cluster_name    = var.cluster_name
  namespace       = var.namespace
  service_account = var.ocsp_service_account
  role_arn        = aws_iam_role.step_ocsp[0].arn
}
