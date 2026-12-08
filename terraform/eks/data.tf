# Each add-on's default version for the cluster's Kubernetes version, as EKS would pick it for a new
# cluster. Read from the variable, not the cluster, so the plan shows the add-on upgrades; the add-ons
# still wait for the nodes (main.tf).
data "aws_eks_addon_version" "this" {
  for_each = local.addons

  addon_name         = each.key
  kubernetes_version = var.kubernetes_version
  most_recent        = false
}
