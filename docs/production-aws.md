# Production on AWS

This guide deploys step-ca on Amazon EKS with:

- the CA's private keys generated in and held by **AWS KMS**, never exportable;
- **Amazon RDS for PostgreSQL** as the database, reached over verified TLS;
- AWS access through an **IAM role for the pod** (EKS Pod Identity), with no static keys;
- an **internal Network Load Balancer** passing TLS straight to step-ca.

Everything is in one AWS account. The KMS keys are multi-Region so they can be replicated for
disaster recovery.

## Prerequisites

In AWS:

- A **VPC** with private subnets in at least two Availability Zones, with outbound internet access
  (NAT) for pulling images. The cluster and the database go into these subnets. Tag them
  `kubernetes.io/role/internal-elb=1`: the AWS Load Balancer Controller places step-ca's internal
  Network Load Balancer only in subnets with that tag.
- An **S3 bucket** for Terraform's state.
- **AWS CloudTrail** enabled (it is by default for management events, which include KMS `Sign`).

On the operator workstation, with a checkout of this repository:

- `terraform`, `aws`, `step`, `step-kms-plugin`, `helm` (`mise install` from the repository root);
- `kubectl`, `jq`, `openssl`;
- AWS credentials allowed to create the resources below.

Terraform creates every AWS resource: `terraform/eks` the cluster, and `terraform/step-ca` the CA's
keys, step-ca's IAM role and its database. Each runs once per environment, with a variables file
and a state backend file of your own, in the module's `env/<environment>/`. Make production's from
the examples there, from the repository root:

```bash
for module in eks step-ca; do
  cp terraform/$module/env/production/terraform.tfvars.example terraform/$module/env/production/terraform.tfvars
  cp terraform/$module/env/production/s3.tfbackend.example terraform/$module/env/production/s3.tfbackend
done
```

Fill them in: your subnets, admins and state bucket, and for step-ca the choices of
[pki-setup.md](pki-setup.md) step 1. The copies are git-ignored.

In `terraform/eks/env/production/terraform.tfvars`, `admin_principal_arns` must include your own IAM role: the
cluster's creator gets no access of its own. Give the role's ARN
(`arn:aws:iam::<account>:role/<name>`), not the `assumed-role` session ARN that
`aws sts get-caller-identity` prints.

Set these variables, from the repository root; the commands below use them:

```bash
export REPO=$PWD TF_ENV=production
export AWS_REGION=eu-west-1
export ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
export CLUSTER=step-ca          # cluster_name in both production terraform.tfvars
export NAMESPACE=kerckhoffslabs
export PKI=~/step-ca-pki        # the PKI directory: pki-setup.md's outputs
```

`TF_ENV` picks the environment's variables and backend files
(`env/$TF_ENV/terraform.tfvars` and `env/$TF_ENV/s3.tfbackend` in each module), so the
Terraform commands in these guides are the same locally and in production. Every `init` has
`-reconfigure`: a checkout used for the local guide too switches state backends without copying
Floci's state into your bucket.

### The EKS cluster

```bash
terraform -chdir=$REPO/terraform/eks init -reconfigure -backend-config=env/$TF_ENV/s3.tfbackend
terraform -chdir=$REPO/terraform/eks apply -var-file=env/$TF_ENV/terraform.tfvars
aws eks update-kubeconfig --name $CLUSTER
kubectl create namespace $NAMESPACE
```

The cluster has a managed node group and the `vpc-cni`, `coredns`, `kube-proxy` and
`eks-pod-identity-agent` add-ons. Only the principals in `admin_principal_arns` can use the
Kubernetes API (access entries). The API endpoint is private by default and accepts only the
networks in `endpoint_private_access_cidrs`: run `kubectl` and `helm` from one of them. A public
endpoint (`endpoint_public_access`) is limited to `endpoint_public_access_cidrs`.

Install the **AWS Load Balancer Controller**, which creates step-ca's Network Load Balancer.
Terraform created its IAM role and bound it to the controller's ServiceAccount through Pod Identity,
so the chart needs no role annotation. The chart version ships the controller version of the
policy in `terraform/eks` (`aws-load-balancer-controller-iam-policy-v3.7.1.json`): upgrade both
together.

```bash
VPC_ID=$(aws eks describe-cluster --name $CLUSTER --query cluster.resourcesVpcConfig.vpcId --output text)
helm repo add eks https://aws.github.io/eks-charts
helm install aws-load-balancer-controller eks/aws-load-balancer-controller -n kube-system \
  --version 3.7.1 --set clusterName=$CLUSTER --set region=$AWS_REGION --set vpcId=$VPC_ID \
  --set serviceAccount.name=aws-load-balancer-controller
```

## 1. Create the PKI in AWS KMS

Follow [pki-setup.md](pki-setup.md) with real AWS credentials (no `AWS_ENDPOINT_URL`). Its step 2
applies `terraform/step-ca`, which creates the keys and everything in steps 2 to 4 below: those
steps explain what it created, and step 4 finishes the database. Keep `INT_KEY_URI` in your shell,
and the output files at hand.

## 2. IAM role for step-ca (EKS Pod Identity)

`terraform/step-ca` creates the `step-ca` role (`iam.tf`):

- **Trust policy**: EKS Pod Identity (`pods.eks.amazonaws.com`) may hand it to pods.
- **Permissions**: `kms:Sign` and `kms:GetPublicKey` on the intermediate key only (and its
  disaster-recovery replicas, below). They take effect because the key policies in step 3 keep
  AWS's default statement that lets IAM policies grant access to the key. With `scep_enabled`,
  also `secretsmanager:GetSecretValue` on the SCEP RA key's secret ([intune.md](intune.md)).
- **Pod Identity association**: the role goes to the ServiceAccount `step-ca` in `$NAMESPACE`
  (`service_account` and `namespace` in the variables). The chart names the ServiceAccount after
  the Helm release, and this guide installs the release as `step-ca`: change `service_account` if
  yours differs.

To use IRSA instead, give the role an OIDC trust policy and set
`serviceAccount.annotations."eks.amazonaws.com/role-arn"` in your values. The SCEP RA key's mount
([intune.md](intune.md)) then uses IRSA too.

## 3. Key policies

Key policies are the KMS-side control (`kms.tf`). Both keep AWS's default statement
(`EnableIamPolicies`), which lets IAM policies in this account grant access to the key. That's what
makes the step-ca role's policy from step 2 work, and it keeps your administrators' IAM access to
the keys. Without it, only principals named in the key policy could use the key, and a mistake could
lock everyone out.

- **The intermediate key** also names the step-ca role explicitly (`StepCaSigns`), limited to
  signing and reading the public key.
- **The root key** (path A) explicitly denies the step-ca role everything (`NeverStepCa`). An
  explicit deny wins over any IAM policy, so step-ca can never use the root, even if someone later
  grants it too much. The root key is also disabled except during the ceremony and renewals
  (`root_key_enabled`, see [pki-setup.md](pki-setup.md#protect-the-root-key-path-a-production)).

Both keys have `prevent_destroy`: Terraform refuses any plan that would delete or replace them, such
as `terraform destroy` or a changed key type.

## 4. Database on RDS

`terraform/step-ca` creates a dedicated RDS for PostgreSQL instance (`rds.tf`), in the cluster's
subnets, reachable on port 5432 from the cluster security group only. Its master user is `postgres`,
with a password RDS generates and keeps in Secrets Manager. It also generates the password of the
`stepca` role and stores it in Secrets Manager, without it ever being in Terraform's state.

Create the role and database inside PostgreSQL, from a throwaway pod (the instance is private).
Show the two passwords first:

```bash
RDS_HOST=$(terraform -chdir=$REPO/terraform/step-ca output -raw db_host)
aws secretsmanager get-secret-value --query SecretString --output text \
  --secret-id "$(terraform -chdir=$REPO/terraform/step-ca output -raw db_master_secret_arn)" \
  | jq -r .password
aws secretsmanager get-secret-value --query SecretString --output text \
  --secret-id "$(terraform -chdir=$REPO/terraform/step-ca output -raw db_stepca_secret_arn)"
kubectl -n $NAMESPACE run psql --rm -it --image=postgres:18 --restart=Never -- \
  psql "host=$RDS_HOST user=postgres dbname=postgres sslmode=require"
```

`psql` asks for the master password (the first one). Then create the role, give it the `stepca`
password (the second) when `\password` asks for it, and create the database:

```sql
CREATE ROLE stepca LOGIN;
\password stepca
GRANT stepca TO postgres;
CREATE DATABASE stepca OWNER stepca;
```

`\password` sends the password hashed, so it never appears in a SQL statement, which PostgreSQL
could log.

The `GRANT` is needed because the RDS master user isn't a real superuser: since PostgreSQL 16 it
must be a member of a role to create a database owned by it.

step-ca creates its own tables on first start.

Give step-ca the `stepca` password in a Secret:

```bash
kubectl -n $NAMESPACE create secret generic step-ca-db --from-file=password=<(
  aws secretsmanager get-secret-value --query SecretString --output text \
    --secret-id "$(terraform -chdir=$REPO/terraform/step-ca output -raw db_stepca_secret_arn)" \
  | tr -d '\n')
```

The password reaches `kubectl` through a file descriptor, never on its command line; `tr` drops
the newline the AWS CLI adds.

Give step-ca the RDS certificate authorities so it can verify the database's certificate
(`sslmode=verify-full`). The step-ca image is minimal and doesn't contain them:

```bash
curl -fsSo rds-ca.pem https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem
kubectl -n $NAMESPACE create configmap rds-ca-bundle --from-file=ca.pem=rds-ca.pem
```

To rotate the `stepca` password, bump `secret_string_wo_version` in `rds.tf` and apply. Then, in
`psql` as above, run `\password stepca` with the new password, and replace the Secret: the same
`kubectl create secret` command with `--dry-run=client -o yaml | kubectl replace -f -` appended.
Restart step-ca (`kubectl -n $NAMESPACE rollout restart deployment/step-ca`), which reads the
password when it starts. If you sync the password some other way
(for example External Secrets from Secrets Manager into `step-ca-db`), only the Secret's name and
key matter to the chart.

**With OCSP** (`ocsp_enabled = true` in `terraform/step-ca`, [ocsp.md](ocsp.md)), the OCSP
responder, step-ocsp, reads this database with a second role, `stepocsp`. Terraform generates its
password into Secrets Manager (`step-ca/db-stepocsp`, output `db_stepocsp_secret_arn`) the same
way. The role may only `SELECT` the issued and revoked certificates (`x509_certs`,
`revoked_x509_certs`): no writes, no other table. Create it once step-ca has created its tables,
in `psql` as above, with its Secret `step-ocsp-db`
([ocsp.md](ocsp.md#3-the-database-role) step 3).

## 5. Image pull secret (private GHCR package only)

Skip this if the image is public. Otherwise, with a GitHub token that has `read:packages`, and
your GitHub user name in place of `GITHUB_USER`:

```bash
read -rs GHCR_TOKEN
printf '%s:%s' GITHUB_USER "$GHCR_TOKEN" | base64 -w0 \
  | jq -R '{auths: {"ghcr.io": {auth: .}}}' \
  | kubectl -n $NAMESPACE create secret generic ghcr-pull \
      --type=kubernetes.io/dockerconfigjson --from-file=.dockerconfigjson=/dev/stdin
unset GHCR_TOKEN
```

The token goes through pipes only, never on a command line.

and uncomment `imagePullSecrets` in your values.

## 6. Install step-ca

Every release (`v*` tag) publishes the chart to GHCR with the same version as the images, already
pointing at that release's step-ca image. Install it from there:

```bash
CHART=oci://ghcr.io/<owner>/<repo>/charts/step-ca
CHART_VERSION=X.Y.Z    # the release version, without "v"
```

and use `"$CHART" --version "$CHART_VERSION"` instead of `$REPO/helm/step-ca` in the commands below. If the
package is private, log in first: `helm registry login ghcr.io` with a token that has
`read:packages`. Installing from a checkout of this repository (`helm/step-ca`) works too; then set
`image.repository` and `image.tag` yourself.

Copy `helm/step-ca/env/production/values.example.yaml` to `helm/step-ca/env/production/values.yaml`
(git-ignored) and replace the placeholders:

- `image.repository` and `image.tag` (only when installing from a checkout);
- `ca.dnsNames`;
- `kms.region`;
- `db.host`.

The provisioners come from `$PKI/provisioners.json`, made in pki-setup.md step 5. Keep it, and your
values file, in your deployment repository: from now on, a provisioner change is a reviewed change
to that file and a `helm upgrade` ([administration.md](administration.md#the-provisioners-file)).

Install with **one replica** first: on an empty database, two replicas starting together race to
create step-ca's tables, and one of them fails. Then go to two:

```bash
helm install step-ca $REPO/helm/step-ca -n $NAMESPACE -f $REPO/helm/step-ca/env/production/values.yaml \
  -f $PKI/provisioners.json \
  --set-file certificates.root=$PKI/root_ca.crt \
  --set-file certificates.intermediate=$PKI/intermediate_ca.crt \
  --set kms.intermediateKey="$INT_KEY_URI" \
  --set replicaCount=1
kubectl -n $NAMESPACE rollout status deployment/step-ca
kubectl -n $NAMESPACE logs deployment/step-ca | grep -E "Serving"
```

The log shows step-ca serving HTTPS. Then switch to the values file's `replicaCount` (2):

```bash
helm upgrade step-ca $REPO/helm/step-ca -n $NAMESPACE --reset-then-reuse-values \
  -f $REPO/helm/step-ca/env/production/values.yaml -f $PKI/provisioners.json \
  --set replicaCount=2
kubectl -n $NAMESPACE rollout status deployment/step-ca
```

Create a DNS record for each name in `ca.dnsNames`, pointing at the load balancer:

```bash
kubectl -n $NAMESPACE get service step-ca -o jsonpath='{.status.loadBalancer.ingress[0].hostname}'
```

## 7. Verify

First check that EKS injected the pod's AWS credentials (a projected `eks-pod-identity-token`
volume):

```bash
kubectl -n $NAMESPACE get pod -l app.kubernetes.io/name=step-ca -o yaml | grep -c eks-pod-identity-token
```

A count of 0 means the Pod Identity association doesn't match the namespace and ServiceAccount
(step 2), so step-ca can't reach KMS.

From a machine that can reach the load balancer (inside the VPC, for an internal one):

```bash
export STEPPATH=~/.step-prod
step ca bootstrap --ca-url https://ca.internal.example.com \
  --fingerprint "$(step certificate fingerprint $PKI/root_ca.crt)"
step ca health
step ca certificate test.example.com test.crt test.key --provisioner ops
step certificate verify test.crt --roots $PKI/root_ca.crt && echo OK
```

Then confirm in CloudTrail that the signature was made **by the step-ca role, with the intermediate
key**. The local emulator enforces the same policies but records no CloudTrail events, so this is
where AWS itself confirms them:

```bash
aws cloudtrail lookup-events --lookup-attributes AttributeKey=EventName,AttributeValue=Sign \
  --max-results 5 --query 'Events[].CloudTrailEvent' --output text \
  | jq -r '[.userIdentity.arn, .requestParameters.keyId, .errorCode // "ok"] | @tsv'
```

You should see `assumed-role/step-ca/...`, the intermediate key, and `ok`. If it shows nothing yet, CloudTrail
hasn't delivered the events: run it again. Check that the CA's own names are refused
([administration.md](administration.md#reserve-the-cas-names)), then add the provisioners your
clients need (the same page).

## Exposure: internal or internet-facing

The example values create an **internal** NLB, reachable only from inside the VPC (and networks
connected to it). That's the safe default.

**Intune devices enrolling over SCEP don't need this.** They use a separate, SCEP-only endpoint
that can be internet-facing while the CA stays internal ([intune.md](intune.md)).

Other clients may need the CA itself from the internet, for example ACME clients outside the VPC.
In that case:

1. Change `service.beta.kubernetes.io/aws-load-balancer-scheme` to `internet-facing`.
2. Add the public DNS name to `ca.dnsNames` (the chart denies it to every provisioner,
   [administration.md](administration.md#reserve-the-cas-names)).
3. Restrict who can connect, where you can, with
   `service.beta.kubernetes.io/load-balancer-source-ranges` or the NLB's security group.
4. `helm upgrade`.

There's no admin API to expose: remote administration is off, and provisioners change only through
`helm upgrade`. What an internet-facing CA does expose is every JWK provisioner's encrypted private
key, on its public `/provisioners` endpoint: anyone can download it and try to guess its password
offline. Before going public, give every JWK provisioner that stays a long random password, or
replace it with an OIDC provisioner backed by your identity provider.

Don't put an HTTP Ingress or a TLS-terminating load balancer in front of the main `step-ca`
Service. ACME and the `step` CLI's certificate renewal rely on step-ca terminating TLS itself. (The SCEP-only Service is
different: its load balancer terminates TLS, see [intune.md](intune.md).)

## Database password rotation

step-ca reads the password from the `step-ca-db` Secret when the pod starts. After changing it in
RDS and in the Secret, restart the pod:

```bash
kubectl -n $NAMESPACE rollout restart deployment/step-ca
```

## Upgrades

To change values or move to a new image tag:

```bash
helm upgrade step-ca $REPO/helm/step-ca -n $NAMESPACE --reset-then-reuse-values \
  -f $REPO/helm/step-ca/env/production/values.yaml -f $PKI/provisioners.json
```

`--reset-then-reuse-values` keeps the values you set at install time (certificates, key URI)
while picking up new defaults from a newer chart version. Coming from a chart version with
`bootstrapAdmin`, migrate first ([administration.md](administration.md#migrate-from-remote-administration)).

The pods restart automatically, one at a time, when values change `ca.json` (provisioners
included) or the chart's certificates ConfigMap.
It does **not** restart when something the chart only references changes:
`certificates.existingConfigMap`, `rds-ca-bundle`, or the `step-ca-db` password. After changing one
of those, run `kubectl -n $NAMESPACE rollout restart deployment/step-ca`. To renew the intermediate
certificate, see [pki-setup.md](pki-setup.md#renewing-the-intermediate).

## Optional: disaster recovery in a second region

The keys are multi-Region, so a replica of the intermediate key can exist in another region. Its
key ID is the same; only the region differs.

```bash
DR_REGION=eu-central-1
INT_KEY_ID=$(terraform -chdir=$REPO/terraform/step-ca output -raw intermediate_key_id)
aws kms replicate-key --key-id "$INT_KEY_ID" --replica-region $DR_REGION \
  --policy "$(aws kms get-key-policy --key-id "$INT_KEY_ID" --query Policy --output text)"
```

Allow the step-ca role to use the replica too: add its ARN to `intermediate_replica_key_arns` in
`terraform/step-ca/env/production/terraform.tfvars`, and apply `terraform/step-ca` again:

```text
intermediate_replica_key_arns = ["arn:aws:kms:<DR_REGION>:<ACCOUNT_ID>:key/<INT_KEY_ID>"]
```

The replica itself isn't managed by Terraform, and its key policy is a copy, made once: a later
change to the primary's policy (by Terraform, for example `ca_key_signer_arns`) doesn't reach it.
Copy it again after each such change:

```bash
aws kms put-key-policy --key-id "$INT_KEY_ID" --region $DR_REGION --policy-name default \
  --policy "$(aws kms get-key-policy --key-id "$INT_KEY_ID" --query Policy --output text)"
```

A step-ca deployment in that region uses the same certificates, the same `INT_KEY_URI`, and
`kms.region: <DR_REGION>`. Certificates it issues chain to the same root.

Replicate the root key only if root ceremonies must be possible from the second region. The
database, the EKS cluster and DNS failover are outside the scope of this guide.
