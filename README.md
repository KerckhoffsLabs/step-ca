# PKI

[![GitHub release](https://img.shields.io/github/release/KerckhoffsLabs/pki.svg)](https://github.com/KerckhoffsLabs/pki/releases/latest)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Quality Gate Status](https://sonarcloud.io/api/project_badges/measure?project=KerckhoffsLabs_pki&metric=alert_status)](https://sonarcloud.io/summary/new_code?id=KerckhoffsLabs_pki)
[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/KerckhoffsLabs/pki/badge)](https://scorecard.dev/viewer/?uri=github.com/KerckhoffsLabs/pki)

A private certificate authority based on [step-ca](https://smallstep.com/docs/step-ca/), running on
Kubernetes with its keys in AWS KMS and its data in PostgreSQL. Optionally, Microsoft
Intune-managed devices get certificates from it over SCEP, through the
[step-intune](https://github.com/KerckhoffsLabs/step-intune) bridge, and relying parties check
revocations over OCSP, with [step-ocsp](https://github.com/KerckhoffsLabs/step-ocsp).

The same Helm charts run in production on AWS and locally, on an AWS account emulated by Floci
(EKS, KMS, RDS) with an Intune mock; only the values differ.

```text
services, ACME ──HTTPS──▶ step-ca ──▶ AWS KMS (CA keys: sign only, never exported)
devices ──SCEP──▶ step-ca      │   └──▶ PostgreSQL (issued certificates, revocations, CRL)
                               └──HTTPS──▶ step-intune bridge ──▶ Microsoft Intune
relying parties ──OCSP──▶ step-ocsp ──▶ PostgreSQL (read-only), AWS KMS (OCSP key)
```

## Documentation

Read in this order:

1. [architecture.md](docs/architecture.md): the pieces, where configuration lives, how local
   differs from production, the design rules, and what's out of scope.
2. [pki-setup.md](docs/pki-setup.md): the one-time creation of the CA's keys (in KMS) and
   certificates. It's used by both environment guides.
3. One of the environment guides:
   - [local-development.md](docs/local-development.md): the production setup on your machine, on an
     AWS account emulated by Floci (EKS, KMS, RDS, ECR);
   - [production-aws.md](docs/production-aws.md): EKS, AWS KMS and RDS for PostgreSQL.
4. [administration.md](docs/administration.md): managing provisioners, as Helm values.
5. [intune.md](docs/intune.md), if Intune-managed devices need certificates: SCEP enrollment
   through the step-intune bridge.
   [local-development.md](docs/local-development.md#scep-with-the-intune-mock) runs the same flow
   locally against an Intune mock.
6. [ocsp.md](docs/ocsp.md), for revocation checks over OCSP: the step-ocsp responder, its
   responder certificate and the certificates' OCSP address.

## Releases

Each release publishes the images as `ghcr.io/kerckhoffslabs/pki/<image>:<version>` and the charts
as `oci://ghcr.io/kerckhoffslabs/pki/charts/<chart>`, already pointing at their image. The charts
in this repository have a placeholder image (`ghcr.io/OWNER/REPO/...`): set `image.repository` and
`image.tag` when installing from a checkout.

## Repository layout

```text
images/
  step-ca/        hardened step-ca image: static, non-root, with step-kms-plugin
  step-intune/    the step-intune bridge
  step-ocsp/      the step-ocsp OCSP responder
  intune-mock/    Intune mock, for local development and CI only (never published)
helm/
  step-ca/        Helm chart for step-ca
  step-intune/    Helm chart for the bridge
  step-ocsp/      Helm chart for the OCSP responder
terraform/
  eks/            the EKS cluster
  step-ca/        step-ca's AWS resources: KMS keys, IAM roles, RDS (and step-ocsp's, opt-in)
  entra/          the step-intune bridge's Entra app (Intune only; production only)
                  each chart and module with env/<stage>/ (local, production): its values,
                  or its terraform.tfvars and s3.tfbackend; production's are *.example
docs/             the guides above
  dev/            Floci (AWS emulator) Compose file and Intune mock manifest
.github/          CI for images, charts, Terraform and docs; release of images and charts to GHCR
mise.toml         CLI tools used by the docs and chart tests
```

## Contributing

Feedback, bug reports and pull requests are welcome: see [CONTRIBUTING.md](CONTRIBUTING.md).

## Security

Report vulnerabilities privately, as described in [SECURITY.md](SECURITY.md). Never in a public
issue.

## License

[MIT](LICENSE) © KerckhoffsLabs and contributors
