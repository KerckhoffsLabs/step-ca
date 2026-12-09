# The AWS side of the AWS Load Balancer Controller, which creates step-ca's Network Load Balancer:
# its IAM role, given to its pods through EKS Pod Identity. The controller itself is installed with
# Helm (docs/production-aws.md), with the ServiceAccount below.
#
# The policy is AWS's, unchanged, from
# https://github.com/kubernetes-sigs/aws-load-balancer-controller/blob/v3.7.1/docs/install/iam_policy.json
# Upgrading the controller: replace the file with the one from the new version's tag.

resource "aws_iam_policy" "load_balancer_controller" {
  name   = "${var.cluster_name}-aws-load-balancer-controller"
  policy = file("${path.module}/aws-load-balancer-controller-iam-policy-v3.7.1.json")
}

# Only for this cluster's controller ServiceAccount, from the session tags EKS Pod Identity sets:
# no other association, in this cluster or another, can give the role to other pods.
resource "aws_iam_role" "load_balancer_controller" {
  name = "${var.cluster_name}-aws-load-balancer-controller"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "pods.eks.amazonaws.com" }
      Action    = ["sts:AssumeRole", "sts:TagSession"]
      Condition = {
        StringEquals = {
          "aws:RequestTag/eks-cluster-arn"            = aws_eks_cluster.this.arn
          "aws:RequestTag/kubernetes-namespace"       = "kube-system"
          "aws:RequestTag/kubernetes-service-account" = "aws-load-balancer-controller"
        }
      }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "load_balancer_controller" {
  role       = aws_iam_role.load_balancer_controller.name
  policy_arn = aws_iam_policy.load_balancer_controller.arn
}

resource "aws_eks_pod_identity_association" "load_balancer_controller" {
  cluster_name    = aws_eks_cluster.this.name
  namespace       = "kube-system"
  service_account = "aws-load-balancer-controller"
  role_arn        = aws_iam_role.load_balancer_controller.arn
}
