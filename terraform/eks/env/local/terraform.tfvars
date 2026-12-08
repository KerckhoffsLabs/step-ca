# Local development on Floci (docs/local-development.md). subnet_ids comes from TF_VAR_subnet_ids,
# which that guide writes to floci.env: Floci's default subnets.
cluster_name = "step-ca-local"
# The newest version in Floci's add-on catalog: the add-on versions are looked up for it (data.tf).
kubernetes_version     = "1.36"
endpoint_public_access = true
# Floci serves the cluster's API on localhost only.
endpoint_public_access_cidrs = ["0.0.0.0/0"]
node_min_size                = 1
node_max_size                = 1
node_desired_size            = 1
# The administrator created by the guide, whose access key floci.env sets.
admin_principal_arns = ["arn:aws:iam::000000000000:user/admin"]
