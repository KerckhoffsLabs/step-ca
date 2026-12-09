# How to contribute

**Please note that according to the [license](LICENSE) all code and content intentionally submitted
for inclusion is covered by the [MIT License](https://opensource.org/licenses/MIT).**

## General feedback and feature requests

Please start a discussion in the [issue tracker](https://github.com/KerckhoffsLabs/pki/issues).

## Reporting problems

Before you report a problem please make sure you have tried to find the solution by:

- following the [guides](docs/), including the troubleshooting sections of
  [local-development.md](docs/local-development.md#troubleshooting) and
  [intune.md](docs/intune.md#troubleshooting)
- searching for similar topics in the [issue tracker](https://github.com/KerckhoffsLabs/pki/issues)

If you have already done that and your problem still persists then please register a new issue in
the [issue tracker](https://github.com/KerckhoffsLabs/pki/issues). The best way to get your problem
fixed is to be as detailed as you can be about it so please make sure that the registered issue
includes (if applicable):

- the release (or commit) of this repository, and which chart, image or guide is involved
- the Kubernetes version and platform (EKS, minikube, ...), and the Helm version
- the values you installed the charts with, **with every secret, key, password and account or
  tenant identifier replaced by a placeholder**
- the guide and step you were following
- the description of the actual result (what is actually happening) and the expected result (what
  would you expect to happen instead)
- the relevant logs (`kubectl logs` of step-ca or the bridge, `kubectl describe` of the failing pod),
  with the same secrets removed

If you believe you have found a security vulnerability, do not open a public issue; report it
privately as described in the [security policy](SECURITY.md) instead.

GitHub supports [markdown](https://docs.github.com/en/get-started/writing-on-github), so when filing
issues make sure you check the formatting before clicking submit.

## Contributing code and content

Before submitting a [pull request](https://docs.github.com/en/pull-requests) with a feature or
substantial code contribution please discuss it with the project members in the
[issue tracker](https://github.com/KerckhoffsLabs/pki/issues). You might also read these two blog
posts on contributing code:
[Open Source Contribution Etiquette](https://tirania.org/blog/archive/2010/Dec-31.html) by Miguel de
Icaza and
[Don't "Push" Your Pull Requests](https://www.igvita.com/2011/12/19/dont-push-your-pull-requests/)
by Ilya Grigorik. Note that all code submissions will be rigorously reviewed and tested by project
members, and only those that maintain the existing style and meet both quality and design
appropriateness will be merged into the source.

Before opening a pull request, run the checks CI runs, with the tools pinned in
[mise.toml](mise.toml):

```bash
mise install
# Pinned release. Helm 4 can't verify a plugin installed from Git, hence --verify=false.
helm plugin install https://github.com/helm-unittest/helm-unittest --version v1.2.1 --verify=false

# Charts (.github/workflows/ci-chart.yml)
for chart in step-ca step-intune; do
  helm unittest helm/$chart && helm/$chart/tests/checksum.sh
  helm lint --strict helm/$chart -f helm/$chart/tests/values/minimal.yaml
  for values in env/local/values.yaml env/production/values.example.yaml; do
    helm template $chart helm/$chart -f helm/$chart/tests/values/minimal.yaml \
      -f helm/$chart/$values | kubeconform -strict -summary
  done
done

# Docs (.github/workflows/ci-docs.yml)
markdownlint-cli2 "docs/*.md" README.md SECURITY.md CONTRIBUTING.md

# Images (.github/workflows/ci-images.yml)
for image in step-ca step-intune intune-mock; do
  docker build --check images/$image && docker build images/$image
done

# Terraform (.github/workflows/ci-terraform.yml), against mocked providers: no credentials, no state
for module in eks step-ca entra; do
  (cd terraform/$module && terraform fmt -check -recursive -diff \
    && terraform init -backend=false -input=false -lockfile=readonly \
    && terraform validate && terraform test)
done
```

Add or update the unit tests in `helm/<chart>/tests/` with every chart change.

Every pull request runs the four CI workflows in full; their jobs and `CodeQL` must pass before
it merges.

A release is a `vX.Y.Z` tag (or `vX.Y.Z-<pre-release>`) pushed on a commit of `main`.
`.github/workflows/cd-images.yml` refuses any other tag or commit, runs the chart tests again on
it, then publishes the images and charts. `:latest` moves only for the highest `X.Y.Z` on `main`.

A change to a guide should have been run, at least on the local setup
([local-development.md](docs/local-development.md)); say in the pull request what was and wasn't
tested.

This repository builds a certificate authority, so its supply chain is kept tight:

- pin every dependency to an exact version and, where possible, a digest or commit: base images by
  digest, upstream sources by release tag and commit, CI tools by version and sha256 hash
- install CI tools from their official release downloads or images, verified against hashes
  committed in the repository (`.github/scripts/install-tools.sh`), not through third-party GitHub
  Actions
- don't add third-party GitHub Actions; actions are referenced by tag and pinned in
  `.github/workflows/actions.lock` (run `gh actions-lock` after changing a workflow)
- never commit keys, certificates other than dummy test fixtures, passwords or other secrets

Commit messages follow [Conventional Commits](https://www.conventionalcommits.org/) (`fix:`,
`feat:`, `docs:`, `ci:`, `chore(deps):`, ...).
