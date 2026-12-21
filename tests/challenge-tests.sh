#!/usr/bin/env bash
# Phase 9: one test per "additional challenge" of the brief, using REAL requests (alice's own kubeconfig,
# server-side dry-runs, real traffic), not just policy inspection.
# Prereq: make users apps netpol kyverno policies.
# shellcheck disable=SC2015  # ok() always succeeds, so "A && ok || bad" is a true if/else here
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  PASS  %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf '  FAIL  %s\n' "$1"; [ -n "${2:-}" ] && echo "          $2"; }
ALICE=(kubectl --kubeconfig users/alice/alice.kubeconfig)
CAROL=(kubectl --kubeconfig users/carol/carol.kubeconfig)
cleanup() { kubectl -n team-a-backend delete deploy challenge-labels --ignore-not-found >/dev/null 2>&1; }
trap cleanup EXIT

dep() { cat <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: $1, namespace: team-a-backend}
spec:
  replicas: 0
  selector: {matchLabels: {app: $1}}
  template:
    metadata: {labels: {app: $1}}
    spec:
      securityContext: {runAsNonRoot: true, runAsUser: 1000, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: c
          image: nginxinc/nginx-unprivileged:1.27-alpine
          securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
YAML
}
pod() { cat <<YAML
apiVersion: v1
kind: Pod
metadata: {name: challenge, namespace: team-a-backend}
spec:
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 1000, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: c
      image: $1
      securityContext: {allowPrivilegeEscalation: false, privileged: $2, capabilities: {drop: [ALL]}}
YAML
}

echo "C1  Backend can create/update deployments (as alice, real requests)"
dep challenge-labels | "${ALICE[@]}" create --dry-run=server -f - >/dev/null 2>&1 && ok "alice: create deployment in team-a-backend accepted" || bad "alice cannot create"
dep challenge-labels | kubectl create -f - >/dev/null 2>&1   # admin creates it so alice can update it
"${ALICE[@]}" -n team-a-backend patch deploy/challenge-labels -p '{"metadata":{"annotations":{"challenge":"updated"}}}' >/dev/null 2>&1 && ok "alice: update (patch) deployment accepted" || bad "alice cannot update"
[ "$(kubectl auth can-i create deployments -n team-a-backend --as=alice --as-group=team-a)" = yes ] && ok "auth can-i create deployments --as=alice -n team-a-backend -> yes" || bad "can-i create != yes"

echo "C2  Backend can't delete namespaces"
[ "$(kubectl auth can-i delete namespaces --as=alice --as-group=team-a)" = no ] && ok "auth can-i delete namespaces --as=alice -> no" || bad "alice can delete namespaces"
out=$("${ALICE[@]}" delete namespace team-a-backend --dry-run=server 2>&1); grep -qi forbidden <<<"$out" && ok "real delete of team-a-backend is Forbidden" || bad "delete namespace not forbidden" "$out"

echo "C3  Data can't touch frontend"
[ "$(kubectl auth can-i get pods -n team-b-frontend --as=carol --as-group=team-c)" = no ] && ok "auth can-i get pods --as=carol -n team-b-frontend -> no" || bad "carol can get pods in team-b"
out=$("${CAROL[@]}" -n team-b-frontend get pods 2>&1); grep -qi forbidden <<<"$out" && ok "carol: kubectl get pods -n team-b-frontend is Forbidden" || bad "carol not forbidden" "$out"

echo "C4  Only approved images"
out=$(pod docker.io/nginx false | kubectl create --dry-run=server -f - 2>&1); grep -q "require-approved-images" <<<"$out" && ok "docker.io/nginx rejected by require-approved-images" || bad "unapproved image accepted" "$out"
out=$(pod nginxinc/nginx-unprivileged:1.27-alpine false | kubectl create --dry-run=server -f - 2>&1); grep -q "created" <<<"$out" && ok "approved image (nginxinc/nginx-unprivileged:1.27-alpine) accepted" || bad "approved image rejected" "$out"

echo "C5  No privileged containers"
out=$(pod nginxinc/nginx-unprivileged:1.27-alpine true | kubectl create --dry-run=server -f - 2>&1); grep -qi "privileged" <<<"$out" && ok "privileged pod rejected" || bad "privileged pod accepted" "$out"

echo "C6  Namespace isolation (real traffic, expect timeout)"
kubectl -n team-c-data exec deploy/client -- curl -s -o /dev/null -m 5 http://web.team-a-backend.svc.cluster.local:8080 >/dev/null 2>&1; rc=$?
[ "$rc" = 28 ] && ok "team-c -> team-a:8080 timed out (curl exit 28)" || bad "team-c reached team-a or failed differently (curl exit $rc)"
kubectl -n team-b-frontend exec deploy/client -- curl -s -o /dev/null -m 5 http://web.team-a-backend.svc.cluster.local:8080 >/dev/null 2>&1 && ok "control: team-b -> team-a:8080 allowed (the one permitted flow)" || bad "permitted flow blocked"

echo "C7  Auto labels"
l=$(kubectl -n team-a-backend get deploy challenge-labels -o jsonpath='{.metadata.labels.team}/{.metadata.labels.cost-center}/{.metadata.labels.app\.kubernetes\.io/managed-by}' 2>/dev/null)
[ "$l" = "a/backend/platform" ] && ok "Deployment created without labels got team=a cost-center=backend managed-by=platform" || bad "labels not injected" "$l"
l=$(kubectl -n team-a-backend get deploy challenge-labels -o jsonpath='{.spec.template.metadata.labels.team}' 2>/dev/null)
[ "$l" = a ] && ok "pod template labelled too (team=a)" || bad "pod template not labelled" "$l"

echo; echo "passed=$PASS failed=$FAIL"
[ "$FAIL" -eq 0 ]
