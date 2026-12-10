# Microsoft Intune (SCEP)

This guide lets Intune-managed workstations get certificates from step-ca over SCEP, wherever they
are. It builds on a running production CA ([production-aws.md](production-aws.md)). To try the
whole flow locally without Microsoft first, see
[local-development.md](local-development.md#scep-with-the-intune-mock).

## How it works

```text
 Intune-managed device                       Kubernetes namespace
 (anywhere)            ┌───────────────────────────────────────────────────────────────────────┐
      │ HTTPS /scep    │                                                                       │
      ▼                │                                                                       │
 PKI load balancer ────┼─ HTTP ──▶ Service step-ca-scep ──▶ step-ca :9080 (only /scep and /crl) │
 (ALB, TLS with ACM)   │                                     │  RA key: mounted file           │
                       │                                     │  webhooks (HTTPS)               │
                       │                                     ▼                                 │
                       │                           Service step-intune ──▶ bridge pods         │
                       └──────────────────────────────────────────────────────────────┬────────┘
                                                                                      │ HTTPS
                                                              Entra ID, Graph, Intune ◀┘
```

One enrollment:

1. Intune gives the device a SCEP profile with a one-time challenge.
2. The device fetches the CA certificates (GetCACert), then sends its certificate request,
   encrypted to the **RA certificate**.
3. step-ca decrypts it with the **RA key** and calls the bridge's `/validate` webhook.
4. The bridge (`helm/step-intune`, built from
   [step-intune](https://github.com/KerckhoffsLabs/step-intune)) asks Intune whether the challenge
   is valid for that request.
5. If it is, step-ca issues the certificate with the **intermediate key in KMS**, signs its reply
   with the RA key, and calls `/notify`. The bridge reports the issued certificate to Intune.

One revocation, the other way round: when a device is retired or wiped, Intune queues a revocation
request for each certificate it issued it. Every 15 minutes a CronJob
(`step-intune revoke`, from the same chart and image) downloads the requests for this CA, revokes
each certificate on step-ca with a provisioner that can only revoke, and reports the results to
Intune.

## Decisions this setup is built on

**The CA keys must be RSA.** Windows and Intune can't verify ECDSA CA signatures. Both the root
and the intermediate must be RSA, which is chosen when the PKI is created
([pki-setup.md](pki-setup.md#1-choose-the-key-types-root-source-and-lifetimes)) and can't be
changed afterwards. A CA with ECDSA keys needs a new PKI for Intune.

**The RA key is a software key, outside KMS.** It's the only private key of this PKI that isn't in
KMS, and the [design rules](architecture.md#design-rules) make this exception explicitly:

- It can't live in AWS KMS. Devices encrypt their requests with RSA PKCS#1 v1.5, and AWS KMS only
  decrypts RSA-OAEP. step-ca also signs its replies with the same key, and a KMS key can either sign
  or decrypt, never both.
- It isn't a CA key: it can't issue certificates. Only the intermediate in KMS does that.
  If it leaked, an attacker could read captured enrollment requests (the challenges in them are
  one-time and checked by Intune per device) and pose as the SCEP server, but every certificate
  they handed out would fail to chain to the root. Rotating the RA key ends both.
- It's stored in **AWS Secrets Manager** (encrypted with KMS, access controlled by IAM). The
  **Secrets Store CSI Driver** reads it with step-ca's own role when step-ca's pod starts and mounts
  it read-only, in memory, into that pod only. No Kubernetes Secret holds it. It's never in Git, in
  Helm values, in Terraform's state or in the step-ca database: the provisioner only names the
  file's path.

**Devices reach a SCEP-only endpoint.** step-ca serves SCEP on a second, plain-HTTP listener that
answers only `/scep/...` and `/crl` (the certificate revocation list), nothing else. The chart
publishes that listener on its own Service, `step-ca-scep`, so the main CA stays internal even when
devices enroll from the internet.

**One public PKI hostname**, `$PKI_HOST` (e.g. `pki.example.com`), on an Application Load Balancer
that the AWS Load Balancer Controller makes from two Ingresses of the chart:

| Port | Protocol | Path | For |
| --- | --- | --- | --- |
| 443 | HTTPS, TLS ended by the ALB with an ACM certificate | `/scep/...` only | Devices enrolling |
| 80 | Plain HTTP | `/crl` only | Revocation checkers (CRL addresses are `http://`) |

Anything else, such as `/scep` over plain HTTP or `/crl` over HTTPS, gets the load balancer's 404:
the ALB routes by path, which a network load balancer can't.

**Exposure is chosen at deployment time**, through the load balancer's scheme:

| Mode | Load balancer scheme | Devices that can enroll |
| --- | --- | --- |
| Internal | `internal` | On the corporate network, in the VPC or on VPN |
| Internet | `internet-facing` | Anywhere |

## Before you start

- step-ca running as in [production-aws.md](production-aws.md), with **RSA** root and intermediate
  keys, the shell variables from that guide (`REPO`, `TF_ENV`, `AWS_REGION`, `ACCOUNT_ID`, `NAMESPACE`,
  `PKI`), and
  `INT_KEY_URI` from [pki-setup.md](pki-setup.md#2-create-the-kms-keys).
- A DNS name for the PKI, e.g. `pki.example.com`, and an **ACM certificate** for it in the
  cluster's region.
- The **AWS Load Balancer Controller** in the cluster
  ([production-aws.md](production-aws.md#the-eks-cluster)), and subnets tagged for it:
  `kubernetes.io/role/elb=1` on public subnets for an internet-facing load balancer,
  `kubernetes.io/role/internal-elb=1` on private ones for an internal one.
- In the cluster:
  - The [Secrets Store CSI Driver](https://secrets-store-csi-driver.sigs.k8s.io/) and its
    [AWS provider](https://github.com/aws/secrets-store-csi-driver-provider-aws), which mount the
    RA key into step-ca. The provider's chart installs both:

    ```bash
    helm repo add aws-secrets-manager https://aws.github.io/secrets-store-csi-driver-provider-aws
    helm install secrets-provider-aws aws-secrets-manager/secrets-store-csi-driver-provider-aws \
      -n kube-system --version 3.2.0
    ```

  - [cert-manager](https://cert-manager.io/docs/installation/helm/) and Smallstep's
    [step-issuer](https://github.com/smallstep/step-issuer), for the bridge's certificate (step 4).
- In Microsoft Entra ID, an **app registration** for the bridge with the application permissions
  **Microsoft Intune API → `scep_challenge_provider`** and **Microsoft Graph →
  `Application.Read.All`**, admin consent granted. The revocation CronJob uses the same app;
  Microsoft documents no further permission for it. `terraform/entra` creates it
  ([below](#the-bridges-entra-app)); to create it by hand instead, the click path is in
  step-intune's
  [step-ca setup guide](https://github.com/KerckhoffsLabs/step-intune/blob/main/docs/step-ca-setup.md#1-entra-id-app-registration).
- Your `step` CLI connected to the CA, and its provisioners file, `provisioners.json`
  ([administration.md](administration.md)).

### The bridge's Entra app

`terraform/entra` creates the app and its service principal, and grants the two permissions. Run
it with the [Azure CLI](https://learn.microsoft.com/cli/azure/install-azure-cli) signed in as an
Entra admin who can grant admin consent to application permissions (Privileged Role Administrator
or Global Administrator). Its state goes in the same bucket as the other modules', and holds no
secret: the client secret is created in step 3, outside Terraform.

```bash
for f in terraform.tfvars s3.tfbackend; do
  cp $REPO/terraform/entra/env/production/$f.example $REPO/terraform/entra/env/production/$f
done
az login --tenant <your tenant's ID or domain> --allow-no-subscriptions
terraform -chdir=$REPO/terraform/entra init -reconfigure -backend-config=env/$TF_ENV/s3.tfbackend
terraform -chdir=$REPO/terraform/entra apply -var-file=env/$TF_ENV/terraform.tfvars
```

Its outputs `tenant_id` and `client_id` are the bridge's `intune.tenantId` and `intune.clientId`
(step 6).

### Shell variables

Work in the PKI directory from pki-setup.md (`cd $PKI`) and set:

```bash
PKI_HOST=pki.example.com
CRL_URL=http://$PKI_HOST/crl
OCSP_URL=http://$PKI_HOST/ocsp    # only with the OCSP responder (ocsp.md)
KMS="awskms:region=$AWS_REGION"
DEVICE_CERT_DAYS=365        # device certificates' lifetime in days: 7, 30, 365, ...
```

`CRL_URL` is the certificate revocation list's address, and `OCSP_URL` the OCSP responder's
([ocsp.md](ocsp.md)). They go into every certificate, so the hostname has to stay the same for
their whole lifetime.

`DEVICE_CERT_DAYS` is how long device certificates last, in days. Choose it with the SCEP profile
in Intune: set the profile's validity period to the same value (see `--x509-default-dur` below).

## 1. The RA certificate and key

Create the RA key and its certificate, issued by the intermediate (Windows rejects an RA
certificate signed by the root). It needs the AWS credentials allowed to sign with the intermediate
key, as in pki-setup.md:

```bash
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

The key is written unencrypted on purpose: step-ca reads it without a password, and its protection
is Secrets Manager, IAM and the read-only, in-memory mount.

`terraform/step-ca` creates the secret, `step-ca/scep-ra-key`, and lets the step-ca role read it,
and nothing else: set `scep_enabled = true` in
`terraform/step-ca/env/$TF_ENV/terraform.tfvars` and apply. Leave out pki-setup.md's
`-var root_key_enabled=true`, which would enable the root key again:

```bash
terraform -chdir=$REPO/terraform/step-ca apply -var-file=env/$TF_ENV/terraform.tfvars
```

Terraform never holds the key itself: store it with the AWS CLI, then delete the local copy:

```bash
aws secretsmanager put-secret-value --secret-id step-ca/scep-ra-key --secret-string file://ra.key
shred -u ra.key
```

Keep `ra.crt`: it's public, and you need it in step 3.

The chart mounts it at `/etc/step-ca/scep/ra.key` (`scep.raKey`). The file is owned by root and
readable by all, because the CSI driver can't give it step-ca's group; only step-ca runs in the pod.

If the secret is missing or has no value, or the step-ca role can't read it, **step-ca doesn't
start at all**: its pod waits in `ContainerCreating`, with a `FailedMount` event. A CSI volume
can't be optional.

## 2. Turn on SCEP, the CRL and the PKI hostname

Uncomment the `scep:`, `ingress:` and `crl:` blocks in your step-ca values,
`helm/step-ca/env/production/values.yaml` (made from `values.example.yaml` next to it), and set:

- `ca.dnsNames`: add `step-ca.$NAMESPACE.svc`, step-ca's name inside the cluster. step-issuer
  (step 7) and the revocation CronJob (step 6) call step-ca by it, and step-ca accepts a request
  only on one of its `ca.dnsNames`. The chart denies it to every provisioner, like the CA's other
  names;
- `ingress.host`: `$PKI_HOST`;
- `alb.ingress.kubernetes.io/certificate-arn`: the ACM certificate's ARN;
- `alb.ingress.kubernetes.io/scheme`: `internet-facing` or `internal` (see the table above);
- optionally `alb.ingress.kubernetes.io/inbound-cidrs`, to limit the client networks. It applies
  to both ports: whoever checks revocation (VPN or Wi-Fi servers, for example) must be in it too.

Never set `alb.ingress.kubernetes.io/ssl-redirect`: it would send the CRL's port 80 to HTTPS for
every Ingress sharing the load balancer, and the chart refuses it.

The CRL's address is `http://$PKI_HOST/crl`, the value of `$CRL_URL`. step-ca writes it into the
CRL (its Issuing Distribution Point), and the template in step 3 writes it into certificates. The
two must be exactly the same: a revocation checker ignores a CRL whose address differs from the
certificate's, and then can't see revocations. Set `crl.idpURL` only if you publish the CRL at
another address.

This CRL covers the certificates step-ca issues, not the intermediate: no CRL signed by the root
is published, so the intermediate has no CRL address ([architecture.md](architecture.md#scope)).
Checking a device certificate's revocation works. A check of the whole chain fails on the
intermediate: on a Windows device, `certutil -verify -urlfetch` verifies the device certificate
against `/crl`, then reports `CRYPT_E_NO_REVOCATION_CHECK` for the intermediate. Anything that
checks the whole chain by default should reject these certificates until it is configured not to
require the intermediate's revocation status. Windows NPS, for 802.1X and Wi-Fi with EAP-TLS, is
one.

Then upgrade:

```bash
helm upgrade step-ca $REPO/helm/step-ca -n $NAMESPACE --reset-then-reuse-values -f $REPO/helm/step-ca/env/production/values.yaml
kubectl -n $NAMESPACE rollout status deployment/step-ca
kubectl -n $NAMESPACE get ingress step-ca-scep step-ca-crl
```

Both Ingresses show the same address, that of the one load balancer, once it's created. Point
`$PKI_HOST` at it in DNS (a CNAME, or a Route 53 alias). The main `step-ca` Service doesn't change:
keep it internal.

## 3. SCEP provisioner and webhooks

The provisioners are Helm values: this step and the next two add theirs to the provisioners file
(`provisioners.json`, [administration.md](administration.md#the-provisioners-file)), and step 7
applies them.

Write the certificate template: step-ca's default one, for client authentication only (a device
proves who it is; it serves nothing), plus the CRL's address, so that whoever checks a device's
certificate knows where to look for its revocation:

```bash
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
```

Add the provisioner, with its two webhooks. The bridge's address is its Service name; with the
release named `step-intune`:

```bash
BRIDGE=https://step-intune.$NAMESPACE.svc
jq --rawfile tpl scep.tpl \
   --arg crt "$(openssl base64 -A -in ra.crt)" \
   --arg dur "$((DEVICE_CERT_DAYS * 24))h" \
   --arg bridge "$BRIDGE" \
   '.provisioners += [{
      type: "SCEP", name: "intune",
      includeRoot: true, encryptionAlgorithmIdentifier: 2,
      decrypterCertificate: $crt,
      decrypterKey: "softkms:path=/etc/step-ca/scep/ra.key",
      claims: {defaultTLSCertDuration: $dur, maxTLSCertDuration: $dur},
      options: {
        x509: {template: $tpl},
        webhooks: [
          {name: "intune-challenge", kind: "SCEPCHALLENGE", certType: "X509", url: ($bridge + "/validate")},
          {name: "intune-notify", kind: "NOTIFYING", certType: "X509", url: ($bridge + "/notify")}
        ]}}]' \
   provisioners.json > provisioners.new && mv provisioners.new provisioners.json
```

- `decrypterKey`: the RA key, by its path in step-ca's pod, where the chart mounts it from Secrets
  Manager. Only that path and the RA certificate (`decrypterCertificate`, base64) go into
  `ca.json`; the chart refuses the key itself (`decrypterKeyPEM`).
- The **challenge webhook** (`SCEPCHALLENGE`) has the bridge ask Intune whether each request's
  challenge is genuine. The chart refuses a SCEP provisioner without one: step-ca would then
  compare the device's challenge with a static `challenge`, a secret the chart also refuses, and
  without one accept an *empty* challenge: any client could get a certificate.
- The **notify webhook** (`NOTIFYING`) reports each issuance, or failure, back to Intune.
- Neither webhook has a secret. step-ca doesn't read one from `ca.json` and signs its calls with an
  empty key; the bridge recognizes step-ca by its client certificate instead (step 6).
- `options.x509.template`: certificates are for client authentication only, and carry the CRL's
  address. step-ca's default would also make them TLS server certificates, for whatever names
  Intune approves. Without `crl.enabled`, drop the `crlDistributionPoints` line; without the OCSP
  responder ([ocsp.md](ocsp.md)), the `ocspServer` line. A change applies to certificates issued
  from then on.
- `claims`: device certificates last `$DEVICE_CERT_DAYS` days. step-ca reads durations in hours at
  most (`8760h`, not `365d`), hence `* 24`. Intune doesn't send the SCEP profile's validity period
  to a third-party CA: without these claims step-ca gives its default, 24 hours, whatever the
  profile says. Keep the profile's period equal to this one, so that its renewal threshold (a
  percentage of the period) means what it says: with 20 % and 7 days, devices renew about a day
  and a half before expiry, so a device offline longer than that loses its certificate. A change
  applies to certificates issued from then on.
- `includeRoot`: GetCACert returns the root too, which Windows needs to match the root in its
  SCEP profile.
- `encryptionAlgorithmIdentifier: 2`: AES-256-CBC. Windows rejects the default (DES).

The bridge's Secret holds only the Entra client secret. Put it in `CLIENT_SECRET` one of two
ways. With `terraform/entra`, create it straight into the variable (`--append` keeps the app's
other secrets):

```bash
CLIENT_SECRET=$(az ad app credential reset --append --display-name step-intune --years 1 \
  --id "$(terraform -chdir=$REPO/terraform/entra output -raw client_id)" --query password -o tsv)
```

Or, for a secret you already have, type it (`read -rs` keeps it off the screen and out of your
shell history):

```bash
read -rs CLIENT_SECRET
```

Then create the Secret:

```bash
kubectl -n $NAMESPACE create secret generic step-intune-secrets \
  --from-file=INTUNE_CLIENT_SECRET=<(printf %s "$CLIENT_SECRET")
unset CLIENT_SECRET
```

You can also keep it in Secrets Manager and sync it into the Secret with a tool such as External
Secrets Operator; only the Secret's name and key matter to the bridge's chart.

## 4. The bridge's TLS certificate

step-ca only calls webhooks over HTTPS, so the bridge needs a certificate for
`step-intune.$NAMESPACE.svc` that step-ca trusts. step-issuer has cert-manager get it from step-ca
and renew it.

Add a provisioner for step-issuer that can only issue that name, for 90 days. Its certificate
template fixes the name: whatever a request asks for, the certificate is for
`step-intune.$NAMESPACE.svc` alone, and for server use only. Anyone who gets the provisioner's
password can't get a certificate for another name. (The CA's own names are denied to every
provisioner anyway: [administration.md](administration.md#reserve-the-cas-names).)

```bash
cat > step-issuer.tpl <<EOF
{
  "subject": {"commonName": "step-intune.$NAMESPACE.svc"},
  "sans": [{"type": "dns", "value": "step-intune.$NAMESPACE.svc"}],
  "keyUsage": ["digitalSignature"{{ if typeIs "*rsa.PublicKey" .Insecure.CR.PublicKey }}, "keyEncipherment"{{ end }}],
  "extKeyUsage": ["serverAuth"]
}
EOF
openssl rand -hex 32 | tr -d '\n' > issuer.pass
step crypto jwk create issuer.pub.json issuer.key.json --kty EC --curve P-256 --use sig \
  --password-file issuer.pass
jq --argjson key "$(cat issuer.pub.json)" \
   --arg enc "$(step crypto jose format < issuer.key.json)" \
   --rawfile tpl step-issuer.tpl \
   '.provisioners += [{type: "JWK", name: "step-issuer", key: $key, encryptedKey: $enc,
     claims: {defaultTLSCertDuration: "2160h", maxTLSCertDuration: "2160h"},
     options: {x509: {template: $tpl}}}]' \
   provisioners.json > provisioners.new && mv provisioners.new provisioners.json
kubectl -n $NAMESPACE create secret generic step-issuer-password --from-file=password=issuer.pass
KID=$(jq -r .kid issuer.pub.json)
shred -u issuer.pass issuer.key.json
```

The password has no trailing newline, so `--from-file` keeps it exact. The issuer and the
certificate are created in step 7, once step-ca serves the provisioner.

## 5. The revocation provisioner

The revocation CronJob signs its revoke requests with a JWK provisioner of its own. Its certificate
template always fails, so it can't issue a certificate: whoever gets its key and password can
revoke the CA's certificates, never get one. Revoking isn't special to it: step-ca lets any JWK
provisioner revoke any serial number, so `ops` and `step-issuer` can too, and their passwords
deserve the same care.

```bash
openssl rand -hex 32 | tr -d '\n' > revoke.pass
step crypto jwk create revoke.pub.json revoke.key.json --kty EC --curve P-256 --use sig \
  --password-file revoke.pass
step crypto jose format < revoke.key.json | tr -d '\n' > revoke.key
jq --argjson key "$(cat revoke.pub.json)" --rawfile enc revoke.key \
   '.provisioners += [{type: "JWK", name: "intune-revoke", key: $key, encryptedKey: $enc,
     options: {x509: {template: "{{ fail \"intune-revoke only revokes certificates\" }}"}}}]' \
   provisioners.json > provisioners.new && mv provisioners.new provisioners.json
kubectl -n $NAMESPACE create secret generic step-intune-revoke \
  --from-file=key=revoke.key --from-file=password=revoke.pass
shred -u revoke.pass revoke.key revoke.key.json
```

`revoke.key` is the provisioner's private key, encrypted with the password: the provisioner's
`encryptedKey`. The password has no trailing newline, so `--from-file` keeps it exact.

The CronJob calls step-ca's main endpoint, `https://step-ca.$NAMESPACE.svc`, which step 2 added to
the CA's `ca.dnsNames`: the revoke token is for that address.

## 6. Install the bridge

Copy `helm/step-intune/env/production/values.example.yaml` to `helm/step-intune/env/production/values.yaml`
(git-ignored) and set `intune.tenantId` and `intune.clientId`, `terraform/entra`'s outputs (and
`image` when installing from a checkout, as for step-ca).

The example turns on **mutual TLS** (`clientAuth`) and **unsigned webhook calls**
(`webhook.allowUnsigned`): step-ca presents its own TLS certificate when it calls the webhooks, and
the bridge answers `/validate` and `/notify` only to a certificate from step-ca's root (the step-ca
chart's `step-ca-certs` ConfigMap) that carries one of `clientAuth.dnsNames`. Set those names to
one of step-ca's `ca.dnsNames`. The names matter: the same root issues the enrolled devices'
certificates, and without them each device's certificate would pass. Other clients get `403`, or
fail the TLS handshake.

That certificate is the only check: step-ca's calls carry no usable signature (step 3). It holds
because no provisioner can get a certificate with step-ca's name (the chart denies those names,
[administration.md](administration.md#reserve-the-cas-names)): only step-ca has one, which it
issues to itself with the intermediate key in KMS. The bridge's chart refuses
`webhook.allowUnsigned` without `clientAuth`, and the step-ca chart refuses a webhook with
`disableTLSClientAuth`, which would stop step-ca from presenting its certificate.

The webhooks only work once the bridge has its certificate (step 7), so enrollments can't succeed
before then. Install the chart published with the release, like step-ca's
(`oci://ghcr.io/<owner>/<repo>/charts/step-intune`), or from the checkout:

```bash
helm install step-intune $REPO/helm/step-intune -n $NAMESPACE -f $REPO/helm/step-intune/env/production/values.yaml
```

The example also turns on the revocation CronJob (`revoke`). Set `revoke.issuerName` to the
intermediate's common name (`$CA_NAME Intermediate CA` from pki-setup.md; `step certificate inspect
intermediate_ca.crt --format json | jq -r '.subject.common_name[0]'` prints it), and `revoke.stepca.url`
to `https://step-ca.$NAMESPACE.svc`, the name step 2 added to `ca.dnsNames`. Intune sends only the requests for that issuer,
and the command refuses any other: step-ca would otherwise record the revocation of any serial
number, even one it never issued. To turn the CronJob off, set `revoke.enabled: false`.

## 7. Upgrade step-ca, then check

Apply the three provisioners (after review, as any provisioner change). The upgrade restarts
step-ca, which registers `/scep/intune` and starts the SCEP listener:

```bash
helm upgrade step-ca $REPO/helm/step-ca -n $NAMESPACE --reset-then-reuse-values \
  -f $REPO/helm/step-ca/env/production/values.yaml -f provisioners.json
kubectl -n $NAMESPACE rollout status deployment/step-ca
step ca provisioner list | jq -r '.[].name'
```

Now create step-issuer's issuer and the bridge's certificate:

```bash
kubectl -n $NAMESPACE apply -f - <<EOF
apiVersion: certmanager.step.sm/v1beta1
kind: StepIssuer
metadata:
  name: step-issuer
spec:
  url: https://step-ca.$NAMESPACE.svc
  caBundle: $(base64 -w0 < root_ca.crt)
  provisioner:
    name: step-issuer
    kid: $KID
    passwordRef:
      name: step-issuer-password
      key: password
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: step-intune
spec:
  secretName: step-intune-tls
  commonName: step-intune.$NAMESPACE.svc
  dnsNames: [step-intune.$NAMESPACE.svc]
  duration: 2160h
  renewBefore: 720h
  issuerRef:
    group: certmanager.step.sm
    kind: StepIssuer
    name: step-issuer
EOF
kubectl -n $NAMESPACE wait certificate/step-intune --for=condition=Ready --timeout=2m
kubectl -n $NAMESPACE rollout status deployment/step-intune
kubectl -n $NAMESPACE logs deployment/step-intune | grep starting
```

The bridge's pods start once `step-intune-tls` exists. The `starting` line shows
`tls=true mtls=true`. cert-manager renews the certificate 30 days before it expires. The bridge
checks its certificate files every minute and switches to the renewed pair without a restart; if
the new pair fails to load, it logs an error and keeps the old one. It also logs a warning once the
certificate is in the last tenth of its lifetime without having been renewed: alert on that
warning, or on the expiry date in `step-intune-tls`.

Check that the revocation provisioner can't issue: `step ca certificate test.example.com test.crt
test.key --provisioner intune-revoke` asks for its password and fails with
`intune-revoke only revokes certificates` (or earlier, with a wrong password: the real one is gone
with `revoke.pass`, which is fine). Run the CronJob once without waiting for its schedule:

```bash
kubectl -n $NAMESPACE create job revoke-check --from=cronjob/step-intune-revoke
kubectl -n $NAMESPACE wait job/revoke-check --for=condition=Complete --timeout=2m
kubectl -n $NAMESPACE logs job/revoke-check
kubectl -n $NAMESPACE delete job revoke-check
```

Its last line, `revocation run done requests=0 ...`, means it reached Intune and found nothing to
do.

Check the public endpoint:

```bash
curl -fsS "https://$PKI_HOST/scep/intune?operation=GetCACaps"
curl -fsS "https://$PKI_HOST/scep/intune?operation=GetCACert" \
  | openssl pkcs7 -inform DER -print_certs -noout | grep subject
curl -s -o /dev/null -w '%{http_code}\n' "https://$PKI_HOST/admin/provisioners"
curl -s -o /dev/null -w '%{http_code}\n' "http://$PKI_HOST/scep/intune?operation=GetCACaps"
curl -s -o /dev/null -w '%{http_code}\n' "https://$PKI_HOST/crl"
curl -fsS "$CRL_URL" | openssl crl -inform DER -noout -text \
  | grep -E -A2 'Issuer:|Next Update|Issuing Distribution Point'
```

The first lists the capabilities (`AES`, `SHA-256`, ...). The second shows the RA certificate,
the intermediate and the root. The next three print `404`: nothing but SCEP and the CRL is on this
endpoint, SCEP isn't served over plain HTTP, and the CRL isn't served over HTTPS. The last shows
the CRL: issued by the intermediate, valid for `crl.cacheDuration` (24 hours by
default), and with `$CRL_URL` as its Issuing Distribution Point.

## 8. Intune profiles

In the Intune admin center, create for **Windows 10 and later**, and assign to the same group:

1. **Trusted certificate** profiles: one with the root (destination store **Computer certificate
   store – Root**), one with the intermediate (**– Intermediate**). Export them as DER:

   ```bash
   step certificate format root_ca.crt --out root.cer
   step certificate format intermediate_ca.crt --out intermediate.cer
   ```

2. A **SCEP certificate** profile with, at least:

   | Field | Value |
   | --- | --- |
   | Certificate type | Device |
   | Subject name format | e.g. `CN={{DeviceName}}` or `CN={{AAD_Device_ID}}` |
   | Key storage provider | Enroll to TPM KSP, otherwise Software KSP |
   | Key usage | Digital signature and Key encipherment |
   | Key size | 2048 |
   | Hash algorithm | SHA-2 |
   | Root certificate | the root's Trusted certificate profile |
   | Extended key usage | e.g. Client Authentication |
   | SCEP server URLs | `https://pki.example.com/scep/intune` |

The subject's common name must be a valid DNS name: step-ca refuses one with a space, an
underscore or an apostrophe ([administration.md](administration.md#reserve-the-cas-names)). Windows
device names qualify (letters, digits and hyphens), and so does the Entra device ID; a user's
display name doesn't.

There's no challenge to configure: Intune puts a fresh one in each request. Field-by-field details
and the reasons behind them are in step-intune's
[step-ca setup guide](https://github.com/KerckhoffsLabs/step-intune/blob/main/docs/step-ca-setup.md#3-intune-profiles).

## 9. Verify

Sync a targeted device (**Settings → Accounts → Access work or school → Info → Sync**). The issued
certificate appears in `Cert:\LocalMachine\My`, issued by your intermediate. On the cluster:

```bash
kubectl -n $NAMESPACE logs deployment/step-intune | grep -iE "validat|notif"
kubectl -n $NAMESPACE logs deployment/step-ca | grep '/scep/'
```

## Revoking a certificate

**From Intune.** Retiring or wiping a device makes Intune queue a revocation request for each
certificate it issued the device, including those of SCEP profiles deleted since and those already
expired or renewed. The CronJob carries them out at its next run, at most 15 minutes later, and
reports the results to Intune. A failed request is sent again: Intune holds back the requests it
handed out for an hour, then sends those it got no result for, or a retryable failure.

Don't count on deleting a SCEP profile, or removing its assignment, to revoke its certificates.
Microsoft lists it among the triggers, but in our tests Intune queued no request and Windows kept
the certificates; they were revoked when the device was retired. To revoke them sooner, revoke them
by hand (below).

```bash
kubectl -n $NAMESPACE get jobs -l app.kubernetes.io/component=revoke
kubectl -n $NAMESPACE logs job/<the latest one>
```

Each revocation logs `certificate revoked` with its serial number, and the run ends with
`revocation run done requests=... revoked=... already_revoked=... failed=...`. A run with a failed
request, or that couldn't reach Intune or step-ca, fails its Job (exit code 1). The results it
reports are listed in step-intune's
[revocation guide](https://github.com/KerckhoffsLabs/step-intune/blob/main/docs/revocation.md).

**By hand**, for a certificate Intune doesn't know about, or without waiting: revoke it in step-ca,
by its serial number.

```bash
SERIAL=$(step certificate inspect device.crt --format json | jq -r .serial_number)
step ca revoke --reason "device retired" $SERIAL
```

Without the certificate file, take the serial number from the device (`Cert:\LocalMachine\My`);
Windows shows it in hexadecimal, and `step ca revoke` wants it in decimal. `step ca revoke` asks
for a provisioner and its password: use `ops` ([pki-setup.md](pki-setup.md#5-create-the-first-provisioner)). If
Intune asks for the same revocation later, the CronJob reports it as done.

Either way, step-ca publishes a new CRL at once (`generateOnRevoke`), and otherwise renews it
before it expires. A checker that already downloaded the previous CRL may keep using it until its
`nextUpdate`, so a revocation can take up to `crl.cacheDuration` to be seen everywhere. With the
OCSP responder ([ocsp.md](ocsp.md)), a checker that asks it sees the revocation within 15 minutes.
A revoked certificate can't be renewed.

The intermediate certificate carries no CRL address: only device certificates do. A checker set to
require revocation information for the whole chain (some VPN or RADIUS servers can be) would also
need a CRL signed by the root key, which this setup doesn't publish.

## Rotation

| What | When | How |
| --- | --- | --- |
| RA key and certificate | Before `ra.crt` expires (1 year) | Repeat step 1, which stores the new key with `put-secret-value`. Then put the new certificate in the provisioner (`jq --arg crt "$(openssl base64 -A -in ra.crt)" '(.provisioners[] \| select(.name == "intune") \| .decrypterCertificate) = $crt' provisioners.json > provisioners.new && mv provisioners.new provisioners.json`) and upgrade step-ca as in step 7: its pods restart, mounting the new key with the new certificate. Devices get the new RA certificate from GetCACert. |
| Bridge certificate | cert-manager renews it every 60 days | Nothing: the bridge checks its certificate files every minute and reloads the new pair (step 7). |
| Entra client secret | Before it expires in Entra | Create a new one in Entra and replace it in `step-intune-secrets`: step 3's `kubectl create secret` command with `--dry-run=client -o yaml \| kubectl replace -f -` appended. Restart the bridge (`kubectl -n $NAMESPACE rollout restart deployment/step-intune`). The revocation CronJob reads it at each run. Delete the old secret in Entra only once both work with the new one (bridge: an enrollment, or `intune notified` in its logs; CronJob: a run without `invalid_client`): a new secret isn't accepted everywhere at once, and is refused with `invalid_client` until it is. |
| Revocation provisioner's key | If exposed | Remove `intune-revoke` from `provisioners.json`, delete `step-intune-revoke`, repeat step 5, and upgrade step-ca. The next run uses the new key. |

Restarts are needed because step-ca and the bridge read these files and variables when they start;
a changed secret alone doesn't restart them. The bridge's TLS certificate is the exception.

## Troubleshooting

| Symptom | Likely cause |
| --- | --- |
| SCEP endpoint doesn't answer, or `404` on GetCACaps/GetCACert | step-ca wasn't upgraded with the `intune` provisioner (step 7): `step ca provisioner list` doesn't show it. |
| `helm upgrade` fails: `a SCEP provisioner needs a SCEPCHALLENGE webhook` | The `intune` provisioner lost its `intune-challenge` webhook (step 3). |
| `helm upgrade` fails: `scep.raKey.secretsManager.secret is required` | Name the RA key's secret in the values, or leave the default, `step-ca/scep-ra-key` (step 2). |
| step-ca pod stuck in `ContainerCreating`, event `FailedMount ... Failed fetching secret` | The RA key's secret doesn't exist or has no value, or the step-ca role can't read it: apply `terraform/step-ca` with `scep_enabled = true` and store the key (step 1). |
| step-ca pod stuck in `ContainerCreating`, event `driver name secrets-store.csi.k8s.io not found` | The Secrets Store CSI Driver isn't installed (prerequisites). |
| step-ca log: SCEP provisioner `failed creating decrypter` at startup | The secret holds another key than the provisioner's `decrypterCertificate`, or the RA key isn't mounted (`scep.enabled` off) (steps 1 to 3). Fix it, then restart step-ca. |
| Bridge log: `discovery returned HTTP 401` | The Entra app lacks Graph `Application.Read.All`, or admin consent hasn't propagated. |
| `kubectl get stepissuer` not Ready, step-issuer log: `error decrypting provisioner key with provided password` | `step-issuer-password` doesn't hold the exact password: a `--from-file` Secret keeps a trailing newline. Create it from a file without one, as in step 4. |
| Certificate `step-intune` stays not Ready after fixing the issuer | cert-manager waits up to an hour before retrying a failed request. Delete the failed `CertificateRequest` (`kubectl -n $NAMESPACE get certificaterequest`) to retry now. |
| step-ca log: webhook `x509: certificate signed by unknown authority` or name mismatch | The bridge's certificate isn't from this CA or isn't for `step-intune.<namespace>.svc` (step 4). |
| Bridge log: `request without a verified client certificate`, or `client certificate "…" has none of the allowed DNS names`; enrollments fail | `clientAuth.dnsNames` doesn't hold one of step-ca's `ca.dnsNames` (step 6). A client other than step-ca gets the same log: expected. |
| Device: "the signature of the certificate cannot be verified" | The RA certificate was signed by the root instead of the intermediate (step 1). |
| Device: "The hash value is not correct" | The provisioner lacks `includeRoot: true` (step 3). |
| Revocation job: `requests=0` while Intune shows revocations pending | `revoke.issuerName` isn't exactly the intermediate's common name (step 6). |
| Revocation job: step-ca answers `401` | `revoke.stepca.url` isn't on one of step-ca's `ca.dnsNames`, or `step-intune-revoke` doesn't hold `intune-revoke`'s current key (step 5). |
| Revocation job: the provisioner key can't be decrypted | `password` in `step-intune-revoke` isn't the key's password; a trailing newline counts (step 5). |
| Revocation job pod in `CreateContainerConfigError` | `step-intune-revoke` or `step-intune-secrets` is missing, or lacks a key. |

More device-side failure modes are listed in step-intune's
[Gotchas](https://github.com/KerckhoffsLabs/step-intune/blob/main/docs/step-ca-setup.md#gotchas).
