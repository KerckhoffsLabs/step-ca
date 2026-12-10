# Apple devices: ACME with device attestation (macOS)

This guide lets managed Macs get a certificate from step-ca over ACME, with a key that never leaves
the Mac's Secure Enclave and an attestation from Apple that proves it. step-ca issues the
certificate only if Apple vouches that the key is hardware-bound and belongs to the Mac whose serial
number is in the request. It builds on a running CA ([production-aws.md](production-aws.md)) and its
provisioners file ([administration.md](administration.md#the-provisioners-file)).

It's the ACME counterpart of [intune.md](intune.md): no bridge, no RA key, no webhook. The
proof comes from Apple instead of from the MDM.

## How it works

```text
 managed Mac                              Apple                    step-ca (ACME provisioner "apple")
     │ 1. MDM installs the ACME payload     │                              │
     │ 2. key pair in the Secure Enclave    │                              │
     │ 3. new order: permanent-identifier = serial number ───────────────▶ │
     │ ◀──────────────────────────────── 4. device-attest-01 challenge, token
     │ 5. attest the key, nonce = SHA-256(token) ─▶ │                      │
     │ ◀── attestation certificate chain ────────── │                      │
     │ 6. attestation ───────────────────────────────────────────────────▶ │ 7. checks it (below)
     │ 8. CSR with the attested key ─────────────────────────────────────▶ │
     │ ◀──────────────────────────────────────────── 9. certificate, signed by the intermediate in KMS
```

At step 7, step-ca checks that:

- the attestation chains to the **Apple Enterprise Attestation Root CA**, which step-ca has built in;
- its nonce is the SHA-256 of this challenge's token, so it was made for this order and can't be
  replayed;
- the serial number or the UDID it attests equals the order's identifier, the payload's
  `ClientIdentifier`.

At step 8, it checks that the CSR's public key is the attested key, and that the CSR's common name,
if any, is the same identifier. The certificate then carries:

| Field | Value |
| --- | --- |
| Subject | `CN=<serial number>` (or empty, if the payload has no subject) |
| Subject alternative name | `permanentIdentifier` = the serial number |
| Key usage | Digital signature |
| Extended key usage | Client authentication |

The Mac talks to Apple's attestation servers itself; step-ca never does. step-ca doesn't need to
reach the Mac either: unlike HTTP-01 or TLS-ALPN-01, there's nothing to connect back to.

## What an attestation proves, and what it doesn't

It proves **which Mac** holds the key, and that the key can't be copied off it. It doesn't prove
the Mac is **yours**: Apple attests any Apple silicon Mac, and a profile with an ACME payload can be
installed by hand. Anyone who can reach the CA with a Mac can get a certificate naming that Mac's
own serial number (never another one).

So decide who may reach the ACME endpoint and what relying parties check:

- **Keep the CA internal** ([production-aws.md](production-aws.md#exposure-internal-or-internet-facing)):
  only Macs on the corporate network or VPN can enroll. That's the default.
- **Have the relying party check the serial number** against your inventory: the RADIUS server for
  802.1X, the VPN gateway, the service. The certificate's common name is the serial number.
- **Or check it at the CA** with an `AUTHORIZING` webhook on the provisioner: step-ca sends it the
  certificate it's about to sign, with `attestationData.permanentIdentifier` set to the serial
  number, and signs only if the webhook allows it. This repository doesn't ship such a service; as
  with the Intune bridge, the chart refuses webhook secrets, so it must authenticate step-ca by its
  client certificate ([intune.md](intune.md#6-install-the-bridge)).

## Before you start

- step-ca running as in [production-aws.md](production-aws.md), your `step` CLI connected to it, and
  its provisioners file ([administration.md](administration.md)).
- The Macs can reach the CA's own name (`ca.dnsNames`, e.g. `ca.internal.example.com`) on port 443.
  ACME is served by the main `step-ca` Service only: the SCEP-only endpoint of
  [intune.md](intune.md) answers `/scep` and `/crl`, never `/acme`. For Macs outside the corporate
  network, see [Exposure](production-aws.md#exposure-internal-or-internet-facing).
- The Macs can reach Apple's servers, for the attestation.
- The Macs:
  - **Apple silicon**. Intel Macs with a T2 chip ignore `Attest`, and older ones refuse it: neither
    can enroll with this provisioner.
  - **macOS 14 (Sonoma) or later**, for managed device attestation.
  - **Enrolled in your MDM as devices**, by Automated Device Enrollment or device enrollment. With
    User Enrollment, Apple leaves the serial number and the UDID out of the attestation, and step-ca
    refuses it (`permanent identifier does not match`).
- An MDM that can deploy a custom configuration profile and put the device's serial number in it
  (Intune: `{{serialnumber}}`; Jamf Pro: `$SERIALNUMBER`).

The CA's key types don't matter here: macOS accepts RSA and ECDSA CAs.

## 1. Add the ACME provisioner

Add a provisioner of its own for Macs, which accepts **only** `device-attest-01` and **only** Apple's
format:

```bash
cd $PKI
jq '.provisioners += [{
      type: "ACME", name: "apple",
      challenges: ["device-attest-01"],
      attestationFormats: ["apple"],
      claims: {defaultTLSCertDuration: "2160h", maxTLSCertDuration: "2160h"}
    }]' provisioners.json > provisioners.new && mv provisioners.new provisioners.json
```

Why each setting:

- **`challenges: ["device-attest-01"]`.** An ACME provisioner without `challenges` accepts HTTP-01,
  DNS-01 and TLS-ALPN-01, and *not* `device-attest-01`. Listing only `device-attest-01` also means
  this provisioner can't issue certificates for DNS names or IP addresses: a `dns` or `ip` order gets
  no usable challenge.
- **`attestationFormats: ["apple"]`.** Without it, step-ca also accepts the `step` (YubiKey) and
  `tpm` formats.
- **No `attestationRoots`.** Without it, step-ca uses the Apple Enterprise Attestation Root CA it has
  built in. Setting it *replaces* that root: only set it to Apple's root
  ([apple.com/certificateauthority/private](https://www.apple.com/certificateauthority/private/)),
  as a base64-encoded PEM bundle, if you want it pinned in your values.
- **`claims`.** The payload can't ask for a lifetime, so every certificate gets the provisioner's
  default, which is 24 hours unless set. See [Renewal](#renewal) to choose yours; 90 days here.
- **No `requireEAB`.** External account binding keys are created through the admin API, which is off
  ([administration.md](administration.md)): a provisioner requiring them would take no account.

Have the change reviewed, then apply it as in
[administration.md](administration.md#the-provisioners-file):

```bash
helm upgrade step-ca $REPO/helm/step-ca -n $NAMESPACE --reset-then-reuse-values \
  -f $REPO/helm/step-ca/env/production/values.yaml -f provisioners.json
kubectl -n $NAMESPACE rollout status deployment/step-ca
step ca provisioner list | jq '.[] | select(.name == "apple")'
```

Check the directory answers:

```bash
curl -s --cacert root_ca.crt https://ca.internal.example.com/acme/apple/directory | jq .
```

## 2. The configuration profile

One `.mobileconfig` with two payloads: the root, so the Mac trusts step-ca's TLS certificate before
it connects, and the ACME payload. Keeping both in one profile avoids an ACME attempt before the
root is installed.

Export the root as base64 DER for the profile:

```bash
step certificate format root_ca.crt | base64 -w0
```

`acme-attestation.mobileconfig`, with:

- `ROOT_DER_BASE64`: the output above;
- `DirectoryURL`: `https://<CA name>/acme/<provisioner name>/directory`;
- `{{serialnumber}}`: your MDM's serial number variable (here Intune's), twice;
- each `PayloadUUID`: a fresh UUID (`uuidgen`), each different.

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>PayloadDisplayName</key>
  <string>Device certificate (ACME)</string>
  <key>PayloadIdentifier</key>
  <string>com.example.pki.acme</string>
  <key>PayloadScope</key>
  <string>System</string>
  <key>PayloadType</key>
  <string>Configuration</string>
  <key>PayloadUUID</key>
  <string>00000000-0000-0000-0000-000000000001</string>
  <key>PayloadVersion</key>
  <integer>1</integer>
  <key>PayloadContent</key>
  <array>
    <dict>
      <key>PayloadType</key>
      <string>com.apple.security.root</string>
      <key>PayloadIdentifier</key>
      <string>com.example.pki.acme.root</string>
      <key>PayloadUUID</key>
      <string>00000000-0000-0000-0000-000000000002</string>
      <key>PayloadVersion</key>
      <integer>1</integer>
      <key>PayloadDisplayName</key>
      <string>PKI root</string>
      <key>PayloadContent</key>
      <data>ROOT_DER_BASE64</data>
    </dict>
    <dict>
      <key>PayloadType</key>
      <string>com.apple.security.acme</string>
      <key>PayloadIdentifier</key>
      <string>com.example.pki.acme.identity</string>
      <key>PayloadUUID</key>
      <string>00000000-0000-0000-0000-000000000003</string>
      <key>PayloadVersion</key>
      <integer>1</integer>
      <key>PayloadDisplayName</key>
      <string>Device identity</string>
      <key>DirectoryURL</key>
      <string>https://ca.internal.example.com/acme/apple/directory</string>
      <key>ClientIdentifier</key>
      <string>{{serialnumber}}</string>
      <key>KeyType</key>
      <string>ECSECPrimeRandom</string>
      <key>KeySize</key>
      <integer>384</integer>
      <key>HardwareBound</key>
      <true/>
      <key>Attest</key>
      <true/>
      <key>Subject</key>
      <array>
        <array>
          <array>
            <string>CN</string>
            <string>{{serialnumber}}</string>
          </array>
        </array>
      </array>
    </dict>
  </array>
</dict>
</plist>
```

What step-ca requires of it:

- **`ClientIdentifier` is the serial number** (or the UDID). Any other value, or a variable your MDM
  didn't replace, fails the challenge.
- **The subject's `CN` is the same value**, or there's no `Subject` at all. Another common name is
  refused (`CSR Subject Common Name does not match identifiers exactly`), and so is any other
  subject attribute: step-ca keeps only the common name. A serial number is a valid DNS name, as the
  CA-wide policy requires ([administration.md](administration.md#reserve-the-cas-names)).
- **No `SubjectAltName`, `UsageFlags` or `ExtendedKeyUsage`**: step-ca ignores them for an attested
  order and sets the fields of the table [above](#how-it-works). For other fields (an EKU or a SAN
  your RADIUS server needs), give the provisioner an X.509 template, `options.x509.template`.
- **`KeyType` `ECSECPrimeRandom`, `KeySize` 256 or 384, `HardwareBound` true**: the Secure Enclave
  holds only P-256 and P-384 keys.

`PayloadScope` `System` installs the identity in the System keychain, for the whole Mac. Network
payloads use it by the ACME payload's `PayloadUUID` (for example `PayloadCertificateUUID` of a Wi-Fi
or VPN payload); add those payloads to the same profile, so the reference resolves. A hardware-bound
key can't be exported, backed up or moved to another Mac, and erasing the Mac removes it.

## 3. Deploy it

### Intune

In the Intune admin center, **Devices → macOS → Configuration → Create → New policy**, profile type
**Templates → Custom**:

| Field | Value |
| --- | --- |
| Custom configuration profile name | e.g. `PKI device certificate` |
| Deployment channel | **Device channel** |
| Configuration profile file | `acme-attestation.mobileconfig` |

Assign it to a group of devices. Intune replaces `{{serialnumber}}` in each device's copy.

### Other MDMs

Upload the same profile as a custom profile, at device (computer) level, with your MDM's serial
number variable in place of `{{serialnumber}}` (Jamf Pro: `$SERIALNUMBER`). An MDM with a built-in
ACME payload works too, with the settings of [step 2](#2-the-configuration-profile).

## 4. Verify

On a targeted Mac, once the profile is installed (**System Settings → General → Device
Management**):

```bash
sudo security find-identity -v /Library/Keychains/System.keychain   # an identity named after the serial number
system_profiler SPHardwareDataType | grep 'Serial Number'
```

On the cluster, the order and its challenge:

```bash
kubectl -n $NAMESPACE logs deployment/step-ca | grep '/acme/apple/'
```

To read the certificate itself, export it from **Keychain Access → System → My Certificates**, then
`step certificate inspect` it: the issuer is your intermediate, the subject the serial number.

## Renewal

Apple documents no automatic renewal of an ACME identity: the Mac gets a new certificate, with a
new key, when the profile is installed again. Choose the provisioner's lifetime (`claims`, step 1)
accordingly: long enough that the MDM installs the profile again before it ends (in Intune, by
editing the profile, which redeploys it), short enough that a lost Mac's certificate doesn't stay
valid for long if nobody revokes it. Check what your MDM does; some reinstall ACME profiles before
the certificate expires.

## Revoking a certificate

Unlike the Intune SCEP setup, nothing revokes these certificates when a device is retired: Intune's
revocation queue only covers the certificates of its own SCEP and PKCS profiles. Revoke by serial
number of the certificate, as for any other certificate, with a provisioner that can
([administration.md](administration.md)), for example `ops`:

```bash
step ca revoke <certificate serial> --provisioner ops --reason "device retired"
```

## Troubleshooting

The Mac shows only that the profile failed. step-ca's logs, and the error of the order it returned
to the Mac, say why:

| step-ca's error | Cause |
| --- | --- |
| `attestation format "apple" is not enabled` | `attestationFormats` doesn't list `apple`. |
| `attObj must not be empty`, `x5c not present` | The Mac sent no attestation: `Attest` is false, or it can't attest (Intel, macOS before 14). |
| `permanent identifier does not match` | `ClientIdentifier` isn't the serial number or the UDID: an MDM variable not replaced, or a User Enrollment. |
| `x5c is not valid` | `attestationRoots` is set to something other than Apple's root, or the attestation has expired. |
| `challenge token does not match` | The attestation wasn't made for this challenge. |
| `CSR Subject Common Name does not match identifiers exactly` | The payload's subject `CN` isn't the `ClientIdentifier`. |
| `csr does not match the attested key` | The CSR's key isn't the attested one. |
| A policy error about the common name | A common name that isn't a valid DNS name ([administration.md](administration.md#reserve-the-cas-names)). |
| TLS error on the Mac, nothing in step-ca's logs | The Mac doesn't trust the root (it's missing from the profile), or can't reach the CA's name. |
