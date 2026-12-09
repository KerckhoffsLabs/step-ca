{{- define "step-ca.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "step-ca.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{- define "step-ca.selectorLabels" -}}
app.kubernetes.io/name: {{ include "step-ca.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{- define "step-ca.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
{{ include "step-ca.selectorLabels" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{- define "step-ca.serviceAccountName" -}}
{{- if .Values.serviceAccount.create }}
{{- default (include "step-ca.fullname" .) .Values.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.serviceAccount.name }}
{{- end }}
{{- end }}

{{- define "step-ca.certsConfigMap" -}}
{{- default (printf "%s-certs" (include "step-ca.fullname" .)) .Values.certificates.existingConfigMap }}
{{- end }}

{{/* PostgreSQL DSN without the password; step-ca's pgx driver reads PGPASSWORD from the environment. */}}
{{- define "step-ca.dataSource" -}}
{{- $db := .Values.db -}}
{{- $dsn := printf "postgresql://%s@%s:%d/?sslmode=%s" $db.user $db.host (int $db.port) $db.sslMode -}}
{{- if $db.sslRootCert.configMap -}}
{{- $dsn = printf "%s&sslrootcert=/etc/step-ca/db-ca/%s" $dsn $db.sslRootCert.key -}}
{{- end -}}
{{- $dsn -}}
{{- end }}

{{/* Fails when a certificate is missing and no existing ConfigMap provides them. */}}
{{- define "step-ca.validate" -}}
{{- if and .Values.bootstrapAdmin .Values.bootstrapAdmin.provisioner }}
{{- fail "bootstrapAdmin was replaced by provisioners: remote administration is off and provisioners come from the values (docs/administration.md#migrate-from-remote-administration)" }}
{{- end }}
{{- if not .Values.provisioners }}
{{- fail "provisioners is empty: step-ca needs at least one (docs/pki-setup.md#5-create-the-first-provisioner)" }}
{{- end }}
{{- /* Settings step-ca ignores in ca.json, or that would put a secret in this ConfigMap. */ -}}
{{- $names := list }}
{{- range .Values.provisioners }}
{{- if has .name $names }}
{{- fail (printf "provisioner names must be unique: %s" .name) }}
{{- end }}
{{- $names = append $names .name }}
{{- if and (eq .type "SCEP") .challenge }}
{{- fail (printf "provisioner %s: a static SCEP challenge is a secret, and ca.json is a ConfigMap; validate enrollments with a SCEPCHALLENGE webhook (docs/intune.md)" .name) }}
{{- end }}
{{- if eq .type "SCEP" }}
{{- $scep := . }}
{{- if hasKey $scep "decrypterKeyURI" }}
{{- fail (printf "provisioner %s: decrypterKeyURI isn't read from ca.json; the key is decrypterKey (docs/intune.md)" $scep.name) }}
{{- end }}
{{- range $field := list "decrypterKeyPEM" "decrypterKeyPassword" }}
{{- if hasKey $scep $field }}
{{- fail (printf "provisioner %s: %s is a secret, and ca.json is a ConfigMap; mount the RA key with scep.raKey and set decrypterKey to its softkms:path= (docs/intune.md)" $scep.name $field) }}
{{- end }}
{{- end }}
{{- $kinds := list }}
{{- range ((.options | default dict).webhooks | default list) }}
{{- $kinds = append $kinds .kind }}
{{- end }}
{{- if not (has "SCEPCHALLENGE" $kinds) }}
{{- fail (printf "provisioner %s: a SCEP provisioner needs a SCEPCHALLENGE webhook; without one and without a static challenge, step-ca accepts an empty challenge from anyone (docs/intune.md)" .name) }}
{{- end }}
{{- end }}
{{- $p := . }}
{{- range ((.options | default dict).webhooks | default list) }}
{{- $wh := . }}
{{- range $field := list "secret" "bearerToken" "basicAuth" }}
{{- if hasKey $wh $field }}
{{- fail (printf "provisioner %s, webhook %s: %s is not read from ca.json (step-ca signs with an empty key); the bridge authenticates step-ca by mutual TLS instead (docs/intune.md)" $p.name $wh.name $field) }}
{{- end }}
{{- end }}
{{- if .disableTLSClientAuth }}
{{- fail (printf "provisioner %s, webhook %s: disableTLSClientAuth stops step-ca from presenting its certificate, the only way the receiver can authenticate it (docs/intune.md)" $p.name .name) }}
{{- end }}
{{- end }}
{{- end }}
{{- if and .Values.crl.enabled (not .Values.scep.enabled) }}
{{- fail "crl.enabled needs scep.enabled: the CRL is published on the SCEP Service (docs/intune.md)" }}
{{- end }}
{{- if and .Values.crl.enabled (not (include "step-ca.crlURL" .)) }}
{{- fail "crl.idpURL is required with crl.enabled, unless ingress.host gives it (http://<host>/crl): the CRL's address, the same as in the SCEP certificate template (docs/intune.md)" }}
{{- end }}
{{- if and (has .Values.db.sslMode (list "verify-ca" "verify-full")) (not .Values.db.sslRootCert.configMap) (not .Values.db.sslRootCert.systemRoots) }}
{{- fail (printf "db.sslMode %s needs the CA that signed the database certificate: set db.sslRootCert.configMap (for RDS, the RDS CA bundle), or db.sslRootCert.systemRoots=true if it chains to a public CA" .Values.db.sslMode) }}
{{- end }}
{{- if and .Values.scep.enabled (not .Values.scep.raKey.secretsManager.secret) }}
{{- fail "scep.raKey.secretsManager.secret is required with scep.enabled: the Secrets Manager secret holding the SCEP RA key (docs/intune.md)" }}
{{- end }}
{{- if not .Values.certificates.existingConfigMap }}
{{- if not .Values.certificates.root }}
{{- fail "certificates.root is required (PEM of the root CA) unless certificates.existingConfigMap is set" }}
{{- end }}
{{- if not .Values.certificates.intermediate }}
{{- fail "certificates.intermediate is required (PEM of the intermediate CA) unless certificates.existingConfigMap is set" }}
{{- end }}
{{- end }}
{{- end }}

{{/*
The CA-wide policy: the policy value, plus a deny of every ca.dnsNames entry (names under dns, IP
addresses under ip), added to the user's own deny lists so no value can remove them. Without it, a
provisioner that lets the requester choose names could issue a certificate that passes for step-ca
(docs/architecture.md).
*/}}
{{- define "step-ca.policy" -}}
{{- $policy := deepCopy (.Values.policy | default dict) -}}
{{- $x509 := (hasKey $policy "x509") | ternary (index $policy "x509") dict | default dict -}}
{{- $deny := (hasKey $x509 "deny") | ternary (index $x509 "deny") dict | default dict -}}
{{- $dns := list -}}
{{- $ips := list -}}
{{- range .Values.ca.dnsNames -}}
{{- if or (regexMatch "^[0-9.]+$" .) (contains ":" .) -}}
{{- $ips = append $ips . -}}
{{- else -}}
{{- $dns = append $dns . -}}
{{- end -}}
{{- end -}}
{{- $_ := set $deny "dns" (concat ($deny.dns | default list) $dns | uniq) -}}
{{- if $ips -}}
{{- $_ := set $deny "ip" (concat ($deny.ip | default list) $ips | uniq) -}}
{{- end -}}
{{- $_ := set $x509 "deny" $deny -}}
{{- $_ := set $policy "x509" $x509 -}}
{{- toYaml $policy -}}
{{- end }}

{{- define "step-ca.caJson" -}}
{{- $config := dict
  "root" "/etc/step-ca/certs/root_ca.crt"
  "crt" "/etc/step-ca/certs/intermediate_ca.crt"
  "key" .Values.kms.intermediateKey
  "address" ":9000"
  "dnsNames" .Values.ca.dnsNames
  "logger" (dict "format" .Values.ca.logFormat)
  "kms" (dict "type" "awskms" "uri" (printf "awskms:region=%s" .Values.kms.region))
  "db" (dict "type" "postgresql" "dataSource" (include "step-ca.dataSource" .) "database" .Values.db.database)
  "authority" (dict "provisioners" .Values.provisioners "policy" (include "step-ca.policy" . | fromYaml))
-}}
{{- if .Values.scep.enabled }}
{{- $_ := set $config "insecureAddress" ":9080" }}
{{- end }}
{{- if .Values.crl.enabled }}
{{- $_ := set $config "crl" (dict "enabled" true "generateOnRevoke" true "cacheDuration" .Values.crl.cacheDuration "idpURL" (include "step-ca.crlURL" .)) }}
{{- end }}
{{- toPrettyJson $config }}
{{- end }}

{{/*
The CRL's address: crl.idpURL, else http://<ingress.host>/crl when the Ingress publishes it.
*/}}
{{- define "step-ca.crlURL" -}}
{{- if .Values.crl.idpURL }}
{{- .Values.crl.idpURL }}
{{- else if and .Values.ingress.enabled .Values.ingress.host }}
{{- printf "http://%s/crl" .Values.ingress.host }}
{{- end }}
{{- end }}
