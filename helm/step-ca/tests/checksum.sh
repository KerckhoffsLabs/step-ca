#!/usr/bin/env bash
# Checks that changing a ca.json value changes the pod's checksum/config annotation,
# so `helm upgrade` rolls the pod. helm-unittest cannot compare two renders, hence this script.
set -euo pipefail
chart="$(cd "$(dirname "$0")/.." && pwd)"
sum() { helm template t "$chart" -f "$chart/tests/values/minimal.yaml" "$@" -s templates/deployment.yaml | grep 'checksum/config' ; }
a="$(sum)"
b="$(sum --set 'ca.dnsNames={ca.example.test,other.example.test}')"
c="$(sum)"
d="$(sum --set-json 'provisioners=[{"type":"JWK","name":"ops","key":{"kid":"k"},"encryptedKey":"e"},{"type":"ACME","name":"acme"}]')"
[[ "$a" == "$c" ]] || { echo "FAIL: checksum is not stable across identical renders"; exit 1; }
[[ "$a" != "$b" ]] || { echo "FAIL: checksum did not change when ca.dnsNames changed"; exit 1; }
[[ "$a" != "$d" ]] || { echo "FAIL: checksum did not change when provisioners changed"; exit 1; }
echo "PASS: checksum stable and changes with ca.json"
