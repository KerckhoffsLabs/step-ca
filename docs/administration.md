# Administration

step-ca runs with **remote administration** on. Provisioners (which clients may get certificates,
and how) and admins (who may change provisioners) live in the database. You manage them with
`step ca provisioner …` and `step ca admin …` against the running CA, without redeploying.

The `admin` provisioner in `ca.json` (from [pki-setup.md](pki-setup.md#5-create-the-bootstrap-admin-provisioner))
is only used on the very first start, when step-ca copies it into the database. Editing it in the
Helm values afterwards has no effect.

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

## How admin login works

Every admin command authenticates you with a short-lived token from an admin's provisioner. Without
flags, `step` asks which provisioner to use and for its password. It first prints
`No admin credentials found. You must login to execute admin commands.`; that's normal.

To avoid the prompts, pass:

```bash
--admin-provisioner <provisioner> --admin-subject <admin name> [--admin-password-file <file>]
```

Right after installation there's exactly one admin: the super admin **`step`**, on the **`admin`**
provisioner, with the password you chose in pki-setup.md:

```bash
step ca admin list --admin-provisioner admin --admin-subject step
```

```text
SUBJECT   PROVISIONER   TYPE
step      admin (JWK)   SUPER_ADMIN
```

## Reserve the CA's names

Without a policy, any provisioner that lets the requester choose the names (JWK, X5C, OIDC, ...)
issues a certificate for the CA's own name, valid for both server and client authentication. (ACME
first makes the requester prove control of the name.) Whoever
holds such a provisioner's password could then pass for step-ca: to clients, and to the Intune
bridge, which accepts webhook calls from a client certificate carrying step-ca's name
([intune.md](intune.md#6-install-the-bridge)). Deny the CA's names for the whole CA, once, right
after installation:

```bash
step ca policy authority x509 deny dns ca.internal.example.com
```

List every entry of `ca.dnsNames`: names with `deny dns`, IP addresses with `deny ip`. step-ca
applies the policy at once and keeps it in the database. It doesn't affect step-ca's own TLS
certificate, which step-ca issues to itself without the policy. When you add a name to
`ca.dnsNames` (for example the public name of an internet-facing CA,
[production-aws.md](production-aws.md#exposure-internal-or-internet-facing)), add it here too.

Check that the name is refused:

```bash
step ca certificate ca.internal.example.com test.crt test.key --provisioner admin
```

```text
The request was forbidden by the certificate authority: dns name "ca.internal.example.com" not allowed
```

Why for the whole CA: open-source step-ca with a database refuses policies on a single provisioner
(`operation not supported in standalone mode`). A CA-wide policy that only denies these names
restricts nothing else, devices' certificates included.

What it doesn't cover: a wildcard certificate such as `*.internal.example.com`. step-ca's policies
can't deny a literal wildcard name without an allow list, and TLS clients accept a wildcard
certificate for the CA's name. The Intune bridge doesn't: it compares the names exactly. Like
every other service's name, that one is guarded by who holds the provisioners.

## Replace the default admin

`step` is a shared, generic login. Give each person their own admin instead, then remove `step`.

1. Create a provisioner for the new admin. `--create` generates its key pair; `step` asks for the
   new admin's password:

   ```bash
   step ca provisioner add alice --type JWK --create \
     --admin-provisioner admin --admin-subject step
   ```

2. Make `alice@example.com` a super admin on that provisioner:

   ```bash
   step ca admin add alice@example.com alice --super \
     --admin-provisioner admin --admin-subject step
   ```

3. Log in as the new admin and check:

   ```bash
   step ca admin list --admin-provisioner alice --admin-subject alice@example.com
   ```

4. Remove the default admin:

   ```bash
   step ca admin remove step --admin-provisioner alice --admin-subject alice@example.com
   ```

   After that, logging in as `step` fails with
   `unable to load admin with subject(s) [step step] and provisioner 'admin'`.

Repeat steps 1 and 2 for each admin. Leave out `--super` for an admin who may manage provisioners
but not other admins.

The `admin` **provisioner** still exists after this, and anyone with its password can still get
certificates for any name. Once your own admins work, remove it too, unless you use it to issue
certificates:

```bash
step ca provisioner remove admin --admin-provisioner alice --admin-subject alice@example.com
```

In production, consider an **OIDC provisioner** for admins (`step ca provisioner add … --type OIDC`),
so admin logins go through your identity provider instead of shared JWK passwords.

## Manage provisioners

The provisioners decide which clients can get certificates. The examples below run as the admin
`alice`; add `--admin-provisioner alice --admin-subject alice@example.com` to each, or let `step`
prompt.

List them. This needs no admin login:

```bash
step ca provisioner list | jq -r '.[] | "\(.name)\t\(.type)"'
```

### Add a JWK provisioner (scripts and services with a password)

```bash
step ca provisioner add services --type JWK --create \
  --x509-default-dur 24h --x509-max-dur 720h
```

A client then gets a certificate with:

```bash
step ca certificate myservice.example.com svc.crt svc.key --provisioner services
```

### Add an ACME provisioner (certbot, cert-manager, Caddy, ...)

```bash
step ca provisioner add acme --type ACME
```

ACME clients use the directory URL `https://<ca-name>/acme/acme/directory`. Check it answers:

```bash
curl -s --cacert root_ca.crt https://ca.internal.example.com/acme/acme/directory | jq .
```

ACME clients must trust `root_ca.crt` and be able to reach the CA. Likewise, the CA must be able
to reach the clients to validate the HTTP-01 or TLS-ALPN-01 challenges.

### Change a provisioner

For example, the default and maximum certificate lifetimes:

```bash
step ca provisioner update acme --x509-default-dur 72h --x509-max-dur 168h
```

Check the result:

```bash
step ca provisioner list | jq '.[] | select(.name=="acme") | .claims'
```

### Remove a provisioner

```bash
step ca provisioner remove acme
```

Certificates already issued by it stay valid until they expire.

### SCEP

SCEP (used, for example, by Microsoft Intune) has its own provisioner type, `--type SCEP`. SCEP
clients encrypt their requests to an RSA key, the **RA key**, and step-ca signs its replies with
the same key.

**The RA key can't be in AWS KMS**, whatever the CA's key types. Devices encrypt with RSA
PKCS#1 v1.5, which AWS KMS can't decrypt (it only supports RSA-OAEP), and a KMS key can't both
decrypt and sign. That includes the intermediate key: don't rely on step-ca's default of using the
intermediate for SCEP. Give every SCEP provisioner its own RA key instead, mounted into step-ca from
Secrets Manager by the chart (`scep.raKey`) and referenced by path:
`--scep-decrypter-key-uri "softkms:path=/etc/step-ca/scep/ra.key"`.

After adding a SCEP provisioner, restart step-ca: it registers `/scep/<provisioner>` only when it
starts.

For Intune, the whole setup (RA key, SCEP-only endpoint, webhooks, the step-intune bridge, the
revocation CronJob and its revoke-only provisioner, and the Intune profiles) is in
[intune.md](intune.md).

## Where this state lives

Provisioners and admins are rows in the step-ca database (PostgreSQL). They survive pod restarts
and upgrades. Back up the database as you would any production database; restoring it restores the
provisioners and admins. The CA keys are not in it: they stay in KMS.
