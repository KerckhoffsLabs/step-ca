variable "cluster_name" {
  description = "Name of the EKS cluster."
  type        = string
}

variable "kubernetes_version" {
  description = "Kubernetes version of the cluster and its node group. EKS upgrades an existing cluster one minor version at a time."
  type        = string
  default     = "1.37"
}

variable "subnet_ids" {
  description = "Existing subnets for the cluster and its nodes: the VPC's private subnets, in at least two Availability Zones."
  type        = list(string)

  validation {
    condition     = length(var.subnet_ids) >= 2
    error_message = "EKS needs at least two subnets, in different Availability Zones."
  }
}

variable "endpoint_public_access" {
  description = "Whether the Kubernetes API is reachable from the internet."
  type        = bool
  default     = false
}

variable "endpoint_private_access" {
  description = "Whether the Kubernetes API is reachable from inside the VPC."
  type        = bool
  default     = true
}

variable "endpoint_public_access_cidrs" {
  description = "Networks (CIDR) allowed to reach the public endpoint. Required when endpoint_public_access is true."
  type        = list(string)
  default     = []

  validation {
    condition     = !var.endpoint_public_access || length(var.endpoint_public_access_cidrs) > 0
    error_message = "With endpoint_public_access, list the networks allowed to reach it in endpoint_public_access_cidrs."
  }
}

variable "endpoint_private_access_cidrs" {
  description = "Networks (CIDR) inside or connected to the VPC allowed to reach the private endpoint, where kubectl and helm run."
  type        = list(string)
  default     = []
}

variable "node_instance_types" {
  description = "Instance types of the managed node group."
  type        = list(string)
  default     = ["t3.medium"]
}

variable "node_min_size" {
  description = "Minimum number of nodes."
  type        = number
  default     = 2
}

variable "node_max_size" {
  description = "Maximum number of nodes."
  type        = number
  default     = 3
}

variable "node_desired_size" {
  description = "Number of nodes to start with."
  type        = number
  default     = 2
}

variable "admin_principal_arns" {
  description = "IAM users or roles given cluster-admin through access entries: role ARNs (arn:aws:iam::<account>:role/<name>), not the assumed-role session ARNs sts get-caller-identity prints. The cluster's creator gets no access of its own."
  type        = list(string)
  default     = []
}

variable "tags" {
  description = "Tags added to every resource."
  type        = map(string)
  default     = {}
}

variable "control_plane_log_retention_days" {
  description = "Days CloudWatch keeps the control plane's logs (api, audit, authenticator)."
  type        = number
  default     = 365
}
