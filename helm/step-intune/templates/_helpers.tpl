{{- define "step-intune.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "step-intune.fullname" -}}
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

{{- define "step-intune.selectorLabels" -}}
app.kubernetes.io/name: {{ include "step-intune.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{- define "step-intune.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
{{ include "step-intune.selectorLabels" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/* The intune section, shared by the bridge's and the revoke command's configs. */}}
{{- define "step-intune.intuneConfig" -}}
{{- $intune := dict "tenant_id" .Values.intune.tenantId "client_id" .Values.intune.clientId "caller_info" .Values.intune.callerInfo -}}
{{- /* Endpoints are written only when set; step-intune defaults the others to the commercial cloud. */ -}}
{{- range $valueName, $configKey := dict "authorityHost" "authority_host" "graphUrl" "graph_url" "resourceUrl" "resource_url" "appId" "app_id" -}}
{{- with index $.Values.intune $valueName }}
{{- $_ := set $intune $configKey . -}}
{{- end }}
{{- end -}}
{{- toYaml $intune }}
{{- end }}

{{- define "step-intune.loggingConfig" -}}
{{- toYaml (dict "output" "stdout" "format" .Values.logging.format "level" .Values.logging.level) }}
{{- end }}

{{/* The bridge's config.yaml. No secrets: they come from the environment. */}}
{{- define "step-intune.config" -}}
{{- $intune := include "step-intune.intuneConfig" . | fromYaml -}}
{{- $tls := dict "enabled" true "cert" "/etc/step-intune/tls/tls.crt" "key" "/etc/step-intune/tls/tls.key" -}}
{{- if .Values.clientAuth.caConfigMap }}
{{- $_ := set $tls "client_ca" "/etc/step-intune/client-ca/ca.crt" -}}
{{- $_ := set $tls "client_dns_names" .Values.clientAuth.dnsNames -}}
{{- end }}
{{- $config := dict
  "server" (dict "listen" ":8443" "tls" $tls)
  "logging" (include "step-intune.loggingConfig" . | fromYaml)
  "intune" $intune
-}}
{{- if .Values.webhook.allowUnsigned }}
{{- $_ := set $config "webhook" (dict "allow_unsigned" true) -}}
{{- end }}
{{- toYaml $config | trimSuffix "\n" }}
{{- end }}

{{/* The revoke command's revoke.yaml. No secrets: the Entra client secret comes from the
environment, the provisioner's key and password from mounted files. */}}
{{- define "step-intune.revokeConfig" -}}
{{- $r := .Values.revoke -}}
{{- $stepca := dict
  "url" $r.stepca.url
  "root" "/etc/step-intune/stepca/ca.crt"
  "provisioner" $r.stepca.provisioner
  "key_file" "/etc/step-intune/revoke-key/key"
  "password_file" "/etc/step-intune/revoke-key/password"
-}}
{{- $config := dict
  "intune" (include "step-intune.intuneConfig" . | fromYaml)
  "logging" (include "step-intune.loggingConfig" . | fromYaml)
  "revoke" (dict "issuer_name" $r.issuerName "max_requests" (int $r.maxRequests) "stepca" $stepca)
-}}
{{- toYaml $config | trimSuffix "\n" }}
{{- end }}

{{/* Fails with a clear message when a required value is missing. */}}
{{- define "step-intune.validate" -}}
{{- if not .Values.image.tag }}
{{- fail "image.tag is required: a tag published by this repository's CD workflow" }}
{{- end }}
{{- if not .Values.intune.tenantId }}
{{- fail "intune.tenantId is required: the Entra ID tenant (directory) ID" }}
{{- end }}
{{- if not .Values.intune.clientId }}
{{- fail "intune.clientId is required: the application (client) ID of the Entra app registration" }}
{{- end }}
{{- if not .Values.secrets.existingSecret }}
{{- fail "secrets.existingSecret is required: the Secret with the Intune client secret and, unless webhook.allowUnsigned, the two webhook secrets (docs/intune.md)" }}
{{- end }}
{{- if not .Values.tls.existingSecret }}
{{- fail "tls.existingSecret is required: the kubernetes.io/tls Secret with the bridge's certificate (docs/intune.md)" }}
{{- end }}
{{- if and .Values.clientAuth.caConfigMap (not .Values.clientAuth.dnsNames) }}
{{- fail "clientAuth.dnsNames is required with clientAuth.caConfigMap: one of step-ca's ca.dnsNames; the CA alone also admits the devices' certificates" }}
{{- end }}
{{- if .Values.revoke.enabled }}
{{- if not .Values.revoke.issuerName }}
{{- fail "revoke.issuerName is required with revoke.enabled: the issuing CA's common name, e.g. \"<CA name> Intermediate CA\" (docs/intune.md)" }}
{{- end }}
{{- if not .Values.revoke.stepca.url }}
{{- fail "revoke.stepca.url is required with revoke.enabled: step-ca's https URL, on one of its ca.dnsNames (docs/intune.md)" }}
{{- end }}
{{- if not .Values.revoke.stepca.caConfigMap }}
{{- fail "revoke.stepca.caConfigMap is required with revoke.enabled: the ConfigMap with step-ca's root certificate, e.g. step-ca-certs" }}
{{- end }}
{{- if not .Values.revoke.existingSecret }}
{{- fail "revoke.existingSecret is required with revoke.enabled: the Secret with the intune-revoke provisioner's encrypted key and password (docs/intune.md)" }}
{{- end }}
{{- end }}
{{- if and .Values.webhook.allowUnsigned (not (and .Values.clientAuth.caConfigMap .Values.clientAuth.dnsNames)) }}
{{- fail "webhook.allowUnsigned needs clientAuth (caConfigMap and dnsNames): without it /validate and /notify accept anyone (see webhook.allowUnsigned in the chart's values.yaml)" }}
{{- end }}
{{- if and .Values.clientAuth.dnsNames (not .Values.clientAuth.caConfigMap) }}
{{- fail "clientAuth.caConfigMap is required with clientAuth.dnsNames: the ConfigMap with step-ca's root certificate" }}
{{- end }}
{{- end }}
