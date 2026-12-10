{{- define "step-ocsp.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "step-ocsp.fullname" -}}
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

{{- define "step-ocsp.selectorLabels" -}}
app.kubernetes.io/name: {{ include "step-ocsp.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{- define "step-ocsp.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
{{ include "step-ocsp.selectorLabels" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/* step-ocsp's config.yaml: every key of its schema. No secret: the database password comes from
the environment (STEP_OCSP_DB_PASSWORD). */}}
{{- define "step-ocsp.config" -}}
{{- $db := .Values.db -}}
{{- $database := dict
  "host" $db.host
  "port" (int $db.port)
  "name" $db.database
  "user" $db.user
  "sslmode" $db.sslMode
  "max_conns" (int $db.maxConns)
  "query_timeout" $db.queryTimeout
-}}
{{- if $db.sslRootCert.configMap }}
{{- $_ := set $database "sslrootcert" (printf "/etc/step-ocsp/db-ca/%s" $db.sslRootCert.key) -}}
{{- end }}
{{- $config := dict
  "server" (dict "listen" ":8080" "health_listen" ":8081" "shutdown_delay" .Values.shutdownDelay)
  "database" $database
  "signer" (dict "kms" .Values.kms.uri "key" .Values.kms.key)
  "certificates" (dict "responder" "/etc/step-ocsp/responder.crt" "issuer" "/etc/step-ocsp/intermediate.crt")
  "response" (dict "validity" .Values.response.validity)
  "logging" (dict "output" "stdout" "format" .Values.logging.format "level" .Values.logging.level)
-}}
{{- toYaml $config | trimSuffix "\n" }}
{{- end }}

{{/* Fails with a clear message when a required value is missing or values contradict. */}}
{{- define "step-ocsp.validate" -}}
{{- if not .Values.image.tag }}
{{- fail "image.tag is required: a tag published by this repository's CD workflow" }}
{{- end }}
{{- if not .Values.db.host }}
{{- fail "db.host is required: the host name of step-ca's PostgreSQL database (step-ca's db.host)" }}
{{- end }}
{{- if not .Values.db.existingSecret }}
{{- fail "db.existingSecret is required: the Secret with the stepocsp role's password (docs/ocsp.md)" }}
{{- end }}
{{- if and (has .Values.db.sslMode (list "verify-ca" "verify-full")) (not .Values.db.sslRootCert.configMap) (not .Values.db.sslRootCert.systemRoots) }}
{{- fail (printf "db.sslMode %s needs the CA that signed the database certificate: set db.sslRootCert.configMap (for RDS, the RDS CA bundle), or db.sslRootCert.systemRoots=true if it chains to a public CA" .Values.db.sslMode) }}
{{- end }}
{{- if not .Values.kms.uri }}
{{- fail "kms.uri is required: the KMS, e.g. awskms:region=eu-west-1" }}
{{- end }}
{{- if not .Values.kms.key }}
{{- fail "kms.key is required: the OCSP responder's key, Terraform's output ocsp_key_uri" }}
{{- end }}
{{- if not .Values.certificates.responder }}
{{- fail "certificates.responder is required: PEM of the OCSP responder's certificate, e.g. --set-file certificates.responder=responder.crt (docs/ocsp.md)" }}
{{- end }}
{{- if not .Values.certificates.issuer }}
{{- fail "certificates.issuer is required: PEM of the intermediate CA, e.g. --set-file certificates.issuer=intermediate_ca.crt" }}
{{- end }}
{{- /* step-ocsp drains for up to 10s after shutdownDelay; the kubelet must not kill it before. */ -}}
{{- $delay := .Values.shutdownDelay | trimSuffix "s" | int }}
{{- $grace := int .Values.terminationGracePeriodSeconds }}
{{- if gt (add $delay 10) $grace }}
{{- fail (printf "shutdownDelay (%s) plus step-ocsp's 10s drain must fit in terminationGracePeriodSeconds (%d): raise terminationGracePeriodSeconds to %d or more, or the pods are killed mid-drain" .Values.shutdownDelay $grace (add $delay 10)) }}
{{- end }}
{{- if .Values.ingress.enabled }}
{{- if not .Values.ingress.host }}
{{- fail "ingress.host is required with ingress.enabled: the PKI's public hostname, step-ca's ingress.host (docs/ocsp.md)" }}
{{- end }}
{{- if not .Values.ingress.groupName }}
{{- fail "ingress.groupName is required with ingress.enabled: the load balancer group of step-ca's Ingress, step-ca's full name, e.g. step-ca (docs/ocsp.md)" }}
{{- end }}
{{- if hasKey .Values.ingress.annotations "alb.ingress.kubernetes.io/ssl-redirect" }}
{{- fail "ingress.annotations: leave out alb.ingress.kubernetes.io/ssl-redirect, which would redirect the plain-HTTP port of OCSP (and step-ca's CRL) to HTTPS" }}
{{- end }}
{{- if and (eq .Values.ingress.targetType "instance") (or (ne .Values.service.type "NodePort") (not .Values.service.healthNodePort)) }}
{{- fail "ingress.targetType instance needs service.type NodePort and service.healthNodePort, the NodePort the load balancer health-checks" }}
{{- end }}
{{- end }}
{{- end }}
