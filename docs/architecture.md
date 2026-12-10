# Architecture

This repository runs [step-ca](https://smallstep.com/docs/step-ca/) as a private certificate
authority on Kubernetes. The same Helm chart is used in production on AWS and locally, on an AWS
account emulated by Floci; only the values differ.

## The pieces

```text
                      ┌─────────────────── Kubernetes namespace ───────────────────┐
 clients            ─▶│ Service :443 (TLS passed through) ──▶ step-ca pod (:9000)  │
 (step CLI, ACME,     │                                         │       │          │
  SCEP, ...)          │   ca.json        ConfigMap, read-only ──┤       │          │
                      │   root + intermediate certs  ConfigMap ─┘       │          │
                      └─────────────────────────────────────────────────┼──────────┘
                                        KMS Sign / GetPublicKey │       │ SQL
                                ┌───────────────────────────────┴─┐ ┌───┴──────────────────────┐
                 local:         │ Floci's KMS, via the pod's role │ │ Floci's RDS (TLS)        │
                 production:    │ AWS KMS, via the pod's IAM role │ │ RDS for PostgreSQL (TLS) │
                                └─────────────────────────────────┘ └──────────────────────────┘
```

- **step-ca** (`images/step-ca`) is a minimal, static image: the `step-ca` binary and
  `step-kms-plugin`, running as a non-root user with a read-only filesystem. It has no shell and no
  `step` CLI.
- **The CA's private keys** are in AWS KMS (Floci locally). step-ca never sees them; it asks KMS to
  sign. The root key is only used during setup and renewals.
- **The database** (PostgreSQL) holds what step-ca records while it runs: issued certificates,
  revocations, the CRL, used one-time tokens and ACME state. All replicas share it.
- **The Service** passes TLS straight through. step-ca terminates TLS itself, which ACME and the
  `step` CLI's certificate renewal need.
- **For Microsoft Intune (optional)**, two more pieces, described in [intune.md](intune.md):
  - a second Service, `step-ca-scep`, publishing only step-ca's plain-HTTP listener, which serves
    `/scep/...` and `/crl` and nothing else. An Application Load Balancer puts it on one
    public PKI hostname, `/scep/...` over HTTPS and `/crl` over plain HTTP only. Devices enroll
    through it, from the internet if needed, while the main Service stays internal;
  - the **step-intune bridge** (`images/step-intune`, chart `helm/step-intune`), which step-ca calls
    over HTTPS to have Intune validate each enrollment, and its **revocation CronJob**, which
    carries out on step-ca the revocations Intune requests, with a JWK provisioner that can only
    revoke.
- **For OCSP (optional)**, the **step-ocsp responder** (`images/step-ocsp`, chart `helm/step-ocsp`),
  described in [ocsp.md](ocsp.md). It answers whether a certificate is revoked from step-ca's
  database, which it reads with a role that can only `SELECT` the issued and revoked certificates,
  and signs each answer with a KMS key of its own, never the intermediate's. Its Ingress adds
  `/ocsp`, over plain HTTP, to the PKI's load balancer:

  ```text
   relying parties ── HTTP /ocsp ──▶ PKI load balancer (step-ca's ALB, port 80)
                                          │
                                          ▼
                                 step-ocsp pods ── SELECT ──▶ step-ca's database (read-only role)
                                          └─────── kms:Sign ─▶ KMS: the OCSP key
  ```

## Where configuration lives

| What | Where | Changed by |
| --- | --- | --- |
| Addresses, DNS names, KMS and database settings | `ca.json`, rendered by the chart into a ConfigMap | `helm upgrade` |
| Root and intermediate certificates (public) | ConfigMap from chart values | `helm upgrade` (e.g. intermediate renewal) |
| Private keys | AWS KMS, created by `terraform/step-ca` | the one-time [PKI setup](pki-setup.md) |
| Provisioners, CA-wide name policy | `ca.json`, from Helm values kept in your deployment repository | a reviewed change and `helm upgrade` ([administration.md](administration.md)) |
| Issued certificates, revocations, CRL, one-time tokens, ACME state | PostgreSQL | step-ca, at runtime |
| Database password | Kubernetes Secret, given to step-ca as `PGPASSWORD` | you, outside the chart |
| SCEP RA key (Intune only) | AWS Secrets Manager (secret created by `terraform/step-ca`), mounted read-only into step-ca by the Secrets Store CSI Driver | you, with the AWS CLI ([intune.md](intune.md)) |
| Bridge's Entra app and its permissions (Intune only) | Entra ID, Terraform state in S3 | `terraform/entra` ([intune.md](intune.md#the-bridges-entra-app)) |
| Bridge secret (Intune only) | Kubernetes Secret: the Entra client secret | you, outside the chart |
| OCSP key (OCSP only) | AWS KMS, created by `terraform/step-ca` (`ocsp_enabled`) | Terraform |
| OCSP responder certificate (OCSP only, public) | ConfigMap from step-ocsp's chart values | a yearly ceremony and `helm upgrade` ([ocsp.md](ocsp.md#renewing-the-responder-certificate)) |
| step-ocsp's database password (OCSP only) | Kubernetes Secret `step-ocsp-db`, from Secrets Manager | you, outside the chart |
| AWS access | IAM role through EKS Pod Identity | `terraform/step-ca` |
| AWS resources (cluster, keys, roles, database) | Terraform state in S3 | `terraform apply`, the same code locally and in production |

`ca.json` contains no secrets. That's why it can be a ConfigMap, and why the chart works the same
with plain Helm or a GitOps tool.

**Remote administration is off.** step-ca reads its provisioners from `ca.json` only, and every
replica reads the same ConfigMap. A change is a `helm upgrade`, which restarts the replicas one at a
time on the new configuration. With remote administration on, each replica would load provisioners
from the database only when it starts, and a change made through one replica would stay invisible
to the others until they restart: a stale replica refuses a new provisioner's tokens, or issues
without a newly added webhook.

That's what lets production run **two replicas**: spread across zones and nodes, with a
PodDisruptionBudget keeping one up during node drains, sharing the database.

**Which clients can get certificates depends only on the provisioners** in the values (JWK, ACME,
OIDC, SCEP, ...). The chart doesn't assume any beyond the first one, from
[pki-setup.md](pki-setup.md#5-create-the-first-provisioner).

One CA-wide policy sits on top of them: **no provisioner may issue a certificate for the CA's own
names**. The chart writes it into `ca.json` from `ca.dnsNames`. Otherwise anyone holding a JWK
provisioner's password could get a certificate that passes for step-ca, towards clients and
towards the Intune bridge, which recognizes step-ca by its client certificate
([administration.md](administration.md#reserve-the-cas-names)).

**Webhook calls are authenticated by mutual TLS alone.** step-ca doesn't read a webhook's secret
from `ca.json`, so it signs its webhook calls with an empty key, which anyone can reproduce. The
Intune bridge accepts them only from a client certificate chaining to the root and carrying
step-ca's name, which, thanks to the policy, only step-ca has: it issues it to itself with the
intermediate key in KMS. That's one check where, with remote administration, there were two
(signature and certificate); the signature's secret sat in the database and in a Kubernetes
Secret anyway.

## Design rules

Any change to the chart or the guides must keep these true. Breaking one is a defect even if
everything else works.

- **No CA private key ever exists outside KMS**, in production or locally (locally, "KMS" is Floci,
  so the keys stay inside the emulator). No `step ca init` with file keys, no exported keys. The
  OCSP responder's key is in KMS too, and only step-ocsp and the ceremony's signers may sign with
  it, never step-ca.
- **The SCEP RA key is the one private key outside KMS, by design.** AWS KMS can't decrypt what
  SCEP devices send, so this key can't be in it. It isn't a CA key (it can't issue certificates),
  it lives in AWS Secrets Manager, from which the Secrets Store CSI Driver mounts it into step-ca's
  pod only, and never in a Kubernetes Secret, Git, Helm values, Terraform's state or the database. No other key may follow it out of KMS. Why and how: [intune.md](intune.md).
- **No secret in Git, in a ConfigMap or in Helm values.** That covers the database password, AWS
  credentials and provisioner passwords. Secrets live in Kubernetes Secrets (or come from the
  pod's IAM role) and are only referenced by the chart.
- **step-ca never needs an interactive prompt to start.** Its whole configuration is in `ca.json`
  and the mounted files.
- **Local works the way production works.** Local development must not depend on anything that
  can't exist in production (file keys, a different `ca.json` layout, a code path production doesn't
  use). The environments differ only in values: Helm values, and Terraform variables and backend
  files.

## Scope

Covered here: the step-ca chart, the one-time PKI setup, local development on Floci, production
on AWS (EKS, KMS, RDS) in one account, SCEP enrollment for Microsoft Intune (the step-intune
chart, [intune.md](intune.md)), and OCSP (the step-ocsp chart, [ocsp.md](ocsp.md)).

Not covered (yet):

- **Creating the network.** `terraform/eks` creates the cluster and the load balancer controller,
  and `terraform/step-ca` the CA's keys, IAM role, secrets and database, but both go into a VPC
  and subnets you provide ([production-aws.md](production-aws.md#prerequisites)).
- **SSH certificates.**
- **Revocation of the intermediate.** Nothing publishes a CRL signed by the root, so the
  intermediate certificate carries no CRL address and can't be revoked in a way clients see.
  Certificates issued by step-ca do carry one (`/crl`, signed by the intermediate). A client that
  checks revocation for the whole chain gets "revocation unknown" for the intermediate: Windows
  fails such a check with `CRYPT_E_NO_REVOCATION_CHECK`, and Windows NPS (802.1X and Wi-Fi with
  EAP-TLS) runs one by default. Check how your clients treat it ([intune.md](intune.md#2-turn-on-scep-the-crl-and-the-pki-hostname)).
  step-ocsp doesn't answer for the intermediate either: only for the certificates it issues.

## Local versus production

| | Local (Floci) | Production (AWS) |
| --- | --- | --- |
| Kubernetes | Floci's EKS: one k3s node | EKS |
| KMS | Floci's KMS | AWS KMS |
| AWS credentials | EKS Pod Identity role | EKS Pod Identity role |
| IAM and key policies | Enforced by Floci | Enforced by AWS |
| Database | Floci's RDS (PostgreSQL), `verify-full` TLS with Floci's CA | RDS for PostgreSQL, `verify-full` TLS with AWS's RDS CAs |
| Exposure | Internal NLB from the AWS Load Balancer Controller, named in `/etc/hosts` | Internal NLB from the AWS Load Balancer Controller (internet-facing optional) |
| SCEP and CRL exposure (optional) | ALB from the AWS Load Balancer Controller, on `pki.kerckhoffslabs.local` in `/etc/hosts` | ALB from the AWS Load Balancer Controller, on the PKI hostname |
| Load balancer targets | The node (`instance`, NodePorts) | The pods (`ip`) |
| Image | Built locally, pushed to Floci's ECR (`step-ca:dev`) | `ghcr.io/<owner>/<repo>/step-ca:<version>` |
| Intune (optional) | Intune mock (`docs/dev/intune-mock.yaml`) | Entra ID and Intune |
| SCEP RA key | Floci's Secrets Manager, mounted by the Secrets Store CSI Driver | Secrets Manager, mounted by the Secrets Store CSI Driver |
| Bridge certificate | Issued by hand from the local CA | cert-manager with step-issuer, from step-ca |

### Why Floci

The local setup emulates the AWS account rather than replacing it, so the local guide runs the
production guide's steps: the same IAM role, key policies, Pod Identity association, database setup
and Helm values, with local names.

step-ca's AWS KMS support has no setting for a custom endpoint, but the AWS SDK it uses reads the
standard `AWS_ENDPOINT_URL` variable. Floci's Pod Identity sets it in the pod along with the
credentials, so step-ca reaches Floci with nothing local in `ca.json` or in the values.

The emulator must support how step-ca signs: it sends KMS an already-hashed message
(`MessageType=DIGEST`).

- **moto** doesn't implement that.
- **LocalStack** requires an account and auth token for every image since March 2026.
- **Floci** (MIT-licensed) supports it for ECDSA and RSA keys. It also runs a real Kubernetes
  cluster behind its EKS API, with Pod Identity, a real PostgreSQL behind its RDS API, with TLS, and
  a registry behind its ECR API, and it can enforce IAM policies.

### Known differences

- **Floci is an emulator.** It enforces IAM and key policies, but not necessarily exactly as AWS
  does, and records no CloudTrail events. The production guide's verification step checks the real
  permissions through CloudTrail.
- The cluster is a single k3s node. Floci's load balancers reach the node, not the pods, so they
  target NodePorts, and your machine finds them through `/etc/hosts` rather than DNS.
- Floci is a nightly build (`docs/dev/compose.yaml`): its last release, 2.6.0, puts every load
  balancer on one address, where the CA's and the PKI's would both need port 443.
- The database's certificate is issued by Floci's CA, not by AWS's RDS CAs.
- Floci controls Docker through its socket and runs the cluster privileged: run it on a development
  machine only. It pulls the images it runs (k3s, PostgreSQL, the registry) by tag, not by digest.
- Removing Floci's volumes destroys the local CA keys. That's fine: local PKIs are disposable.
