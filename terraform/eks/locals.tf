locals {
  # The EKS add-ons the cluster runs as managed add-ons.
  addons = toset(["vpc-cni", "coredns", "kube-proxy", "eks-pod-identity-agent"])
}
