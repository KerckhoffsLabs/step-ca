# Administration

The CA's configuration is code. Provisioners (which clients may get certificates, and how) are
Helm values, rendered into `ca.json`, and step-ca runs with remote administration **off**: there's
no admin API, no admin users, and no `step ca provisioner add`/`update`/`remove` or
`step ca admin …` against the running CA. To change a provisioner, change the values, have the change reviewed, and run
`helm upgrade`. The upgrade restarts every step-ca replica, one at a time, on the same
configuration, so no replica ever serves an old set of provisioners.

The database (PostgreSQL) keeps what step-ca records while it runs: the certificates it issued,
revocations, the CRL, used one-time tokens and ACME state. See [Where this state lives](#where-this-state-lives).

## Connect your `step` CLI

Once per machine, bootstrap a `step` configuration for the CA. A separate `STEPPATH` keeps it apart
from any other CA you use:

```bash
export STEPPATH=~/.step-myca
step ca bootstrap --ca-url https://ca.internal.example.com \
  --fingerprint "$(step certificate fingerprint root_ca.crt)"
```

Locally, the URL is `https://ca.kerckhoffslabs.local`, the CA's load balancer, named in
`/etc/hosts` (see [local-development.md](local-development.md#7-get-a-test-certificate)).

List the provisioners the CA serves. Anyone who can reach the CA can:

```bash
step ca provisioner list | jq -r '.[] | "\(.name)\t\(.type)"'
```

## The provisioners file

Keep the provisioners in a values file of their own, `provisioners.json`, next to your other
deployment values, in your deployment repository (the production values files in this repository
are git-ignored). It holds `{"provisioners": [...]}`, each entry a provisioner object as step-ca's
documentation describes it for `ca.json`. JSON is valid YAML, so Helm reads it with `-f`; `jq`
edits it. The first entry, `ops`, comes from [pki-setup.md](pki-setup.md#5-create-the-first-provisioner).

The commands in this guide run in the directory that holds `provisioners.json` and the CA's
certificates (`cd $PKI`, pki-setup.md's directory), with the variables of
[production-aws.md](production-aws.md#prerequisites) set (`REPO`, `NAMESPACE`...).

None of it is secret: a JWK provisioner's private key is encrypted with its password, which stays
with whoever uses the provisioner. The chart refuses the settings that would put a secret in
`ca.json` (a webhook `secret`, `bearerToken` or `basicAuth`, a static SCEP `challenge`), and step-ca
would ignore the webhook ones anyway.

Apply a change, after review:

```bash
helm upgrade step-ca $REPO/helm/step-ca -n $NAMESPACE --reset-then-reuse-values \
  -f $REPO/helm/step-ca/env/production/values.yaml -f provisioners.json
kubectl -n $NAMESPACE rollout status deployment/step-ca
step ca provisioner list | jq -r '.[].name'
```

### Add a JWK provisioner (scripts and services with a password)

Create its key pair. `step` asks for the provisioner's password: use a long random one (for example
`openssl rand -base64 24`) and give it to the service that will use the provisioner. Its encrypted
private key is published on the CA's `/provisioners` endpoint, so anyone can try to guess the
password offline.

```bash
step crypto jwk create services.pub.json services.key.json --kty EC --curve P-256 --use sig
jq --argjson key "$(cat services.pub.json)" \
   --arg enc "$(step crypto jose format < services.key.json)" \
   '.provisioners += [{type: "JWK", name: "services", key: $key, encryptedKey: $enc,
     claims: {defaultTLSCertDuration: "24h", maxTLSCertDuration: "720h"}}]' \
   provisioners.json > provisioners.new && mv provisioners.new provisioners.json
shred -u services.key.json
```

After the upgrade, a client gets a certificate with:

```bash
step ca certificate myservice.example.com svc.crt svc.key --provisioner services
```

A JWK provisioner issues any name it's asked for. To fix the names instead, give it an X.509
template (`options.x509.template`), as intune.md does for the bridge's certificate.

### Add an ACME provisioner (certbot, cert-manager, Caddy, ...)

```bash
jq '.provisioners += [{type: "ACME", name: "acme"}]' \
   provisioners.json > provisioners.new && mv provisioners.new provisioners.json
```

After the upgrade, ACME clients use the directory URL `https://<ca-name>/acme/acme/directory`.
Check it answers:

```bash
curl -s --cacert root_ca.crt https://ca.internal.example.com/acme/acme/directory | jq .
```

ACME clients must trust `root_ca.crt` and be able to reach the CA. Likewise, the CA must be able
to reach the clients to validate the HTTP-01 or TLS-ALPN-01 challenges.

### Change a provisioner

For example, the default and maximum certificate lifetimes:

```bash
jq '(.provisioners[] | select(.name == "acme") | .claims) =
      {defaultTLSCertDuration: "72h", maxTLSCertDuration: "168h"}' \
   provisioners.json > provisioners.new && mv provisioners.new provisioners.json
```

After the upgrade:

```bash
step ca provisioner list | jq '.[] | select(.name=="acme") | .claims'
```

### Remove a provisioner

```bash
jq 'del(.provisioners[] | select(.name == "acme"))' \
   provisioners.json > provisioners.new && mv provisioners.new provisioners.json
```

Certificates already issued by it stay valid until they expire or are revoked.

### SCEP

SCEP (used, for example, by Microsoft Intune) has its own provisioner type, `SCEP`. SCEP
clients encrypt their requests to an RSA key, the **RA key**, and step-ca signs its replies with
the same key.

**The RA key can't be in AWS KMS**, whatever the CA's key types. Devices encrypt with RSA
PKCS#1 v1.5, which AWS KMS can't decrypt (it only supports RSA-OAEP), and a KMS key can't both
decrypt and sign. That includes the intermediate key: don't rely on step-ca's default of using the
intermediate for SCEP. Give every SCEP provisioner its own RA key instead, mounted into step-ca from
Secrets Manager by the chart (`scep.raKey`) and referenced by path:
`"decrypterKey": "softkms:path=/etc/step-ca/scep/ra.key"`. (`decrypterKey` is the `ca.json` key; the
`step` CLI's `--scep-decrypter-key-uri` flag has another name, which the chart refuses.)

For Intune, the whole setup (RA key, SCEP-only endpoint, webhooks, the step-intune bridge, the
revocation CronJob and its revoke-only provisioner, and the Intune profiles) is in
[intune.md](intune.md).

### Revocation addresses (CRL and OCSP)

A relying party can only check a certificate's revocation at an address the certificate carries:
the CRL's (`crlDistributionPoints`, [intune.md](intune.md#2-turn-on-scep-the-crl-and-the-pki-hostname))
and the OCSP responder's (`ocspServer`, [ocsp.md](ocsp.md)). step-ca writes them from the
provisioner's X.509 template; its default template writes neither. Give each provisioner whose
certificates are checked a template: step-ca's default one plus the CRL's address, with `PKI_HOST`
set to the PKI's hostname (step-ca's `ingress.host`):

```bash
cat > leaf.tpl <<EOF
{
  "subject": {{ toJson .Subject }},
  "sans": {{ toJson .SANs }},
{{- if typeIs "*rsa.PublicKey" .Insecure.CR.PublicKey }}
  "keyUsage": ["keyEncipherment", "digitalSignature"],
{{- else }}
  "keyUsage": ["digitalSignature"],
{{- end }}
  "extKeyUsage": ["serverAuth", "clientAuth"],
  "crlDistributionPoints": ["http://$PKI_HOST/crl"]
}
EOF
jq --rawfile tpl leaf.tpl '(.provisioners[] | select(.name == "acme") | .options.x509.template) = $tpl' \
   provisioners.json > provisioners.new && mv provisioners.new provisioners.json
```

Without `crl.enabled`, drop the `crlDistributionPoints` line and the comma ending the line before.
Once step-ocsp answers at `http://$PKI_HOST/ocsp` ([ocsp.md](ocsp.md), its step 6 passes), add its
address before `crlDistributionPoints`:

```text
  "ocspServer": ["http://$PKI_HOST/ocsp"],
```

Not before: an address goes into every certificate for its whole lifetime, and one that doesn't
answer is a dead end for relying parties. A provisioner that already has a template (the Intune
SCEP one, the bridge's) gets the lines added to it instead. The change applies to certificates
issued from then on; certificates issued before keep the addresses they have.

## Reserve the CA's names

Without a policy, any provisioner that lets the requester choose the names (JWK, X5C, OIDC, ...)
issues a certificate for the CA's own name, valid for both server and client authentication. (ACME
first makes the requester prove control of the name.) Whoever holds such a provisioner's password
could then pass for step-ca: to clients, and to the Intune bridge, which accepts webhook calls only
from a client certificate carrying step-ca's name ([intune.md](intune.md#6-install-the-bridge)).

The chart prevents it: `ca.json` always carries a CA-wide policy denying every `ca.dnsNames` entry
(names under `x509.deny.dns`, IP addresses under `x509.deny.ip`). Add a name to `ca.dnsNames` and
it's denied too. The optional `policy` value adds rules of your own (the `authority.policy` object
of `ca.json`), but can't remove these. The policy doesn't affect step-ca's own TLS certificate,
which step-ca issues to itself without it.

Any policy also makes step-ca check each certificate's **common name**: one that isn't an IP
address, an email address or a URI must be a valid DNS name. A common name with a space, an
underscore or an apostrophe (`John's iPhone`, `user_name`) is refused, from every provisioner,
SCEP included. Request such certificates with a DNS-safe common name and put the rest in other
fields; for Intune, see the subject name format in [intune.md](intune.md#8-intune-profiles).

Check that the name is refused:

```bash
step ca certificate ca.internal.example.com test.crt test.key --provisioner ops
```

```text
The request was forbidden by the certificate authority: dns name "ca.internal.example.com" not allowed
```

What it doesn't cover: a wildcard certificate such as `*.internal.example.com`. step-ca's policies
can't deny a literal wildcard name without an allow list, which would also restrict every other
certificate, devices' included. TLS clients accept a wildcard certificate for the CA's name; the
Intune bridge doesn't: it compares the names exactly. Like every other service's name, that one is
guarded by who holds the provisioners.

## Migrate from remote administration

Up to chart versions with `bootstrapAdmin`, step-ca ran with remote administration on: provisioners
and admins lived in the database, and each replica read them only when it started. The chart now
refuses `bootstrapAdmin` (`bootstrapAdmin was replaced by provisioners`). To move an existing CA,
with the variables of [production-aws.md](production-aws.md#prerequisites) set:

1. **Export the provisioners**, except SCEP ones. The list is public, so no admin login is needed:

   ```bash
   cd $PKI
   step ca provisioner list \
     | jq '{provisioners: [.[] | select(.type != "SCEP")]}' > provisioners.json
   ```

   These objects work as they are in `ca.json`. `admin`, the provisioner the chart created at
   installation, stays: it's a JWK provisioner, with the same password, and it's what the other
   guides call `ops` (a new CA's first provisioner,
   [pki-setup.md](pki-setup.md#5-create-the-first-provisioner)). Without remote administration it
   no longer administers anything; it still issues and revokes certificates, by hand, for example.

   SCEP provisioners don't export: step-ca replaces their challenge, RA certificate and RA key
   fields with `*** REDACTED ***`. Rebuild each one instead. For Intune, add `intune` back with the
   command of [intune.md](intune.md#3-scep-provisioner-and-webhooks) step 3, in `$PKI`, with the
   `ra.crt` already in use and the same `scep.tpl` (`step ca provisioner list` shows its current
   template, under `options.x509.template`). The rebuilt provisioner has no static challenge and no
   webhook secrets: the chart refuses both, and step-ca doesn't read the secrets from `ca.json`.

   A CA-wide policy you set with `step ca policy authority` stays behind in the database. The
   chart now denies `ca.dnsNames` by itself; carry any other rule into the `policy` value
   (`step ca policy authority view` shows IP entries as `ips`; in `ca.json` the key is `ip`).

2. **Check the result** while the old setup still runs. `helm template` renders the chart with the
   values of the next step, and stops with an explanation if it refuses a provisioner:

   ```bash
   helm template step-ca $REPO/helm/step-ca -n $NAMESPACE \
     -f $REPO/helm/step-ca/env/production/values.yaml -f $PKI/provisioners.json \
     --set-file certificates.root=$PKI/root_ca.crt \
     --set-file certificates.intermediate=$PKI/intermediate_ca.crt \
     --set kms.intermediateKey="$INT_KEY_URI" > /dev/null && echo OK
   ```

3. **Upgrade step-ca** without `bootstrapAdmin`, with the provisioners file.
   `--reset-then-reuse-values` would carry the old `bootstrapAdmin` value along, so pass every
   value again, as at installation ([production-aws.md](production-aws.md#6-install-step-ca)):

   ```bash
   helm upgrade step-ca $REPO/helm/step-ca -n $NAMESPACE --reset-values \
     -f $REPO/helm/step-ca/env/production/values.yaml -f $PKI/provisioners.json \
     --set-file certificates.root=$PKI/root_ca.crt \
     --set-file certificates.intermediate=$PKI/intermediate_ca.crt \
     --set kms.intermediateKey="$INT_KEY_URI"
   kubectl -n $NAMESPACE rollout status deployment/step-ca
   ```

   From then on step-ca sends its webhook calls unsigned, which the bridge still refuses:
   enrollments fail until the next step is done. Run the two back to back.

4. **Switch the Intune bridge to unsigned webhook calls**, if you run it: in its values, set
   `webhook.allowUnsigned: true` (it needs `clientAuth`, which
   [intune.md](intune.md#6-install-the-bridge) already sets), and upgrade it.

5. **Check:** `step ca provisioner list` shows the same provisioners; a device enrolls; the
   revocation CronJob's next run succeeds; step-issuer renews the bridge's certificate. Certificates
   issued before the migration renew and revoke as before: step-ca finds their provisioner by name
   and key in `ca.json` just as it did in the database.

   **ACME accounts don't carry over.** An ACME account created before the migration is tied to
   its provisioner's database ID, which a provisioner from `ca.json` doesn't have: step-ca refuses
   the account's requests (`account provisioner does not match requested provisioner`), and its
   orders in progress. Each ACME client must register a new account: for cert-manager, delete the
   Secret named in the Issuer's `privateKeySecretRef`, and it registers again. External account
   binding (EAB) keys are managed through the admin API, which is now off: an ACME provisioner that
   requires them can't take new accounts. Check that an ACME client renews.

6. **Then** remove the two webhook secrets from the bridge's Secret: they're no longer read.

   ```bash
   kubectl -n $NAMESPACE patch secret step-intune-secrets --type=json -p \
     '[{"op":"remove","path":"/data/SCEP_VALIDATE_SECRET"},{"op":"remove","path":"/data/SCEP_NOTIFY_SECRET"}]'
   ```

   If your values don't set `replicaCount: 2` yet (the production example does), move to two
   replicas now, with a `helm upgrade`.

**Rollback:** set the bridge back to `webhook.allowUnsigned: false` and upgrade it, then
`helm rollback` step-ca. step-ca then reads the provisioners and admins from the database again, as
they were before the migration: changes made in `provisioners.json` since aren't there. This needs
the webhook secrets still in the bridge's Secret, which is why step 6 comes last.

## Scheduled renewals

The PKI's own certificates expire; renew each before it does:

| What | When | How |
| --- | --- | --- |
| Intermediate certificate | Before it expires (its lifetime from pki-setup.md step 1) | [pki-setup.md](pki-setup.md#renewing-the-intermediate) |
| OCSP responder certificate (OCSP only) | Yearly, at least a month before it expires | [ocsp.md](ocsp.md#renewing-the-responder-certificate): same key, new certificate, `helm upgrade` of step-ocsp |
| Intune RA certificate (Intune only) | Yearly, before `ra.crt` expires | [intune.md](intune.md#rotation) |

## Where this state lives

| What | Where | Backed up by |
| --- | --- | --- |
| Provisioners, CA-wide policy | `provisioners.json` and your values, in your deployment repository | Git |
| Issued certificates, revocations, CRL, used one-time tokens, ACME accounts and orders | PostgreSQL | your database backups |
| CA keys | AWS KMS | KMS (never exported) |

A database restored from a backup brings back the issued certificates and revocations as of that
backup; the provisioners come from the values either way. After a migration, the old `provisioners`
and `admins` tables stay in the database, unused.
