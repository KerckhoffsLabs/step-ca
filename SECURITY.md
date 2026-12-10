# Security policy

## Scope

In scope:

- the Helm charts (`helm/step-ca`, `helm/step-intune`, `helm/step-ocsp`), when they render something less safe than
  the documentation says, for example:
  - step-ca's admin API (remote administration is off), `/provisioners` or anything other than `/scep/...` and `/crl` reachable
    through the SCEP Service, or, through the PKI load balancer, anything other than `/scep/...`
    over HTTPS and `/crl` and `/ocsp` over HTTP;
  - the SCEP RA key, the database password or the bridge's secrets mounted, exposed or readable
    beyond what each pod needs;
  - a pod running as root, with a writable root filesystem, extra capabilities or a Kubernetes API
    token when the chart says otherwise;
  - the bridge answering `/validate` or `/notify` to a client other than step-ca when
    `clientAuth` is set;
  - step-ocsp's pods getting more than `kms:Sign` and `kms:GetPublicKey` on the OCSP key, or
    another key, or its database role more than `SELECT` on the two tables `docs/ocsp.md` names;
- the images (`images/step-ca`, `images/step-intune`, `images/step-ocsp`): a build that can be made to compile other
  source than the pinned release or commit, or a published image that contains more than the
  documented binaries;
- the guides in `docs/`, when following them as written leaves the CA open to misuse, for example
  a private key, provisioner password or client secret left readable, a KMS key policy broader than
  documented, a provisioner that issues certificates without the authentication the guide
  describes, or a provisioner that can issue names it should not;
- the workflows that build, test and release the images and charts, including token permissions
  and anything that could publish an image or chart not built from this repository.

Out of scope:

- vulnerabilities in step-ca, step-kms-plugin, step-intune, step-ocsp, cert-manager, step-issuer, External
  Secrets, Kubernetes, AWS services or Microsoft Intune: report those to their maintainers
  (step-intune and step-ocsp have their own security policies:
  [step-intune](https://github.com/KerckhoffsLabs/step-intune/blob/main/SECURITY.md),
  [step-ocsp](https://github.com/KerckhoffsLabs/step-ocsp/blob/main/SECURITY.md)).
  A vulnerable version pinned here that this project should move off is in scope;
- the local development setup (`docs/dev/`, the charts' `env/local/` values, `images/intune-mock`),
  which uses fake credentials and a mock that accepts any challenge by design and is never
  published, unless it compromises CI;
- findings that require an already-compromised cluster, AWS account, a provisioner's password or KMS
  access;
- deployments that go against the documentation, such as exposing step-ca's main Service to the
  internet, giving the first JWK provisioner (`ops`) a weak password, or running the bridge
  without `clientAuth`.

## Reporting a vulnerability

**Do not open a public issue, discussion or pull request for a security problem.**

Report it privately through GitHub's private vulnerability reporting: in this repository, open
**Security → Advisories → Report a vulnerability**. It is the only channel: reports by email are not
accepted.

Please include:

- the affected release or commit, and which chart, image, guide or workflow is involved;
- the Kubernetes version and platform (EKS, minikube, ...), and the relevant values or
  configuration, with secrets replaced by placeholders;
- a description and, where possible, a minimal reproduction (the local setup in
  `docs/local-development.md`, including its Intune mock, reproduces most of the CA and SCEP flow
  without AWS or a Microsoft tenant);
- the impact you foresee.

Never include real secrets in a report: no private keys, provisioner or database passwords, client
secrets, tokens, SCEP challenges, AWS account, tenant or device identifiers. Use placeholders or a
test environment.

## What to expect

- **Acknowledgement** within 10 working days.
- An initial assessment and a severity (CVSS) within 15 working days.
- Coordinated disclosure: the fix and the advisory are published together, with a CVE requested
  through GitHub when one is warranted. You are credited unless you prefer to remain anonymous.

## Supported versions

Only the latest release receives security fixes, as a new release. Until the first release, fixes
land on `main`.
