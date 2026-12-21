#!/usr/bin/env bash
# Verifies network isolation by curling between team namespaces from the "client" pods.
# Prereq: make apps netpol (and Calico running).
set -uo pipefail
PASS=0; FAIL=0
# probe <want:allow|deny> <from-ns> <target-url>
probe() {
  local want="$1" ns="$2" url="$3" rc got
  kubectl exec -n "$ns" deploy/client -- curl -s -o /dev/null -m 4 "$url" >/dev/null 2>&1; rc=$?
  [ "$rc" -eq 0 ] && got=allow || got=deny
  if [ "$got" = "$want" ]; then PASS=$((PASS+1)); printf '  ok    %-5s %s -> %s\n' "$want" "$ns" "$url"
  else FAIL=$((FAIL+1)); printf '  FAIL  want=%s got=%s %s -> %s (curl rc=%s)\n' "$want" "$got" "$ns" "$url" "$rc"; fi
}
A=http://web.team-a-backend.svc.cluster.local:8080
B=http://web.team-b-frontend.svc.cluster.local:8080
C=http://web.team-c-data.svc.cluster.local:8080

echo "Same namespace (+ DNS)"
probe allow team-a-backend "$A"
probe allow team-b-frontend "$B"
probe allow team-c-data "$C"
echo "Allowed cross-namespace flow: frontend -> backend:8080"
probe allow team-b-frontend "$A"
echo "Everything else between namespaces is denied"
probe deny  team-a-backend  "$B"
probe deny  team-a-backend  "$C"
probe deny  team-b-frontend "$C"
probe deny  team-c-data     "$A"
probe deny  team-c-data     "$B"
echo "Egress to the internet is denied"
probe deny  team-a-backend  "http://example.com"

echo; echo "passed=$PASS failed=$FAIL"
[ "$FAIL" -eq 0 ]
