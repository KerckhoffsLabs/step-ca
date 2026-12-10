#!/usr/bin/env bash
# Checks that changing config.yaml or a certificate changes the pod's checksum/config annotation,
# so `helm upgrade` rolls the pods. helm-unittest cannot compare two renders, hence this script.
set -euo pipefail
chart="$(cd "$(dirname "$0")/.." && pwd)"
sum() { helm template t "$chart" -f "$chart/tests/values/minimal.yaml" "$@" -s templates/deployment.yaml | grep 'checksum/config' ; }
a="$(sum)"
b="$(sum --set response.validity=30m)"
c="$(sum)"
d="$(sum --set-string 'certificates.responder=-----BEGIN CERTIFICATE-----\nRENEWED\n-----END CERTIFICATE-----')"
[[ "$a" == "$c" ]] || { echo "FAIL: checksum is not stable across identical renders"; exit 1; }
[[ "$a" != "$b" ]] || { echo "FAIL: checksum did not change when response.validity changed"; exit 1; }
[[ "$a" != "$d" ]] || { echo "FAIL: checksum did not change when the responder certificate changed"; exit 1; }
echo "PASS: checksum stable, changes with config.yaml and with the responder certificate"
