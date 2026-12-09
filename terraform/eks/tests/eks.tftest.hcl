# Tests against a mocked AWS provider: `terraform test` from this directory.

mock_provider "aws" {
  # Realistic computed values where the provider checks their format, for the runs that apply.
  mock_resource "aws_iam_role" {
    defaults = {
      arn = "arn:aws:iam::111111111111:role/mock"
    }
  }
  mock_resource "aws_iam_policy" {
    defaults = {
      arn = "arn:aws:iam::111111111111:policy/mock"
    }
  }
  mock_resource "aws_eks_cluster" {
    defaults = {
      arn = "arn:aws:eks:us-east-1:111111111111:cluster/t"
    }
  }
}

variables {
  cluster_name         = "t"
  subnet_ids           = ["subnet-a", "subnet-b"]
  admin_principal_arns = ["arn:aws:iam::111111111111:role/admin"]
}

run "cluster_uses_api_auth_without_creator_admin" {
  command = plan

  assert {
    condition     = aws_eks_cluster.this.access_config[0].authentication_mode == "API"
    error_message = "The cluster must use access entries only (authentication mode API)."
  }
  assert {
    condition     = aws_eks_cluster.this.access_config[0].bootstrap_cluster_creator_admin_permissions == false
    error_message = "The cluster creator must not get admin rights implicitly."
  }
  assert {
    condition     = aws_eks_cluster.this.vpc_config[0].subnet_ids == toset(var.subnet_ids)
    error_message = "The cluster must use the given subnets."
  }
}

run "addons_installed" {
  command = plan

  assert {
    condition     = toset(keys(aws_eks_addon.this)) == toset(["coredns", "eks-pod-identity-agent", "kube-proxy", "vpc-cni"])
    error_message = "The add-ons must be exactly vpc-cni, coredns, kube-proxy and eks-pod-identity-agent."
  }
}

run "admins_get_cluster_admin" {
  command = plan

  assert {
    condition     = toset(keys(aws_eks_access_entry.admin)) == toset(var.admin_principal_arns)
    error_message = "Each admin principal must get an access entry."
  }
  assert {
    condition = alltrue([
      for a in aws_eks_access_policy_association.admin :
      a.policy_arn == "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy" && a.access_scope[0].type == "cluster"
    ])
    error_message = "Admins must get AmazonEKSClusterAdminPolicy at cluster scope."
  }
}

run "node_role_policies" {
  command = plan

  assert {
    condition = toset([for a in aws_iam_role_policy_attachment.node : a.policy_arn]) == toset([
      "arn:aws:iam::aws:policy/AmazonEKSWorkerNodePolicy",
      "arn:aws:iam::aws:policy/AmazonEKS_CNI_Policy",
      "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly",
    ])
    error_message = "The node role must have exactly the worker, CNI and ECR read-only policies."
  }
}

run "lbc_pod_identity" {
  # apply: the trust policy names the cluster's ARN, known only once the (mock) cluster exists.
  command = apply

  assert {
    condition     = aws_eks_pod_identity_association.load_balancer_controller.namespace == "kube-system"
    error_message = "The controller's association must be in kube-system."
  }
  assert {
    condition     = aws_eks_pod_identity_association.load_balancer_controller.service_account == "aws-load-balancer-controller"
    error_message = "The controller's association must be for its ServiceAccount."
  }
  assert {
    condition = (
      jsondecode(aws_iam_role.load_balancer_controller.assume_role_policy).Statement[0].Principal.Service == "pods.eks.amazonaws.com" &&
      toset(jsondecode(aws_iam_role.load_balancer_controller.assume_role_policy).Statement[0].Action) == toset(["sts:AssumeRole", "sts:TagSession"])
    )
    error_message = "The controller's role must trust EKS Pod Identity."
  }
}

run "subnets_required" {
  command = plan

  variables {
    subnet_ids = []
  }

  expect_failures = [var.subnet_ids]
}

run "addons_overwrite_bootstrapped_versions" {
  command = plan

  assert {
    condition     = alltrue([for a in aws_eks_addon.this : a.resolve_conflicts_on_create == "OVERWRITE"])
    error_message = "Managed add-ons must take over the self-managed ones EKS bootstraps (OVERWRITE)."
  }
}

run "node_group_follows_cluster_version" {
  command = plan

  variables {
    kubernetes_version = "1.35"
  }

  assert {
    condition     = aws_eks_node_group.this.version == "1.35"
    error_message = "The node group must run the cluster's Kubernetes version."
  }
}

run "public_endpoint_limited_to_cidrs" {
  command = plan

  variables {
    endpoint_public_access       = true
    endpoint_public_access_cidrs = ["203.0.113.0/24"]
  }

  assert {
    condition     = aws_eks_cluster.this.vpc_config[0].public_access_cidrs == toset(["203.0.113.0/24"])
    error_message = "The public endpoint must be limited to endpoint_public_access_cidrs."
  }
}

run "public_endpoint_needs_cidrs" {
  command = plan

  variables {
    endpoint_public_access       = true
    endpoint_public_access_cidrs = []
  }

  expect_failures = [var.endpoint_public_access_cidrs]
}

run "private_endpoint_open_to_given_networks" {
  command = plan

  variables {
    endpoint_private_access_cidrs = ["10.0.0.0/16"]
  }

  assert {
    condition = [for r in aws_vpc_security_group_ingress_rule.api : [r.cidr_ipv4, r.from_port, r.to_port, r.ip_protocol]] == [
      ["10.0.0.0/16", 443, 443, "tcp"]
    ]
    error_message = "The private endpoint must accept HTTPS from endpoint_private_access_cidrs."
  }
}

run "lbc_role_trusts_only_its_service_account" {
  command = apply

  assert {
    condition = jsondecode(aws_iam_role.load_balancer_controller.assume_role_policy).Statement[0].Condition.StringEquals == {
      "aws:RequestTag/eks-cluster-arn"            = aws_eks_cluster.this.arn
      "aws:RequestTag/kubernetes-namespace"       = "kube-system"
      "aws:RequestTag/kubernetes-service-account" = "aws-load-balancer-controller"
    }
    error_message = "The controller's role must be assumable only for its cluster, namespace and ServiceAccount."
  }
}

run "control_plane_audit_logs" {
  command = apply

  assert {
    condition     = toset(aws_eks_cluster.this.enabled_cluster_log_types) == toset(["api", "audit", "authenticator"])
    error_message = "The control plane must log api, audit and authenticator."
  }
  assert {
    condition     = aws_cloudwatch_log_group.cluster.name == "/aws/eks/t/cluster" && aws_cloudwatch_log_group.cluster.retention_in_days == 365
    error_message = "The cluster's log group must be EKS's, with a set retention (365 days by default)."
  }
}
