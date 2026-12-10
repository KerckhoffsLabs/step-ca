# OCSP (step-ocsp)

This guide adds an OCSP responder to the PKI, so that relying parties can ask whether a certificate
is revoked and get the answer within minutes of the revocation. step-ca has no OCSP responder of its
own: [step-ocsp](https://github.com/KerckhoffsLabs/step-ocsp) (`helm/step-ocsp`, `images/step-ocsp`)
answers for it, from step-ca's database. It builds on a running CA
([production-aws.md](production-aws.md)) with its public PKI hostname
([intune.md](intune.md#2-turn-on-scep-the-crl-and-the-pki-hostname)). To try it locally first, see
[local-development.md](local-development.md#ocsp).

The CRL (`/crl`) stays published. A checker that has downloaded it may keep it for up to
`crl.cacheDuration`, 24 hours by default; an OCSP answer is valid for 15 minutes.

## How it works

```text
 relying party                                  Kubernetes namespace
 (VPN, RADIUS,          ┌─────────────────────────────────────────────────────────────────┐
  OpenSSL, macOS...)    │                                                                 │
      │ HTTP /ocsp      │                                                                 │
      ▼                 │                                                                 │
 PKI load balancer ─────┼─ HTTP ──▶ Service step-ocsp ──▶ step-ocsp pods (2, any answers) │
 (step-ca's ALB,        │                                    │ SELECT, read-only          │
  port 80)              └────────────────────────────────────┼────────────┬───────────────┘
                                                             ▼            │ kms:Sign
                                         step-ca's PostgreSQL database    ▼
                                         (x509_certs, revoked_x509_certs) AWS KMS (OCSP key)
```

One request:

1. A relying party reads the certificate's OCSP address, `http://$PKI_HOST/ocsp`, and sends it the
   certificate's serial number and its issuer's name and key hashes (`POST /ocsp`, or
   `GET /ocsp/<base64 request>`).
2. The load balancer routes `/ocsp` on port 80 to any step-ocsp pod.
3. step-ocsp checks that the issuer is the intermediate, then looks the serial number up in
   step-ca's database:

   | Database | Answer |
   | --- | --- |
   | in `revoked_x509_certs` | `revoked`, with the revocation time and reason code, signed |
   | else in `x509_certs` | `good`, signed |
   | else, or another issuer | `unauthorized`, unsigned |
   | database error or timeout, or the responder certificate isn't valid now | `tryLater`, unsigned |

4. It signs the answer with the **OCSP key in KMS** and attaches the **responder certificate**, which
   the intermediate issued for that key. The relying party verifies the answer up to the root it
   already trusts.

A revocation in step-ca (`step ca revoke`, or the Intune revocation CronJob) is in the database at
once, so the next request gets `revoked`. A relying party that cached an earlier `good` keeps it
until its `nextUpdate`, at most 15 minutes later.

## Decisions this setup is built on

**A dedicated KMS key, not the intermediate's.** step-ocsp answers anyone who can reach `/ocsp`, so
it never gets the power to issue certificates. Its key, `alias/step-ca-ocsp`, is in KMS like the CA's,
and its key policy lets only step-ocsp's role and the ceremony's signers (`ca_key_signer_arns`) sign
with it, never step-ca. The signers need it once a year, to issue its certificate, and gain nothing:
they can already sign with the intermediate. If it leaked, an attacker could forge OCSP answers,
never certificates. The intermediate issues the
key a **responder certificate** (extended key usage OCSP Signing), which every answer carries.

**No cache.** Every request reads the database and gets a freshly signed answer, so a revocation
counts from the next request. The cost is one KMS signature and up to two primary-key lookups per
request.

**Answers are valid for 15 minutes** (`response.validity`): the longest a relying party may keep
a `good` answer after the certificate was revoked. Shorter means more requests and more signatures.

**Request nonces are ignored**, as RFC 6960 allows: an answer without a nonce can be cached and
shared. `openssl ocsp` warns `WARNING: no nonce in response`; that's expected.

**Unknown serial numbers get `unauthorized`, unsigned.** step-ca records every certificate it
issues, so a serial number it doesn't know isn't one of its certificates. A signed `unknown` would
cost a KMS signature for every random serial number anyone sends. The same goes for a request about
another issuer.

**An error is never `good`.** A database error or timeout, or a responder certificate outside its
validity, gets `tryLater`. step-ocsp refuses to start if the responder certificate isn't issued by
the intermediate, lacks the OCSP Signing extended key usage, has expired, or doesn't hold the KMS
key's public key.

**One address, on the PKI's load balancer.** step-ocsp has no load balancer of its own: its
Ingress joins step-ca's group and adds `/ocsp`, over plain HTTP on port 80, next to `/crl`. OCSP
addresses are `http://`; the answers are signed, so they need no TLS. The address goes into every
certificate, so `$PKI_HOST` has to stay the same for their whole lifetime.

## Before you start

- step-ca running as in [production-aws.md](production-aws.md), with the shell variables from that
  guide (`REPO`, `TF_ENV`, `AWS_REGION`, `NAMESPACE`, `PKI`), `CA_NAME` from
  [pki-setup.md](pki-setup.md#1-choose-the-key-types-root-source-and-lifetimes), and `INT_KEY_URI`
  from [pki-setup.md](pki-setup.md#2-create-the-kms-keys).
- **The PKI's public endpoint**: step-ca's `ingress.enabled`, with its hostname `ingress.host`
  ([intune.md](intune.md#2-turn-on-scep-the-crl-and-the-pki-hostname), step 2). step-ocsp joins
  that load balancer; a deployment without it has no OCSP. In step-ca's chart the endpoint comes
  with `scep.enabled`.
- The AWS credentials allowed to sign with the intermediate key (`ca_key_signer_arns`, as in
  pki-setup.md), for the responder certificate.
- `kubectl`, `helm`, `step`, `step-kms-plugin`, `jq` and `openssl`, as for pki-setup.md.

### Shell variables

Work in the PKI directory from pki-setup.md (`cd $PKI`) and set:

```bash
PKI_HOST=pki.example.com          # step-ca's ingress.host
OCSP_URL=http://$PKI_HOST/ocsp
KMS="awskms:region=$AWS_REGION"
```

## 1. Turn on OCSP in Terraform

Set `ocsp_enabled = true` in `terraform/step-ca/env/$TF_ENV/terraform.tfvars` and apply. Leave out
pki-setup.md's `-var root_key_enabled=true`, which would enable the root key again:

```bash
terraform -chdir=$REPO/terraform/step-ca apply -var-file=env/$TF_ENV/terraform.tfvars
OCSP_KEY_URI=$(terraform -chdir=$REPO/terraform/step-ca output -raw ocsp_key_uri)
echo "$OCSP_KEY_URI"
```

It creates:

- the OCSP key, `alias/step-ca-ocsp`: same key spec as the intermediate, multi-Region,
  `prevent_destroy`, and a key policy that denies `kms:Sign` to every principal but step-ocsp's
  role;
- step-ocsp's IAM role, `step-ocsp`, allowed `kms:Sign` and `kms:GetPublicKey` on that key only,
  and its EKS Pod Identity association with the ServiceAccount `step-ocsp`
  (`ocsp_service_account`) in `$NAMESPACE`;
- the password of the `stepocsp` database role, generated and stored in Secrets Manager as
  `step-ca/db-stepocsp` (output `db_stepocsp_secret_arn`), never in Terraform's state.

## 2. The responder certificate

The intermediate issues the OCSP key its certificate, as in pki-setup.md's ceremony. The template
gives it the OCSP Signing extended key usage only, and the `id-pkix-ocsp-nocheck` extension (OID
`1.3.6.1.5.5.7.48.1.5`, value NULL), which tells relying parties not to check the responder
certificate's own revocation: it can't be revoked in a way they see, hence its one-year lifetime.

```bash
cat > ocsp.tpl <<'EOF'
{
  "subject": {{ toJson .Subject }},
  "keyUsage": ["digitalSignature"],
  "extKeyUsage": ["ocspSigning"],
  "extensions": [{"id": "1.3.6.1.5.5.7.48.1.5", "value": "BQA="}]
}
EOF
step certificate create "$CA_NAME OCSP Responder" ocsp.crt --template ocsp.tpl \
  --kms "$KMS" --key "$OCSP_KEY_URI" \
  --ca intermediate_ca.crt --ca-kms "$KMS" --ca-key "$INT_KEY_URI" \
  --not-after 8760h
```

`--key` names the OCSP key in KMS, so no private key is written. `step` reads its public key and
signs a certificate request with it, proof that the key exists, so your role needs `kms:GetPublicKey`
and `kms:Sign` on it in its IAM policy; the key policy allows `kms:Sign` only to `ca_key_signer_arns`
and step-ocsp. The intermediate key signs the certificate.

Check it with OpenSSL, which names the nocheck extension (`step certificate inspect` shows it only
by its OID, `1.3.6.1.5.5.7.48.1.5`):

```bash
openssl x509 -in ocsp.crt -noout -issuer -enddate -ext keyUsage,extendedKeyUsage,noCheck
```

It shows the issuer `$CA_NAME Intermediate CA`, an expiry one year from now, and:

```text
X509v3 Key Usage: critical
    Digital Signature
X509v3 Extended Key Usage:
    OCSP Signing
OCSP No Check:
```

Keep `ocsp.crt` with the PKI's other files: it's public.

## 3. The database role

step-ocsp reads step-ca's database as `stepocsp`, which may only `SELECT` the two tables of issued
and revoked certificates. Connect as the master user from a throwaway pod, as in
[production-aws.md](production-aws.md#4-database-on-rds) step 4, and show the `stepocsp` password
first:

```bash
RDS_HOST=$(terraform -chdir=$REPO/terraform/step-ca output -raw db_host)
aws secretsmanager get-secret-value --query SecretString --output text \
  --secret-id "$(terraform -chdir=$REPO/terraform/step-ca output -raw db_master_secret_arn)" \
  | jq -r .password
aws secretsmanager get-secret-value --query SecretString --output text \
  --secret-id "$(terraform -chdir=$REPO/terraform/step-ca output -raw db_stepocsp_secret_arn)"
kubectl -n $NAMESPACE run psql --rm -it --image=postgres:18 --restart=Never -- \
  psql "host=$RDS_HOST user=postgres dbname=postgres sslmode=require"
```

`psql` asks for the master password (the first one). Create the role and give it the `stepocsp`
password (the second) when `\password` asks for it:

```sql
CREATE ROLE stepocsp LOGIN;
\password stepocsp
GRANT CONNECT ON DATABASE stepca TO stepocsp;
```

Then, in the `stepca` database (`\c stepca`), where step-ca created its tables on its first start:

```sql
GRANT SELECT ON x509_certs, revoked_x509_certs TO stepocsp;
```

Nothing else: step-ocsp never writes, and can't read step-ca's other tables (one-time tokens, ACME
state).

Give step-ocsp the password in a Secret, through a file descriptor as for step-ca:

```bash
kubectl -n $NAMESPACE create secret generic step-ocsp-db --from-file=password=<(
  aws secretsmanager get-secret-value --query SecretString --output text \
    --secret-id "$(terraform -chdir=$REPO/terraform/step-ca output -raw db_stepocsp_secret_arn)" \
  | tr -d '\n')
```

To rotate it, do as for `stepca` ([production-aws.md](production-aws.md#4-database-on-rds)): bump
`secret_string_wo_version` of `stepocsp` in `rds.tf`, apply, run `\password stepocsp`, replace the
Secret, and restart step-ocsp (`kubectl -n $NAMESPACE rollout restart deployment/step-ocsp`).

## 4. Install step-ocsp

Copy `helm/step-ocsp/env/production/values.example.yaml` to
`helm/step-ocsp/env/production/values.yaml` (git-ignored) and set:

- `db.host`: `$RDS_HOST`, step-ca's `db.host`. The example verifies the database's certificate
  (`verify-full`) with the `rds-ca-bundle` ConfigMap step-ca already uses;
- `kms.uri`: `awskms:region=$AWS_REGION`;
- `ingress.host`: `$PKI_HOST`;
- `ingress.groupName`: step-ca's load balancer group, step-ca's full name: `step-ca` for a release
  named `step-ca`;
- `ingress.annotations`: the same group-wide and port-80 annotations as step-ca's
  `ingress.annotations` (below);
- `image`, only when installing from a checkout, as for step-ca.

`serviceAccount.name` stays `step-ocsp`, Terraform's `ocsp_service_account`: EKS Pod Identity gives
the role to that name only.

Install the chart published with the release (`oci://ghcr.io/<owner>/<repo>/charts/step-ocsp`), or
from the checkout:

```bash
helm install step-ocsp $REPO/helm/step-ocsp -n $NAMESPACE \
  -f $REPO/helm/step-ocsp/env/production/values.yaml \
  --set kms.key="$OCSP_KEY_URI" \
  --set-file certificates.responder=$PKI/ocsp.crt \
  --set-file certificates.issuer=$PKI/intermediate_ca.crt
kubectl -n $NAMESPACE rollout status deployment/step-ocsp
kubectl -n $NAMESPACE logs deployment/step-ocsp | grep starting
kubectl -n $NAMESPACE get ingress step-ocsp step-ca-crl
```

The two replicas spread across zones and nodes, and a PodDisruptionBudget keeps one up during node
drains. Both Ingresses show the same address: one load balancer, so `$PKI_HOST` needs no DNS
change.

### The shared load balancer

step-ocsp's Ingress joins step-ca's Ingress group (`alb.ingress.kubernetes.io/group.name`), so the
AWS Load Balancer Controller builds one load balancer from step-ca's Ingresses and step-ocsp's.
The Ingresses of a group must agree on every setting of the load balancer and of the listeners they
share. **Set any group-wide or port-80 annotation identically in both charts' `ingress.annotations`**:
`alb.ingress.kubernetes.io/scheme`, `alb.ingress.kubernetes.io/inbound-cidrs` (port 80 is shared
with `/crl`; step-ca's chart also puts it on SCEP's port 443), and any of `security-groups`, `subnets`, `ip-address-type`, `load-balancer-attributes`
or `wafv2-acl-arn` you set. If they differ, the controller rejects the whole group: SCEP and the CRL
stop being updated too, not only OCSP. Change them in both charts together, and check the
controller's events after each upgrade:

```bash
kubectl -n $NAMESPACE describe ingress step-ocsp | grep -A5 Events
```

The HTTPS settings (`certificate-arn`, `ssl-policy`) are for step-ca's port 443, which step-ocsp
doesn't use: they need not be copied. The chart refuses `alb.ingress.kubernetes.io/ssl-redirect`,
which would send port 80, `/crl` included, to HTTPS.

### Draining on restarts

On SIGTERM (a rollout, a node drain), step-ocsp fails `/readyz` and keeps answering for
`shutdownDelay`, 10 seconds, then finishes its in-flight requests for up to 10 more seconds before
it exits. The load balancer stops sending it requests in two ways:

- the controller deregisters the pod's target as soon as Kubernetes removes the pod from the
  Service's endpoints, usually within a few seconds. The target group then sends it no new request
  and gives in-flight ones its **deregistration delay** (300 seconds by default) to finish; the pod
  is gone long before that, which is harmless for requests that take milliseconds;
- the target group's health check, `/readyz` on the health port, marks the pod unhealthy after
  `unhealthy-threshold-count` failed checks (2), one every `healthcheck-interval-seconds` (15): up
  to 30 seconds, more than `shutdownDelay`. It's the backstop if deregistration is slow, and it
  also takes out a pod whose database connection fails.

If relying parties see errors (HTTP 502) during rollouts, deregistration took longer than
`shutdownDelay`. Make the health check catch a draining pod within it, and end the deregistration
delay with the pod:

```yaml
ingress:
  annotations:
    alb.ingress.kubernetes.io/healthcheck-interval-seconds: "5"
    alb.ingress.kubernetes.io/healthcheck-timeout-seconds: "2"
    alb.ingress.kubernetes.io/unhealthy-threshold-count: "2"
    alb.ingress.kubernetes.io/target-group-attributes: deregistration_delay.timeout_seconds=10
```

These are target-group settings: they apply to step-ocsp's target group only, so they're safe in the
shared group and must not be copied to step-ca. The health-check timeout must be shorter than the
interval. Or raise `shutdownDelay` (up to `60s`), with `terminationGracePeriodSeconds` at least
`shutdownDelay` plus 10 seconds: the chart refuses less.

## 5. Point certificates at it

A relying party finds the responder through the certificate's Authority Information Access
extension. step-ca writes it from the provisioner's X.509 template: add
`"ocspServer": ["http://<pki host>/ocsp"]`, next to `crlDistributionPoints`. Add it only once
step-ocsp answers (the first `openssl ocsp` check of step 6, which doesn't need it, passes): an
address goes into every certificate for its whole lifetime, and one that doesn't answer is a dead
end for relying parties.

For the Intune SCEP provisioner, the template of
[intune.md](intune.md#3-scep-provisioner-and-webhooks) step 3 gets one more line, before
`crlDistributionPoints`:

```text
  "ocspServer": ["$OCSP_URL"],
```

Write it again with that line, with `CRL_URL` as in intune.md's shell variables, and put it in the
provisioner:

```bash
CRL_URL=http://$PKI_HOST/crl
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
  "ocspServer": ["$OCSP_URL"],
  "crlDistributionPoints": ["$CRL_URL"]
}
EOF
grep -E 'ocspServer|crlDistributionPoints' scep.tpl
jq --rawfile tpl scep.tpl '(.provisioners[] | select(.name == "intune") | .options.x509.template) = $tpl' \
   provisioners.json > provisioners.new && mv provisioners.new provisioners.json
```

`grep` must show both addresses in full, `http://` and the hostname: an empty variable would write
`""` into every certificate.

Other provisioners: [administration.md](administration.md#revocation-addresses-crl-and-ocsp). A
provisioner without a template needs one to carry the address. Apply the provisioners as any
change, after review:

```bash
helm upgrade step-ca $REPO/helm/step-ca -n $NAMESPACE --reset-then-reuse-values \
  -f $REPO/helm/step-ca/env/production/values.yaml -f provisioners.json
kubectl -n $NAMESPACE rollout status deployment/step-ca
```

The change applies to certificates issued from then on. Certificates issued before have no OCSP
address; relying parties keep using the CRL for them until they're renewed. Both stay published.

## 6. Verify

With a certificate of this CA, `x.crt` (for example one from
`step ca certificate x.example.com x.crt x.key --provisioner ops`):

```bash
openssl ocsp -issuer intermediate_ca.crt -cert x.crt -url http://$PKI_HOST/ocsp -CAfile root_ca.crt
```

Expected:

```text
WARNING: no nonce in response
Response verify OK
x.crt: good
        This Update: ...
        Next Update: ...
```

`Response verify OK`: the answer is signed by the responder certificate, which chains to the root.
`Next Update` is 15 minutes after `This Update`. The certificate needs no OCSP address for this
check: `-url` gives it.

Revoke it, with the `ops` provisioner, and check again. No restart is needed:

```bash
SERIAL=$(step certificate inspect x.crt --format json | jq -r .serial_number)
step ca revoke --reasonCode 1 --reason "OCSP check" $SERIAL
openssl ocsp -issuer intermediate_ca.crt -cert x.crt -url http://$PKI_HOST/ocsp -CAfile root_ca.crt
```

It now prints `x.crt: revoked`, with the revocation time and `Reason: keyCompromise`. The answer
carries the RFC 5280 reason code (`--reasonCode`), not the free text; without a code it has none.

The GET form, which caches and proxies can keep, gives the same answer:

```bash
REQ=$(openssl ocsp -issuer intermediate_ca.crt -cert x.crt -reqout - | base64 -w0 \
  | sed 's/+/%2B/g; s/\//%2F/g; s/=/%3D/g')
curl -fsS -o get.der "http://$PKI_HOST/ocsp/$REQ"
openssl ocsp -respin get.der -issuer intermediate_ca.crt -cert x.crt -CAfile root_ca.crt
```

Each request is logged, with its serial number and status:

```bash
kubectl -n $NAMESPACE logs deployment/step-ocsp | grep 'ocsp request'
```

A certificate issued after step 5 carries the address, and `openssl x509 -in <cert> -noout -ocsp_uri`
prints it.

## Renewing the responder certificate

The responder certificate lasts a year. Renew it at least a month before it expires, with the same
key:

```bash
step certificate inspect ocsp.crt --short   # shows "to:" (expiry)
```

1. Re-run step 2 (same `$OCSP_KEY_URI`, new certificate), with the signer's credentials.
2. Roll it out. The pods restart one at a time, because the certificate changed:

   ```bash
   helm upgrade step-ocsp $REPO/helm/step-ocsp -n $NAMESPACE --reset-then-reuse-values \
     --set-file certificates.responder=$PKI/ocsp.crt
   kubectl -n $NAMESPACE rollout status deployment/step-ocsp
   ```

step-ocsp warns in its log at startup when the certificate expires within twice
`response.validity`, and caps each answer's `nextUpdate` at the certificate's expiry. Once it has
expired, every answer is `tryLater` and `/readyz` fails: renew it before. Alert on its expiry date.

After a [renewal of the intermediate](pki-setup.md#renewing-the-intermediate) (same key), upgrade
step-ocsp with the new `intermediate_ca.crt` too (`--set-file certificates.issuer=...`). A new
intermediate key needs a new responder certificate as well.

## Rate limiting: not yet

step-ocsp signs an answer for every request about a known certificate, with KMS, and has no rate
limit yet: it comes in a follow-up release. Until then, anyone who can reach `/ocsp` can make it
sign as fast as it can, on the account's KMS request quota, which step-ca's issuance shares.

Restrict who can reach it where you can. The load balancer is shared, and step-ca's chart puts its
`ingress.annotations` on both its Ingresses, SCEP on port 443 and the CRL on port 80: the first two
measures below also restrict SCEP enrollment and the CRL. With Intune devices enrolling from the
internet, they would stop enrolling from outside the allowed networks.

- an `internal` load balancer, if every relying party, every CRL client and every enrolling
  device is on the corporate network or VPN;
- `alb.ingress.kubernetes.io/inbound-cidrs`, with the networks of the relying parties, the CRL's
  clients and the enrolling devices, in **both** charts' `ingress.annotations`
  ([The shared load balancer](#the-shared-load-balancer)). Through step-ca's chart it applies to
  both ports, as [intune.md](intune.md#2-turn-on-scep-the-crl-and-the-pki-hostname) says;
- an AWS WAF rate-based rule on the load balancer (`wafv2-acl-arn`, in both charts as well).

Watch the KMS `Sign` calls on the OCSP key in CloudTrail, or its CloudWatch metrics.

## Troubleshooting

| Symptom | Likely cause |
| --- | --- |
| `openssl ocsp`: `Responder Error: unauthorized (6)` | The serial number isn't in step-ca's database: the certificate wasn't issued by this CA. Or `-issuer` isn't the intermediate in `certificates.issuer`: after an intermediate renewal, upgrade step-ocsp with the new one. |
| `openssl ocsp`: `Responder Error: trylater (3)` | step-ocsp can't read the database: the `ocsp request` log line has `status=tryLater` and the error. `password authentication failed`: `step-ocsp-db` doesn't hold the `stepocsp` password (step 3). `permission denied for table`: the `GRANT SELECT` is missing (step 3). Or the responder certificate has expired: renew it. |
| `openssl ocsp`: `Response Verify Failure` | `-CAfile` isn't this CA's root, or the responder certificate wasn't issued by the intermediate (step 2). |
| HTTP 404 from the load balancer on `/ocsp` | step-ocsp's Ingress isn't in step-ca's group: `ingress.groupName` isn't step-ca's full name, or the controller rejected the group (`kubectl describe ingress step-ocsp`). Or the request went to port 443: OCSP is on plain HTTP only. |
| `kubectl describe ingress`: `conflicting ...` event, and `/scep`, `/crl` changes no longer applied | The group-wide or port-80 annotations differ between step-ca and step-ocsp ([The shared load balancer](#the-shared-load-balancer)). Set them identically in both. |
| HTTP 502 or 503 from the load balancer | No healthy target: the pods aren't ready (`kubectl -n $NAMESPACE get pods -l app.kubernetes.io/name=step-ocsp`); `/readyz` fails while the database is unreachable. During rollouts only: [Draining on restarts](#draining-on-restarts). |
| Pod exits at startup, log `responder certificate check` | `certificates.responder` isn't issued by `certificates.issuer`, lacks OCSP Signing, has expired, or isn't for `kms.key`'s key (step 2). |
| Pod exits at startup, log `signer` with `AccessDeniedException` | The pod has no step-ocsp role: `serviceAccount.name` isn't Terraform's `ocsp_service_account`, or the release is in another namespace than `$NAMESPACE`. Fix it, then restart: credentials are injected when the pod is created. |
| `helm install` fails: `shutdownDelay (...) plus step-ocsp's 10s drain must fit` | Raise `terminationGracePeriodSeconds` to `shutdownDelay` plus 10 seconds or more. |
| A revoked certificate is still accepted | The relying party uses a cached answer (at most 15 minutes old), or the CRL, or doesn't check revocation. Certificates issued before step 5 carry no OCSP address. |
