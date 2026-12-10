# PKI setup

This is the one-time procedure that creates the CA's keys and certificates. It's the same for local
development and production; only the AWS endpoint and credentials differ.

It produces four things, which you pass to the Helm chart:

| Output | What it is | Secret? |
| --- | --- | --- |
| `root_ca.crt` | Root CA certificate (PEM) | No |
| `intermediate_ca.crt` | Intermediate CA certificate (PEM) | No |
| `$INT_KEY_URI` | KMS URI of the intermediate key, e.g. `awskms:key-id=mrk-…` | No |
| `provisioners.json` | The provisioners values file, with the first provisioner `ops` (public key + password-encrypted private key) | No, but keep its **password** in your password manager |

The CA's private keys are created inside AWS KMS, by Terraform (`terraform/step-ca`), and never
leave it. Run this from an operator workstation, not from the cluster: the step-ca image has no
`step` CLI, and creating a root is a deliberate act.

## Before you start

You need `terraform`, `aws`, `step` and `step-kms-plugin` (0.17.0, the same version as in the
step-ca image), plus `jq` and `openssl` from your system's package manager. The repository's
`mise.toml` pins the first four:

```bash
mise install
```

Work in an empty directory outside the repository, so nothing ends up in Git: `$PKI`, set with
the other variables below (`~/step-ca-pki` in production, `~/step-ca-local` locally).

```bash
mkdir -p $PKI && cd $PKI
```

Point the AWS CLI and `step` at the right KMS.

**Production** (real AWS KMS), with credentials for the role allowed to create and use the keys,
and the variables of [production-aws.md](production-aws.md#prerequisites) (`REPO`, `TF_ENV`...):

```bash
export AWS_REGION=eu-west-1
export AWS_PROFILE=pki-admin          # or any other way you authenticate the AWS CLI
```

**Local development** (Floci; see [local-development.md](local-development.md)), with the file that
guide creates, which sets `PKI` to `~/step-ca-local`:

```bash
. ~/step-ca-local/floci.env
```

`step`, `step-kms-plugin` and Terraform's AWS provider use the AWS SDK, so they follow the same
variables as the `aws` CLI.

`terraform/step-ca` needs the EKS cluster to exist (it places the database next to it): create it
first ([production-aws.md](production-aws.md#the-eks-cluster), or step 3 of the local guide).

## 1. Choose the key types, root source and lifetimes

These choices can't be changed once the keys and certificates exist. The key types and the root
source go in `terraform/step-ca/env/$TF_ENV/terraform.tfvars`, before its first apply:

```hcl
ca_name = "Example Corp"

# Key types. One of: ECC_NIST_P256, ECC_NIST_P384, RSA_2048, RSA_3072, RSA_4096.
key_spec_root         = "ECC_NIST_P256"
key_spec_intermediate = "ECC_NIST_P256"

# Path A (new root in KMS): true. Path B (existing root): false.
create_root_key = true

# Who may sign with the keys besides step-ca: the IAM role you run this guide with.
ca_key_signer_arns = ["arn:aws:iam::123456789012:role/pki-admin"]
```

The rest are shell variables, used by the commands below:

```bash
CA_NAME="Example Corp"

# Lifetimes, as hours (h). Examples: 20 years = 175200h, 10 years = 87600h, 5 years = 43800h.
ROOT_NOT_AFTER=175200h
INT_NOT_AFTER=43800h

KMS="awskms:region=$AWS_REGION"
```

How to choose:

- **Key type.**
  - **ECDSA P-256** is step-ca's default: small certificates and fast signatures.
  - **RSA is required for Microsoft Intune**, for both the root and the intermediate: Windows and
    Intune can't verify ECDSA CA signatures. Choose `RSA_2048` (or larger) for both if Intune
    devices will ever get certificates from this CA ([intune.md](intune.md)); it can't be changed
    later without a new PKI. RSA is also the choice when old devices only understand RSA.
  - Otherwise, the root and intermediate can use different types.
- **Root source.**
  - **Path A** creates a new root in KMS. Every client must be given this new root to trust it.
  - **Path B** has an existing root (for example AD CS or an offline root) sign the intermediate,
    so clients that already trust that root trust this CA too.
- **Lifetimes.** The intermediate's lifetime is how often you'll repeat the
  [renewal](#renewing-the-intermediate) step with the root. Leaf certificate lifetimes are set
  per provisioner later, not here.
- **Signers.** The key policies deny signing to every principal but step-ca (intermediate only) and
  `ca_key_signer_arns`, even one whose IAM policy allows `kms:*`: an administrator can manage the
  keys, not sign certificates with them. List the role you run this ceremony, the intermediate's
  renewal, Intune's RA certificate and the OCSP responder certificate with. Give the role's ARN, not the `assumed-role` session ARN
  `aws sts get-caller-identity` prints; for an IAM Identity Center permission set, a wildcard
  matches its generated role (`arn:aws:iam::<account>:role/aws-reserved/sso.amazonaws.com/*/AWSReservedSSO_PkiAdmin_*`).
  A wrong list blocks only signing: fix it and apply again.

## 2. Create the KMS keys

`terraform/step-ca` creates the keys (`alias/step-ca-intermediate`, and `alias/step-ca-root` on
path A), with the rest of step-ca's AWS resources: its IAM role and its database
([production-aws.md](production-aws.md) steps 2 to 4 explain them). The keys are **multi-Region**,
so they can be replicated to a second region for disaster recovery (see
[production-aws.md](production-aws.md#optional-disaster-recovery-in-a-second-region)).

The root key signs the certificates in step 3A, so enable it for this apply:

```bash
terraform -chdir=$REPO/terraform/step-ca init -reconfigure -backend-config=env/$TF_ENV/s3.tfbackend
terraform -chdir=$REPO/terraform/step-ca apply -var-file=env/$TF_ENV/terraform.tfvars -var root_key_enabled=true
```

On path B there is no root key: leave out `-var root_key_enabled=true`.

Read the key IDs from Terraform; the commands below use them:

```bash
INT_KEY_ID=$(terraform -chdir=$REPO/terraform/step-ca output -raw intermediate_key_id)
INT_KEY_URI=$(terraform -chdir=$REPO/terraform/step-ca output -raw intermediate_key_uri)
ROOT_KEY_ID=$(terraform -chdir=$REPO/terraform/step-ca output -raw root_key_id)   # path A
echo "$INT_KEY_URI"
```

Terraform refuses to delete or replace either key (`prevent_destroy`), so a `terraform destroy` or
a changed key type fails instead of ending the PKI.

## 3A. Path A: new self-signed root

Create the root certificate, signed by the root key in KMS:

```bash
step certificate create "$CA_NAME Root CA" root_ca.crt \
  --profile root-ca \
  --kms "$KMS" --key "awskms:key-id=$ROOT_KEY_ID" \
  --not-after "$ROOT_NOT_AFTER"
```

Create the intermediate certificate for the intermediate key, signed by the root key:

```bash
step certificate create "$CA_NAME Intermediate CA" intermediate_ca.crt \
  --profile intermediate-ca \
  --ca root_ca.crt --ca-kms "$KMS" --ca-key "awskms:key-id=$ROOT_KEY_ID" \
  --kms "$KMS" --key "$INT_KEY_URI" \
  --not-after "$INT_NOT_AFTER"
```

The intermediate has no CRL address: nothing publishes a CRL signed by the root
([architecture.md](architecture.md#scope)).

## 3B. Path B: intermediate signed by an existing root

Create a certificate signing request (CSR) signed by the intermediate key in KMS:

```bash
step certificate create "$CA_NAME Intermediate CA" intermediate.csr \
  --csr --kms "$KMS" --key "$INT_KEY_URI"
```

Give `intermediate.csr` to whoever runs the existing root. They must issue an **intermediate CA**
certificate: CA:TRUE, path length 0, key usage Certificate Sign and CRL Sign, with the lifetime you
chose. Bring back:

- the signed certificate, saved as `intermediate_ca.crt` (PEM);
- the existing root certificate, saved as `root_ca.crt` (PEM).

If there are certificates between the root and your intermediate, append them to
`intermediate_ca.crt` after the intermediate itself.

Convert from DER if needed:

```bash
step certificate format intermediate_ca.der > intermediate_ca.crt
```

## 4. Check the certificates

```bash
step certificate verify intermediate_ca.crt --roots root_ca.crt && echo OK
step certificate inspect intermediate_ca.crt --short
```

The intermediate must chain to the root and show the key type you chose. Also confirm the
certificate holds the KMS key, so step-ca can sign with it:

```bash
aws kms get-public-key --key-id "$INT_KEY_ID" --query PublicKey --output text \
  | openssl base64 -d -A | openssl pkey -pubin -inform DER -outform PEM > kms_pub.pem
step certificate key intermediate_ca.crt > cert_pub.pem
cmp kms_pub.pem cert_pub.pem && echo "key matches"
```

## 5. Create the first provisioner

step-ca needs at least one provisioner, and its provisioners are Helm values
([administration.md](administration.md#the-provisioners-file)). The first one is a JWK provisioner,
`ops`, for operators: it issues certificates for any name, to whoever has its password. Create its
key pair:

```bash
step crypto jwk create ops.pub.json ops.key.json --kty EC --curve P-256 --use sig
```

`step` asks for a password. **Use a long random password** (for example
`openssl rand -base64 24`) and store it in your password manager. It's never stored in the cluster.

It must be strong because the *encrypted* private key isn't secret: step-ca publishes every JWK
provisioner's `encryptedKey` on its public `/provisioners` endpoint. Anyone who can reach the CA can
download it and try to guess the password offline, and guessing it gives them the power to issue a
certificate for any name (except the CA's own: the chart denies those).

Put the public key and the encrypted private key into the provisioners values file:

```bash
jq -n --argjson key "$(cat ops.pub.json)" \
      --arg enc "$(step crypto jose format < ops.key.json)" \
      '{provisioners: [{type: "JWK", name: "ops", key: $key, encryptedKey: $enc}]}' > provisioners.json
shred -u ops.key.json
```

`encryptedKey` is encrypted with your password, so `provisioners.json` is safe to keep in Git and
pass to Helm. Further provisioners go into the same file.

## 6. Hand the outputs to Helm

```bash
helm install step-ca $REPO/helm/step-ca -f <your values file> \
  --set-file certificates.root=$PKI/root_ca.crt \
  --set-file certificates.intermediate=$PKI/intermediate_ca.crt \
  --set kms.intermediateKey="$INT_KEY_URI" \
  -f $PKI/provisioners.json
```

The environment guides show the full command:
[local-development.md](local-development.md) and [production-aws.md](production-aws.md).

Keep `root_ca.crt`, `intermediate_ca.crt`, `provisioners.json` and the key IDs somewhere safe
(they're not secret, but you need them for upgrades). Clients get `root_ca.crt` to trust the CA.

## 7. Optional: the OCSP responder certificate

For OCSP ([ocsp.md](ocsp.md)), the intermediate also issues a **responder certificate** for a third
KMS key, `alias/step-ca-ocsp`, which `terraform/step-ca` creates with `ocsp_enabled = true`. It's
part of the same kind of ceremony, with the same signer credentials: a `step certificate create`
with `--kms "$KMS" --key "$OCSP_KEY_URI"` for the OCSP key and `--ca-key "$INT_KEY_URI"` for the
intermediate, and a template that gives it the OCSP Signing extended key usage. It's valid one year
and renewed yearly with the same key. The commands are in
[ocsp.md](ocsp.md#2-the-responder-certificate); `step-ocsp`'s chart takes `ocsp.crt`.

Only step-ocsp's role and `ca_key_signer_arns` may sign with the OCSP key: `step` reads its public
key and signs a certificate request with it before the intermediate signs the certificate. step-ca
never may.

## Protect the root key (path A, production)

After this ceremony, nothing needs the root key until the next renewal. Disable it, by applying
without `root_key_enabled`:

```bash
terraform -chdir=$REPO/terraform/step-ca apply -var-file=env/$TF_ENV/terraform.tfvars
```

Re-enable it (`-var root_key_enabled=true`) only for a renewal. The key policies in
[production-aws.md](production-aws.md#3-key-policies) also make sure step-ca itself can never use it.

## Renewing the intermediate

Do this well before `intermediate_ca.crt` expires:

```bash
step certificate inspect intermediate_ca.crt --short   # shows "to:" (expiry)
```

1. Set the variables from step 1 again, and read `ROOT_KEY_ID`, `INT_KEY_ID` and `INT_KEY_URI`
   from Terraform (step 2).
2. Path A: enable the root key (the apply of step 2, with `-var root_key_enabled=true`), re-run the
   intermediate command from step 3A (same key, new certificate), then disable it again (the apply
   without it, as in [Protect the root key](#protect-the-root-key-path-a-production)).
   Path B: re-run the CSR command from step 3B and have the existing root sign it again.
3. Run the checks in step 4.
4. Roll it out. Add `-n <namespace>` if the release isn't in your current namespace (in
   production: `-n $NAMESPACE`). The pod restarts by itself because the certificate changed:

   ```bash
   helm upgrade step-ca $REPO/helm/step-ca --reset-then-reuse-values \
     --set-file certificates.intermediate=intermediate_ca.crt
   ```

   If the certificates come from your own ConfigMap (`certificates.existingConfigMap`), update that
   ConfigMap instead and restart: `kubectl rollout restart deployment/step-ca`.

Certificates already issued stay valid: they chain to the same root and were signed by the same key.
