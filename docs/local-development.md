# Local development with Floci

This guide runs the production setup of [production-aws.md](production-aws.md) on your machine, with
[Floci](https://github.com/floci-io/floci), an AWS emulator, standing in for the AWS account:

- **EKS**: a Kubernetes cluster (k3s, one node), reached with `aws eks update-kubeconfig`;
- **KMS**: the CA's keys, which step-ca reaches through an IAM role and **EKS Pod Identity**;
- **RDS for PostgreSQL**: a real PostgreSQL, reached over `verify-full` TLS;
- **ECR**: the registry the cluster pulls the images you build from;
- **IAM**, which Floci enforces here, so a permission mistake fails locally as it would on AWS.

You create these AWS resources with the repository's Terraform code (`terraform/eks` and
`terraform/step-ca`), the same code as in production, and then follow the production guide itself.
Only the differences are listed here.

Everything here is for testing only: Floci, its CA and its keys live on your machine, and the
passwords are written to a working directory.

## Prerequisites

- **Docker**, with the Compose plugin (`docker compose version`). Floci starts the cluster and the
  database as containers of its own, through the Docker socket, and the cluster runs privileged.
  Rootless Docker and Podman don't work. **Linux only**: your machine reaches the emulated load
  balancers directly on Floci's Docker networks, which Docker Desktop (macOS, Windows) doesn't
  allow. Tested with Docker Engine.
- About 1 GiB of free memory for Floci, the cluster and the database.
- `kubectl`.
- The tools pinned in the repository's `mise.toml` (terraform, helm, step, step-kms-plugin, aws
  CLI), installed from the repository root:

  ```bash
  mise install
  ```

- `jq`, `openssl` and `dig`, and `sudo` to add the load balancers' names to `/etc/hosts`.

## 1. Start Floci

From the repository root:

```bash
export REPO=$PWD
docker compose -f docs/dev/compose.yaml up -d
until curl -fs http://localhost:4566/_floci/health >/dev/null; do sleep 2; done
```

`docs/dev/compose.yaml` runs Floci on `localhost:4566` (HTTP and HTTPS, with its own CA), keeps its
state in the `floci_floci-data` volume, and enforces IAM. It comes back with Docker after a reboot
and brings the cluster and the database back with it.

## 2. Point your shell at Floci

Work in a directory outside the repository. It ends up holding Floci's CA, an access key, the
cluster's kubeconfig and the PKI files:

```bash
mkdir -p ~/step-ca-local && cd ~/step-ca-local
curl -fsS http://localhost:4566/_floci/ca.pem -o floci-ca.pem
```

Floci's API is served over HTTPS with that CA. Create an administrator with an access key: Floci
accepts its default `test` keys for most calls, but refuses them for signing in to the cluster.

```bash
export AWS_REGION=us-east-1 AWS_ENDPOINT_URL=https://localhost:4566 AWS_CA_BUNDLE=$PWD/floci-ca.pem
export AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null AWS_PAGER=
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test
aws iam create-user --user-name admin
aws iam attach-user-policy --user-name admin --policy-arn arn:aws:iam::aws:policy/AdministratorAccess
read -r KEY_ID KEY_SECRET < <(aws iam create-access-key --user-name admin \
  --query 'AccessKey.[AccessKeyId,SecretAccessKey]' --output text)
```

Terraform puts the cluster in Floci's default subnets:

```bash
SUBNETS=$(aws ec2 describe-subnets --filters Name=default-for-az,Values=true \
  --query 'Subnets[].SubnetId' --output json | jq -c .)
```

Write it all to a file to source in every shell that works with the local setup. It also sets the
variables of the production guide:

```bash
cat > floci.env <<EOF
export AWS_REGION=us-east-1
export AWS_ENDPOINT_URL=https://localhost:4566
export AWS_CA_BUNDLE=$HOME/step-ca-local/floci-ca.pem
# Floci's administrator. Ignore the AWS CLI's own files, so no profile or SSO session gets in the way.
export AWS_ACCESS_KEY_ID=$KEY_ID AWS_SECRET_ACCESS_KEY=$KEY_SECRET
unset AWS_PROFILE AWS_SESSION_TOKEN
export AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null AWS_PAGER=
# The local cluster's kubeconfig, apart from ~/.kube/config.
export KUBECONFIG=$HOME/step-ca-local/kubeconfig
# The production guide's variables.
export ACCOUNT_ID=000000000000 CLUSTER=step-ca-local NAMESPACE=kerckhoffslabs PKI=$HOME/step-ca-local
# Terraform: the repository, the modules' env/local files, and the cluster's subnets.
export REPO=$REPO TF_ENV=local TF_VAR_subnet_ids='$SUBNETS'
EOF
chmod 600 floci.env
. ./floci.env
aws sts get-caller-identity --query Arn --output text
```

The last command prints `arn:aws:iam::000000000000:user/admin`.

Create the bucket that holds Terraform's state, in Floci's S3:

```bash
aws s3api create-bucket --bucket pki-terraform-state
```

## 3. Create the EKS cluster

```bash
terraform -chdir=$REPO/terraform/eks init -reconfigure -backend-config=env/$TF_ENV/s3.tfbackend
terraform -chdir=$REPO/terraform/eks apply -var-file=env/$TF_ENV/terraform.tfvars
aws eks update-kubeconfig --name $CLUSTER
kubectl get nodes
```

This is the production cluster's code (production-aws.md, "The EKS cluster"), with
`terraform/eks/env/local/terraform.tfvars`: one node, a public API endpoint, and the `admin` user as the cluster's
administrator. `kubectl` signs in with `aws eks get-token`, so it
needs `floci.env` sourced, like everything else in this guide.

Create the namespace and make it the default, so the commands below need no `-n`:

```bash
kubectl create namespace $NAMESPACE
kubectl config set-context --current --namespace $NAMESPACE
```

Install the **AWS Load Balancer Controller**, as in production (production-aws.md, "The EKS
cluster"): it creates step-ca's load balancers. `terraform/eks` created its role. Floci's subnets
don't carry the load balancer tags production's prerequisites ask for, so tag them first:

```bash
for subnet in $(echo "$TF_VAR_subnet_ids" | jq -r '.[]'); do
  aws ec2 create-tags --resources $subnet \
    --tags Key=kubernetes.io/role/internal-elb,Value=1 Key=kubernetes.io/role/elb,Value=1
done
VPC_ID=$(aws eks describe-cluster --name $CLUSTER --query cluster.resourcesVpcConfig.vpcId --output text)
helm repo add eks https://aws.github.io/eks-charts
helm install aws-load-balancer-controller eks/aws-load-balancer-controller -n kube-system \
  --version 3.7.1 --set clusterName=$CLUSTER --set region=$AWS_REGION --set vpcId=$VPC_ID \
  --set serviceAccount.name=aws-load-balancer-controller
kubectl -n kube-system rollout status deployment/aws-load-balancer-controller
```

Floci's load balancers reach the cluster's node, not its pods: the local values target NodePorts
(`instance` targets) where production targets pod IPs.

## 4. Create step-ca's AWS resources

This is step 2 of [pki-setup.md](pki-setup.md), done here: `terraform/step-ca` creates the CA's KMS
keys (`RSA_2048`, for the Intune walkthrough, in `terraform/step-ca/env/local/terraform.tfvars`), step-ca's IAM
role and Pod Identity association, its RDS instance, and the secret for the Intune walkthrough's RA
key (`scep_enabled`), still empty. The root key is enabled for the ceremony.

```bash
cd ~/step-ca-local
terraform -chdir=$REPO/terraform/step-ca init -reconfigure -backend-config=env/$TF_ENV/s3.tfbackend
terraform -chdir=$REPO/terraform/step-ca apply -var-file=env/$TF_ENV/terraform.tfvars -var root_key_enabled=true
for output in db_host:RDS_HOST root_key_id:ROOT_KEY_ID intermediate_key_id:INT_KEY_ID \
  intermediate_key_uri:INT_KEY_URI; do
  echo "export ${output#*:}=$(terraform -chdir=$REPO/terraform/step-ca output -raw ${output%:*})"
done >> floci.env
. ./floci.env
echo "$RDS_HOST"
```

The instance is a PostgreSQL container behind an RDS endpoint name
(`step-ca.<id>.us-east-1.rds.amazonaws.com`, port 5432), which the cluster's pods resolve. Its TLS
certificate is issued by Floci's CA.

## 5. Build the step-ca image and push it to ECR

From the repository root, with `floci.env` sourced:

```bash
REGISTRY=$ACCOUNT_ID.dkr.ecr.$AWS_REGION.localhost:4566
aws ecr create-repository --repository-name step-ca
aws ecr get-login-password | docker login -u AWS --password-stdin $REGISTRY
docker build -t $REGISTRY/step-ca:dev images/step-ca
docker push $REGISTRY/step-ca:dev
```

The build compiles step-ca from source. The cluster pulls the
image under its AWS name, `000000000000.dkr.ecr.us-east-1.amazonaws.com/step-ca:dev`, which Floci
serves from its registry; `helm/step-ca/env/local/values.yaml` uses that name.

## 6. Follow the production guide

Do steps 1 to 4 of [production-aws.md](production-aws.md) as written, in `~/step-ca-local` with
`floci.env` sourced. Skip its prerequisites block: `floci.env` already sets the variables, and the
namespace exists. The differences:

- **Step 1** ([pki-setup.md](pki-setup.md)): work in `~/step-ca-local`, not `~/step-ca-pki`.
  **Path A** (new root). In its step 1, set only the shell variables: the key types are already in
  `terraform/step-ca/env/local/terraform.tfvars`. Skip its step 2: step 4 above applied it, and `floci.env` holds the key IDs. Then
  do steps 3A to 5, and disable the root key ("Protect the root key").
- **Step 4**: `RDS_HOST` is already set. For the CA bundle, give step-ca Floci's CA instead of
  AWS's RDS bundle:

  ```bash
  kubectl create configmap rds-ca-bundle --from-file=ca.pem=floci-ca.pem
  ```

Skip step 5: the image is in Floci's ECR. Then, instead of steps 6 and 7, install step-ca from the
repository root with the local values, which are the production values with local names, and the
provisioners file from pki-setup.md step 5. As in production, install with one replica, so that two
replicas don't race to create the tables in the empty database (two come below):

```bash
helm install step-ca helm/step-ca -f helm/step-ca/env/local/values.yaml \
  -f $PKI/provisioners.json \
  --set db.host="$RDS_HOST" \
  --set-file certificates.root=$PKI/root_ca.crt \
  --set-file certificates.intermediate=$PKI/intermediate_ca.crt \
  --set kms.intermediateKey="$INT_KEY_URI" \
  --set replicaCount=1
kubectl rollout status deployment/step-ca
kubectl logs deployment/step-ca | grep -E "Serving"
```

Keep the release name `step-ca` and the namespace `kerckhoffslabs`: the local values and the Intune
mock use the resulting names (`step-ca.kerckhoffslabs.svc`).

Expected:

```text
Serving HTTPS on :9000 ...
```

step-ca got its AWS credentials from EKS Pod Identity, as in production (the count is not 0):

```bash
kubectl get pod -l app.kubernetes.io/name=step-ca -o yaml | grep -c eks-pod-identity-token
```

The controller gives the `step-ca` Service an internal Network Load Balancer, as in production,
which passes TLS straight to step-ca. Floci gives each load balancer addresses of its own on its
Docker network, which your machine reaches, and answers for their names on its own address. Name
it `ca.kerckhoffslabs.local`, one of the CA's `dnsNames` in the local values, in `/etc/hosts`:

```bash
until LB=$(kubectl get service step-ca -o jsonpath='{.status.loadBalancer.ingress[0].hostname}'); \
  [ -n "$LB" ]; do sleep 5; done
FLOCI_IP=$(docker inspect -f '{{(index .NetworkSettings.Networks "floci_default").IPAddress}}' floci)
echo "$(dig +short @$FLOCI_IP $LB | head -1) ca.kerckhoffslabs.local" | sudo tee -a /etc/hosts
```

The addresses change with every new environment: [Cleanup](#cleanup) removes the line.

Now go to two replicas, as in production. Do it after reading the load balancer's name: on Floci's
cluster, a change in step-ca's pods clears that name from the Service (the load balancer and its
addresses stay).

```bash
helm upgrade step-ca helm/step-ca --reset-then-reuse-values \
  -f helm/step-ca/env/local/values.yaml -f $PKI/provisioners.json --set replicaCount=2
kubectl rollout status deployment/step-ca
```

## 7. Get a test certificate

Use a separate `step` configuration for this CA, so your personal `~/.step` stays untouched:

```bash
export STEPPATH=~/step-ca-local/.step
step ca bootstrap --ca-url https://ca.kerckhoffslabs.local \
  --fingerprint "$(step certificate fingerprint $PKI/root_ca.crt)"
step ca health
```

`step ca health` prints `ok`. Request a certificate with the `ops` provisioner; `step` asks for
the provisioner password you chose in pki-setup.md:

```bash
cd ~/step-ca-local
step ca certificate test.local test.crt test.key --provisioner ops
step certificate verify test.crt --roots root_ca.crt && echo OK
step certificate inspect test.crt --short
```

That certificate was signed by the intermediate key in Floci's KMS, with the step-ca role's
credentials, through the same calls step-ca makes against AWS in production. Floci records no
CloudTrail events, so the production guide's CloudTrail check doesn't apply; Floci's own log shows
the calls (`docker logs floci 2>&1 | grep "kms action"`).

The CA's own names are denied to every provisioner, as in production
([administration.md](administration.md#reserve-the-cas-names)):

```bash
step ca certificate step-ca.kerckhoffslabs.svc test.crt test.key --provisioner ops
```

It's refused: `dns name "step-ca.kerckhoffslabs.svc" not allowed`.

Next: [administration.md](administration.md) shows how to add provisioners.

## SCEP with the Intune mock

This runs the whole Intune enrollment flow locally, without Microsoft: step-ca's SCEP provisioner,
the step-intune bridge (`helm/step-intune`) and its revocation CronJob, and the **Intune mock**
(`docs/dev/intune-mock.yaml`) standing in for Entra ID and Intune. A SCEP client (`scepclient`, pinned in `mise.toml`) plays the
device, from your machine, through the PKI hostname `pki.kerckhoffslabs.local`. It's the
production setup from [intune.md](intune.md), except for the mock, the certificates issued by hand
and the bridge's Secrets created with `kubectl`.

**The CA keys must be RSA** (Windows and Intune require it). If you created the PKI with the
ECDSA defaults, start over with RSA: follow [Cleanup](#cleanup) to remove everything, then redo
this guide from step 1 with `RSA_2048` for both keys in `terraform/step-ca/env/local/terraform.tfvars` (the
default there).

Every command below runs with `floci.env` sourced.

### 1. Build the bridge and mock images

From the repository root:

```bash
REGISTRY=$ACCOUNT_ID.dkr.ecr.$AWS_REGION.localhost:4566
for image in step-intune intune-mock; do
  aws ecr create-repository --repository-name $image
  docker build -t $REGISTRY/$image:dev images/$image
  docker push $REGISTRY/$image:dev
done
```

If `docker push` is refused, log in again (`aws ecr get-login-password | docker login ...`, as in
step 5).

### 2. Issue the RA, bridge and mock certificates

In `~/step-ca-local`, with `floci.env` sourced (it holds `$INT_KEY_URI`). All three are signed by the
intermediate key in Floci, with your administrator's credentials.

The RA certificate, for SCEP. It must be an RSA leaf issued by the intermediate:

```bash
KMS="awskms:region=$AWS_REGION"
cat > ra.tpl <<'EOF'
{
  "subject": {{ toJson .Subject }},
  "keyUsage": ["digitalSignature", "keyEncipherment"],
  "basicConstraints": {"isCA": false}
}
EOF
step certificate create "Intune SCEP RA" ra.crt ra.key --template ra.tpl \
  --ca intermediate_ca.crt --ca-kms "$KMS" --ca-key "$INT_KEY_URI" \
  --kty RSA --size 2048 --not-after 8760h --no-password --insecure
```

TLS certificates for the bridge and the mock, for their Service names:

```bash
for name in step-intune intune-mock; do
  step certificate create "$name.$NAMESPACE.svc" $name.crt $name.key --profile leaf \
    --san "$name.$NAMESPACE.svc" --bundle \
    --ca intermediate_ca.crt --ca-kms "$KMS" --ca-key "$INT_KEY_URI" \
    --not-after 2160h --no-password --insecure
done
```

The load balancer's TLS certificate, for the PKI hostname, in Floci's ACM as in production:

```bash
step certificate create pki.kerckhoffslabs.local pki.crt pki.key --profile leaf \
  --san pki.kerckhoffslabs.local \
  --ca intermediate_ca.crt --ca-kms "$KMS" --ca-key "$INT_KEY_URI" \
  --kty RSA --size 2048 --not-after 2160h --no-password --insecure
CERT_ARN=$(aws acm import-certificate --certificate fileb://pki.crt --private-key fileb://pki.key \
  --certificate-chain fileb://intermediate_ca.crt --query CertificateArn --output text)
```

### 3. Turn on SCEP in step-ca

Install the Secrets Store CSI Driver and its AWS provider, which mount the RA key into step-ca, as
in production ([intune.md](intune.md#before-you-start)). Locally, point the provider at Floci: Floci
gives its address only to pods with a Pod Identity association, and the provider's own pod has
none, so without it the provider would ask AWS for the key:

```bash
helm repo add aws-secrets-manager https://aws.github.io/secrets-store-csi-driver-provider-aws
helm install secrets-provider-aws aws-secrets-manager/secrets-store-csi-driver-provider-aws \
  -n kube-system --version 3.2.0
FLOCI_IP=$(docker inspect -f '{{(index .NetworkSettings.Networks "floci_default").IPAddress}}' floci)
kubectl -n kube-system set env daemonset/secrets-provider-aws-secrets-store-csi-driver-provider-aws \
  AWS_ENDPOINT_URL=http://$FLOCI_IP:4566
kubectl -n kube-system rollout status daemonset/secrets-provider-aws-secrets-store-csi-driver-provider-aws
```

Store the RA key in the secret `terraform/step-ca` created (`scep_enabled` in `terraform/step-ca/env/local/terraform.tfvars`), and
the bridge's and the mock's certificates in Secrets, from `~/step-ca-local`:

```bash
aws secretsmanager put-secret-value --secret-id step-ca/scep-ra-key --secret-string file://ra.key
kubectl create secret tls step-intune-tls --cert=step-intune.crt --key=step-intune.key
kubectl create secret tls intune-mock-tls --cert=intune-mock.crt --key=intune-mock.key
```

From the repository root, turn SCEP on: in `helm/step-ca/env/local/values.yaml`, uncomment the three
`enabled: true` lines, under `scep:`, `ingress:` and `crl:`. step-ca then mounts the RA key from
Floci's Secrets Manager, with its own role. They publish SCEP over HTTPS and the
certificate revocation list over HTTP on `pki.kerckhoffslabs.local`, through an Application Load
Balancer, as in production ([intune.md](intune.md#2-turn-on-scep-the-crl-and-the-pki-hostname)).
The CRL's address, `idpURL`, comes from that hostname: `http://pki.kerckhoffslabs.local/crl`.
Keeping them in the file, rather than in `--set` flags, means later upgrades with that file keep
SCEP on. Give the load balancer its certificate:

```bash
helm upgrade step-ca helm/step-ca --reset-then-reuse-values -f helm/step-ca/env/local/values.yaml \
  --set-string "ingress.annotations.alb\.ingress\.kubernetes\.io/certificate-arn=$CERT_ARN"
kubectl rollout status deployment/step-ca
```

The two Ingresses, `step-ca-scep` and `step-ca-crl`, share one load balancer. Name it in
`/etc/hosts`, as for the CA:

```bash
until ALB=$(kubectl get ingress step-ca-scep -o jsonpath='{.status.loadBalancer.ingress[0].hostname}'); \
  [ -n "$ALB" ]; do sleep 5; done
FLOCI_IP=$(docker inspect -f '{{(index .NetworkSettings.Networks "floci_default").IPAddress}}' floci)
echo "$(dig +short @$FLOCI_IP $ALB | head -1) pki.kerckhoffslabs.local" | sudo tee -a /etc/hosts
```

### 4. Start the mock

```bash
kubectl apply -f docs/dev/intune-mock.yaml
kubectl rollout status deployment/intune-mock
```

### 5. Add the SCEP provisioner and the revocation provisioner

From `~/step-ca-local`, add both to the provisioners file, as in
[intune.md](intune.md#3-scep-provisioner-and-webhooks) steps 3 and 5. The certificate template is
step-ca's default one, for client authentication only, plus the CRL's address: the same as the
CRL's own, `idpURL`.

```bash
cd ~/step-ca-local
cat > scep.tpl <<EOF
{
  "subject": {{ toJson .Subject }},
  "sans": {{ toJson .SANs }},
{{- if typeIs "*rsa.PublicKey" .Insecure.CR.PublicKey }}
  "keyUsage": ["keyEncipherment", "digitalSignature"],
{{- else }}
  "keyUsage": ["digitalSignature"],
{{- end }}
  "extKeyUsage": ["clientAuth"],
  "crlDistributionPoints": ["http://pki.kerckhoffslabs.local/crl"]
}
EOF
BRIDGE=https://step-intune.$NAMESPACE.svc
jq --rawfile tpl scep.tpl --arg crt "$(openssl base64 -A -in ra.crt)" --arg bridge "$BRIDGE" \
   '.provisioners += [{
      type: "SCEP", name: "intune",
      includeRoot: true, encryptionAlgorithmIdentifier: 2,
      decrypterCertificate: $crt,
      decrypterKey: "softkms:path=/etc/step-ca/scep/ra.key",
      claims: {defaultTLSCertDuration: "720h", maxTLSCertDuration: "720h"},
      options: {
        x509: {template: $tpl},
        webhooks: [
          {name: "intune-challenge", kind: "SCEPCHALLENGE", certType: "X509", url: ($bridge + "/validate")},
          {name: "intune-notify", kind: "NOTIFYING", certType: "X509", url: ($bridge + "/notify")}
        ]}}]' \
   $PKI/provisioners.json > provisioners.new && mv provisioners.new $PKI/provisioners.json
```

The revocation CronJob's provisioner, which can only revoke: its certificate template always fails.
Its key and password go into a Secret in the next step:

```bash
openssl rand -hex 32 | tr -d '\n' > revoke.pass
step crypto jwk create revoke.pub.json revoke.key.json --kty EC --curve P-256 --use sig \
  --password-file revoke.pass
step crypto jose format < revoke.key.json | tr -d '\n' > revoke.key
jq --argjson key "$(cat revoke.pub.json)" --rawfile enc revoke.key \
   '.provisioners += [{type: "JWK", name: "intune-revoke", key: $key, encryptedKey: $enc,
     options: {x509: {template: "{{ fail \"intune-revoke only revokes certificates\" }}"}}}]' \
   $PKI/provisioners.json > provisioners.new && mv provisioners.new $PKI/provisioners.json
rm revoke.key.json
```

### 6. Install the bridge

Give the bridge its Secrets. The mock accepts any client secret:

```bash
kubectl create secret generic step-intune-secrets --from-literal=INTUNE_CLIENT_SECRET=local-mock-secret
kubectl create secret generic step-intune-revoke --from-file=key=revoke.key --from-file=password=revoke.pass
rm revoke.key revoke.pass
```

From the repository root:

```bash
helm install step-intune helm/step-intune -f helm/step-intune/env/local/values.yaml
kubectl rollout status deployment/step-intune
```

`helm/step-intune/env/local/values.yaml` points the bridge at the mock, makes it trust the local
root, and turns on mutual TLS with unsigned webhook calls: the bridge answers `/validate` and
`/notify` only to step-ca's own certificate (`step-ca.kerckhoffslabs.svc`), and its `starting` log
line shows `mtls=true`. Its log also warns that the Microsoft endpoints aren't Microsoft's:
expected here.

It also installs the revocation CronJob, `step-intune-revoke`, which runs every 15 minutes against
the mock and step-ca. Its `revoke.issuerName` is the intermediate's common name with pki-setup.md's
`CA_NAME`, `Example Corp Intermediate CA`; with another name, set yours in the file.

### 7. Upgrade step-ca

Apply the two provisioners. The upgrade restarts step-ca, which starts its SCEP listener and
registers `/scep/intune`:

```bash
helm upgrade step-ca helm/step-ca --reset-then-reuse-values \
  -f helm/step-ca/env/local/values.yaml -f $PKI/provisioners.json
kubectl rollout status deployment/step-ca
step ca provisioner list | jq -r '.[].name'
```

### 8. Enroll

Check the PKI hostname's routes. Each line prints a status code: `200` for SCEP over HTTPS and the
CRL over HTTP, `404` for the rest, which the load balancer refuses itself:

```bash
cd ~/step-ca-local
for url in "https://pki.kerckhoffslabs.local/scep/intune?operation=GetCACaps" \
  http://pki.kerckhoffslabs.local/crl \
  "http://pki.kerckhoffslabs.local/scep/intune?operation=GetCACaps" \
  https://pki.kerckhoffslabs.local/crl https://pki.kerckhoffslabs.local/admin/provisioners; do
  curl -s --cacert root_ca.crt -o /dev/null -w "%{http_code} $url\n" "$url"
done
```

The mock decides from the challenge: `reject-...` is refused, anything else is accepted. A valid
enrollment:

```bash
mkdir -p ~/step-ca-local/device && cd ~/step-ca-local/device
SSL_CERT_FILE=../root_ca.crt scepclient -server-url https://pki.kerckhoffslabs.local/scep/intune \
  -challenge ok-1234 \
  -private-key device.key -certificate device.crt -cn laptop-01 -key-encipherment-selector
cat device.crt ../intermediate_ca.crt > chain.crt
step certificate verify chain.crt --roots ../root_ca.crt && echo OK
```

`SSL_CERT_FILE` makes `scepclient` trust the local root for HTTPS. It saves the certificate
alone; the intermediate completes the chain. It carries the
CRL's address:

```bash
openssl x509 -in device.crt -noout -ext crlDistributionPoints
```

A refused one ends with `PKCSReq (19) request failed, failInfo: badRequest (2)` and no
certificate. Run it in an empty directory: `scepclient` reuses a `csr.pem` left in the current
one.

```bash
mkdir -p ~/step-ca-local/device-bad && cd ~/step-ca-local/device-bad
SSL_CERT_FILE=../root_ca.crt scepclient -server-url https://pki.kerckhoffslabs.local/scep/intune \
  -challenge reject-1234 \
  -private-key device.key -certificate device.crt -cn laptop-02 -key-encipherment-selector
```

See what "Intune" received: the validation of both challenges, and the success notification with
the thumbprint of `device.crt`. The mock is only reachable inside the cluster, so ask from a pod
(`-k`: the pod doesn't have the local root), and read its output once it's done:

```bash
kubectl run mock-requests --restart=Never --image=curlimages/curl -- \
  -sk https://intune-mock.$NAMESPACE.svc:8443/_mock/requests
kubectl wait pod/mock-requests --for=jsonpath='{.status.phase}'=Succeeded
kubectl logs mock-requests | jq -c '.[] | {kind, challenge, thumbprint}'
kubectl delete pod mock-requests
```

### 9. Revoke

As Intune does when a device is retired: queue a revocation request for `device.crt` in the mock,
and let the CronJob carry it out. The request names the certificate by its serial number and its
issuer, the intermediate. Run the CronJob now rather than waiting for its schedule:

```bash
cd ~/step-ca-local/device
SERIAL=$(step certificate inspect device.crt --format json | jq -r .serial_number)
ISSUER=$(step certificate inspect ../intermediate_ca.crt --format json | jq -r '.subject.common_name[0]')
kubectl run mock-queue --restart=Never --image=curlimages/curl -- -sk -X POST \
  -H 'Content-Type: application/json' -d "{\"serialNumber\":\"$SERIAL\",\"issuerName\":\"$ISSUER\"}" \
  https://intune-mock.$NAMESPACE.svc:8443/_mock/revocations
kubectl wait pod/mock-queue --for=jsonpath='{.status.phase}'=Succeeded && kubectl delete pod mock-queue
kubectl create job revoke-now --from=cronjob/step-intune-revoke
kubectl wait job/revoke-now --for=condition=Complete --timeout=2m
kubectl logs job/revoke-now
```

The job logs `certificate revoked` with the serial number, and ends with `revocation run done
requests=1 revoked=1`. The mock received the result; ask it as in step 8:

```bash
kubectl run mock-requests --restart=Never --image=curlimages/curl -- \
  -sk https://intune-mock.$NAMESPACE.svc:8443/_mock/requests
kubectl wait pod/mock-requests --for=jsonpath='{.status.phase}'=Succeeded
kubectl logs mock-requests | jq -c '.[] | select(.kind == "revocation")'
kubectl delete pod/mock-requests job/revoke-now
```

It shows `"succeeded":true` for the serial number. If `ISSUER` isn't the CronJob's
`revoke.issuerName`, the job finds nothing to do (`requests=0`) and the request stays queued.

Check the revocation the way a relying party would, with the CRL:

```bash
curl -fsS http://pki.kerckhoffslabs.local/crl | openssl crl -inform DER -out crl.pem
openssl crl -in crl.pem -noout -text | grep -A1 'Serial Number'
openssl x509 -in device.crt -noout -serial
openssl verify -crl_check -CRLfile crl.pem -CAfile ../root_ca.crt -untrusted ../intermediate_ca.crt \
  device.crt
```

The CRL, published again at the revocation, lists the certificate's serial number: the third
command prints the same one. The last fails with `certificate revoked`. Run before the revocation,
it prints `device.crt: OK`: the CRL's address matches the certificate's, so the CRL applies to it.

To revoke by hand instead, without Intune: `step ca revoke --reason "test" $SERIAL`, with the
`ops` provisioner.

To clean up this part: `helm uninstall step-intune`, `kubectl delete -f docs/dev/intune-mock.yaml`,
delete the four Secrets (`step-intune-tls`, `intune-mock-tls`, `step-intune-secrets`,
`step-intune-revoke`), remove the two provisioners (`intune` and `intune-revoke`) from
`$PKI/provisioners.json`, and upgrade step-ca.

## OCSP

This runs the OCSP responder of [ocsp.md](ocsp.md), step-ocsp (`helm/step-ocsp`), on the PKI
hostname `pki.kerckhoffslabs.local`, and has `openssl ocsp` check a certificate before and after
its revocation. It's the production setup, with the image built locally.

It needs the PKI hostname's load balancer, which step-ocsp joins: [SCEP with the Intune
mock](#scep-with-the-intune-mock) up to its step 3 at least. Step 4 of this guide already created
step-ocsp's AWS resources: `ocsp_enabled = true` is in `terraform/step-ca/env/local/terraform.tfvars`.
Every command below runs with `floci.env` sourced.

### 1. Build the step-ocsp image

From the repository root:

```bash
REGISTRY=$ACCOUNT_ID.dkr.ecr.$AWS_REGION.localhost:4566
aws ecr create-repository --repository-name step-ocsp
docker build -t $REGISTRY/step-ocsp:dev images/step-ocsp
docker push $REGISTRY/step-ocsp:dev
```

The build fetches step-ocsp's pinned commit from GitHub and runs its unit tests.

### 2. The responder certificate

In `~/step-ca-local`, read the OCSP key's URI from Terraform, then issue the responder certificate
as in [ocsp.md](ocsp.md#2-the-responder-certificate) step 2, with your administrator's credentials:

```bash
cd ~/step-ca-local
echo "export OCSP_KEY_URI=$(terraform -chdir=$REPO/terraform/step-ca output -raw ocsp_key_uri)" >> floci.env
. ./floci.env
KMS="awskms:region=$AWS_REGION"
cat > ocsp.tpl <<'EOF'
{
  "subject": {{ toJson .Subject }},
  "keyUsage": ["digitalSignature"],
  "extKeyUsage": ["ocspSigning"],
  "extensions": [{"id": "1.3.6.1.5.5.7.48.1.5", "value": "BQA="}]
}
EOF
step certificate create "Example Corp OCSP Responder" ocsp.crt --template ocsp.tpl \
  --kms "$KMS" --key "$OCSP_KEY_URI" \
  --ca intermediate_ca.crt --ca-kms "$KMS" --ca-key "$INT_KEY_URI" \
  --not-after 8760h
openssl x509 -in ocsp.crt -noout -ext extendedKeyUsage,noCheck
```

It shows `OCSP Signing` and `OCSP No Check`.

### 3. The database role

As in [ocsp.md](ocsp.md#3-the-database-role) step 3. Show the master and `stepocsp` passwords,
then connect as the master user:

```bash
aws secretsmanager get-secret-value --query SecretString --output text \
  --secret-id "$(terraform -chdir=$REPO/terraform/step-ca output -raw db_master_secret_arn)" \
  | jq -r .password
aws secretsmanager get-secret-value --query SecretString --output text \
  --secret-id "$(terraform -chdir=$REPO/terraform/step-ca output -raw db_stepocsp_secret_arn)"
kubectl run psql --rm -it --image=postgres:18 --restart=Never -- \
  psql "host=$RDS_HOST user=postgres dbname=postgres sslmode=require"
```

```sql
CREATE ROLE stepocsp LOGIN;
\password stepocsp
GRANT CONNECT ON DATABASE stepca TO stepocsp;
\c stepca
GRANT SELECT ON x509_certs, revoked_x509_certs TO stepocsp;
```

Give step-ocsp the password:

```bash
kubectl create secret generic step-ocsp-db --from-file=password=<(
  aws secretsmanager get-secret-value --query SecretString --output text \
    --secret-id "$(terraform -chdir=$REPO/terraform/step-ca output -raw db_stepocsp_secret_arn)" \
  | tr -d '\n')
```

### 4. Install step-ocsp

From the repository root:

```bash
helm install step-ocsp helm/step-ocsp -f helm/step-ocsp/env/local/values.yaml \
  --set db.host="$RDS_HOST" \
  --set kms.key="$OCSP_KEY_URI" \
  --set-file certificates.responder=$PKI/ocsp.crt \
  --set-file certificates.issuer=$PKI/intermediate_ca.crt
kubectl rollout status deployment/step-ocsp
kubectl logs deployment/step-ocsp | grep starting
kubectl get ingress step-ocsp step-ca-crl
```

`helm/step-ocsp/env/local/values.yaml` runs two replicas with the `dev` image, verifies the
database's certificate with Floci's CA (the `rds-ca-bundle` ConfigMap), and joins step-ca's load
balancer group, `step-ca`, with the same scheme as step-ca's local Ingresses. Both Ingresses show
the same address: `/etc/hosts` already names it `pki.kerckhoffslabs.local`.

As for step-ca, the load balancer targets the node (`instance`), through the Service's NodePorts:
the HTTP port, and the health port at `30081`. That health check goes through kube-proxy, which
picks any pod, so it doesn't take a single failing or draining pod out of the load balancer, as
production's `ip` targets do. Local only.

### 5. Check, revoke, check again

Get a certificate with the `ops` provisioner, and ask the responder about it:

```bash
cd ~/step-ca-local
step ca certificate ocsp-test.local ocsp-test.crt ocsp-test.key --provisioner ops
openssl ocsp -issuer intermediate_ca.crt -cert ocsp-test.crt \
  -url http://pki.kerckhoffslabs.local/ocsp -CAfile root_ca.crt
```

It prints `Response verify OK` and `ocsp-test.crt: good`, after `WARNING: no nonce in response`
(step-ocsp ignores nonces). Revoke the certificate and ask again, with no restart:

```bash
SERIAL=$(step certificate inspect ocsp-test.crt --format json | jq -r .serial_number)
step ca revoke --reasonCode 1 --reason "OCSP check" $SERIAL
openssl ocsp -issuer intermediate_ca.crt -cert ocsp-test.crt \
  -url http://pki.kerckhoffslabs.local/ocsp -CAfile root_ca.crt
```

It now prints `ocsp-test.crt: revoked`, with the time and `Reason: keyCompromise` (`--reasonCode 1`;
without a code, the reason is unspecified and the answer leaves it out). `step ca revoke` asks for the
`ops` password. The device certificate revoked in the SCEP section's step 9 shows `revoked` too
(`-cert device/device.crt`). Each request is in step-ocsp's log:

```bash
kubectl logs deployment/step-ocsp | grep 'ocsp request'
```

To clean up this part: `helm uninstall step-ocsp`, `kubectl delete secret step-ocsp-db`, and in
`psql` as the master user, `DROP OWNED BY stepocsp;` in `stepca`, then `DROP ROLE stepocsp;`.

## Connect to the database

From a pod, as step-ca's database user; `psql` asks for the password in the `step-ca-db` Secret:

```bash
kubectl run psql --rm -it --image=postgres:18 --restart=Never -- \
  psql "host=$RDS_HOST user=stepca dbname=stepca sslmode=require"
```

step-ca stores what it records at runtime (issued certificates, revocations, the CRL, used tokens,
ACME state) in its own tables there (`\dt`).

## Changing the configuration

Change `helm/step-ca/env/local/values.yaml` or `$PKI/provisioners.json` (or add `--set` flags) and
upgrade. The pods restart by themselves, one at a time, when `ca.json` or the certificates change:

```bash
helm upgrade step-ca helm/step-ca --reset-then-reuse-values \
  -f helm/step-ca/env/local/values.yaml -f $PKI/provisioners.json
```

After rebuilding the image, push it again (step 5) and restart step-ca
(`kubectl rollout restart deployment/step-ca`): the values pull the `dev` tag on every start.

Provisioners are values too, in `$PKI/provisioners.json` ([administration.md](administration.md)).

## Stopping and starting

Stop Floci, then the containers it started (Floci stops the database when it stops, but not the
cluster, the registry or the load balancers):

```bash
docker compose -f $REPO/docs/dev/compose.yaml stop
docker ps -q --filter name=floci-aws- | xargs -r docker stop
```

Starting Floci is enough to bring them all back, with their data:

```bash
docker compose -f $REPO/docs/dev/compose.yaml start
```

The pods restart with the cluster, and the load balancers keep their addresses, so the
`/etc/hosts` lines stay valid. Everything is kept in Docker volumes: the AWS resources and CA
keys in `floci_floci-data`, the cluster, the database and the registry in `floci-aws-*` volumes.

## Troubleshooting

| Symptom | Likely cause |
| --- | --- |
| `kubectl`: `getting credentials: exec: ...` or `You must be logged in to the server` | `floci.env` isn't sourced in this shell. |
| Pod `ImagePullBackOff` | The image isn't in Floci's ECR: push it (step 5). |
| No `eks-pod-identity-token` in the pod (step 6), and step-ca can't reach KMS | The Pod Identity association doesn't match the namespace and ServiceAccount (production guide, step 2), or the `eks-pod-identity-agent` add-on is missing (step 3). Fix it, then restart step-ca: credentials are injected when the pod is created. |
| Log: `AccessDeniedException` | The IAM or key policy refuses the call, as AWS would (production guide, steps 2 and 3). |
| step-ca can't connect to the database: certificate verification fails | The `rds-ca-bundle` ConfigMap doesn't hold Floci's CA (step 6). |
| Log: `password authentication failed` | The `step-ca-db` Secret doesn't hold the password of the database's `stepca` role. |
| `helm install` fails: `provisioners` | The provisioners file is missing (`-f $PKI/provisioners.json`) or empty (pki-setup.md step 5). |
| `kubectl get service step-ca` stays `<pending>`, but `aws elbv2 describe-load-balancers` lists its load balancer as `active` | On Floci's cluster, a change in step-ca's pods (a new replica, a restart) clears the name the controller recorded on the Service. Have it reconcile again: `kubectl annotate service step-ca reconcile=$(date +%s) --overwrite`. |
| step-ca log: `http: TLS handshake error from ...: EOF` every few seconds | The load balancer's TCP health checks, which open a connection and close it. Harmless; production's load balancer does the same. |
| Pod in `CrashLoopBackOff`, log: `error connecting to PostgreSQL database` | The database is down (`aws rds describe-db-instances`). step-ca keeps restarting and recovers on its own once it's back, though Kubernetes waits longer between retries the longer the outage lasts. |

## Cleanup

```bash
helm uninstall step-ocsp step-intune step-ca --ignore-not-found
until [ "$(aws elbv2 describe-load-balancers --query 'length(LoadBalancers)')" = 0 ]; do sleep 5; done
helm uninstall aws-load-balancer-controller -n kube-system
sudo sed -i '/ \(ca\|pki\)\.kerckhoffslabs\.local$/d' /etc/hosts
```

Uninstalling step-ca deletes its Service and Ingresses, and the controller then deletes their load
balancers: wait for it before removing the controller, or the load balancers stay behind.

To remove everything, including the CA keys: destroy step-ca's AWS resources then the cluster,
stop Floci and delete its volumes, then the working directory.

```bash
cd $REPO
terraform -chdir=$REPO/terraform/step-ca state rm aws_kms_key.intermediate 'aws_kms_key.root[0]' \
  'aws_kms_key.ocsp[0]'
terraform -chdir=$REPO/terraform/step-ca destroy -var-file=env/$TF_ENV/terraform.tfvars
terraform -chdir=$REPO/terraform/eks destroy -var-file=env/$TF_ENV/terraform.tfvars
docker ps -aq --filter name=floci-aws- | xargs -r docker rm -f
docker compose -f docs/dev/compose.yaml down -v
docker volume ls -q --filter name=floci-aws- | xargs -r docker volume rm
docker network ls -q --filter name=floci-aws- | xargs -r docker network rm
docker logout $ACCOUNT_ID.dkr.ecr.$AWS_REGION.localhost:4566
rm -rf ~/step-ca-local
```

`terraform destroy` refuses to delete the CA keys and the OCSP key (`prevent_destroy`), so the first command makes
Terraform forget them; they go with Floci's volume. **Local only:** never do this in production,
where `prevent_destroy` is what keeps a mistake from deleting the CA. step-ca goes before the
cluster: its database's security group refers to the cluster's.

Floci keeps the containers, volumes and networks it created (its registry, and the volumes of
deleted clusters and databases), hence the `floci-aws-` filters.
