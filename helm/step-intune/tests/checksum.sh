#!/usr/bin/env bash
# Checks that changing a config.yaml value changes the pod's checksum/config annotation,
# so `helm upgrade` rolls the pods. helm-unittest cannot compare two renders, hence this script.
set -euo pipefail
chart="$(cd "$(dirname "$0")/.." && pwd)"
sum() { helm template t "$chart" -f "$chart/tests/values/minimal.yaml" "$@" -s templates/deployment.yaml | grep 'checksum/config' ; }
a="$(sum)"
b="$(sum --set intune.graphUrl=https://graph.microsoft.us/)"
c="$(sum)"
[[ "$a" == "$c" ]] || { echo "FAIL: checksum is not stable across identical renders"; exit 1; }
[[ "$a" != "$b" ]] || { echo "FAIL: checksum did not change when intune.graphUrl changed"; exit 1; }
# The revoke command's settings live in their own ConfigMap: changing them doesn't restart the bridge.
r=(--set revoke.enabled=true --set revoke.issuerName=X --set revoke.stepca.url=https://step-ca.pki.svc
  --set revoke.stepca.caConfigMap=step-ca-certs --set revoke.existingSecret=step-intune-revoke)
d="$(sum "${r[@]}")"
e="$(sum "${r[@]}" --set revoke.maxRequests=500)"
[[ "$a" == "$d" && "$d" == "$e" ]] || { echo "FAIL: the revoke settings changed the bridge's checksum"; exit 1; }
echo "PASS: checksum stable, changes with config.yaml, and not with the revoke settings"
