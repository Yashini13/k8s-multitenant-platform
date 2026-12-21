#!/usr/bin/env bash
# shellcheck disable=SC2001  # sed is used on purpose to indent multi-line output
# Admission policy tests (server-side dry-run, so nothing is created except the label test).
# Prereq: make kyverno policies
set -uo pipefail
PASS=0; FAIL=0

pod_yaml() { # image namespace privileged
cat <<YAML
apiVersion: v1
kind: Pod
metadata: {name: policy-test, namespace: $2}
spec:
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 1000, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: c
      image: $1
      securityContext: {allowPrivilegeEscalation: false, privileged: $3, capabilities: {drop: [ALL]}}
YAML
}
dep_yaml() { # image namespace
cat <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: policy-test, namespace: $2}
spec:
  replicas: 1
  selector: {matchLabels: {app: policy-test}}
  template:
    metadata: {labels: {app: policy-test}}
    spec:
      securityContext: {runAsNonRoot: true, runAsUser: 1000, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: c
          image: $1
          securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
YAML
}
# expect_denied <description> <regex that must appear in the error> [kubectl args...]  (manifest on stdin)
expect_denied() {
  local d="$1" re="$2" out rc; shift 2
  out=$(kubectl apply --dry-run=server "$@" -f - 2>&1); rc=$?
  if [ $rc -ne 0 ] && grep -Eqi "$re" <<<"$out"; then PASS=$((PASS+1)); echo "  ok    denied: $d"
  else FAIL=$((FAIL+1)); echo "  FAIL  expected denial: $d"; echo "$out" | sed 's/^/          /'; fi
}
expect_allowed() {
  local d="$1" out rc; shift
  out=$(kubectl apply --dry-run=server "$@" -f - 2>&1); rc=$?
  if [ $rc -eq 0 ]; then PASS=$((PASS+1)); echo "  ok    allowed: $d"
  else FAIL=$((FAIL+1)); echo "  FAIL  expected success: $d"; echo "$out" | sed 's/^/          /'; fi
}

OK_IMG=nginxinc/nginx-unprivileged:1.27-alpine
echo "Validating policies"
expect_allowed "approved image, unprivileged" < <(pod_yaml "$OK_IMG" team-a-backend false)
expect_denied  "unapproved image" "require-approved-images" < <(pod_yaml busybox:1.36 team-a-backend false)
expect_denied "latest tag" "disallow-latest-tag" < <(pod_yaml nginxinc/nginx-unprivileged:latest team-a-backend false)
expect_denied "no tag" "disallow-latest-tag" < <(pod_yaml nginxinc/nginx-unprivileged team-a-backend false)
expect_denied  "privileged container" "disallow-privileged|PodSecurity|privileged" < <(pod_yaml "$OK_IMG" team-a-backend true)
expect_denied  "unapproved image via Deployment" "require-approved-images" < <(dep_yaml busybox:1.36 team-a-backend)

if [ -f users/alice/alice.kubeconfig ]; then
  echo "As a real user (RBAC + admission together)"
  expect_denied "alice: unapproved image" "require-approved-images" --kubeconfig=users/alice/alice.kubeconfig < <(dep_yaml busybox:1.36 team-a-backend)
  expect_allowed "alice: approved image" --kubeconfig=users/alice/alice.kubeconfig < <(dep_yaml "$OK_IMG" team-a-backend)
fi

echo "Mutating policy (label injection)"
kubectl delete deploy label-test -n team-b-frontend --ignore-not-found >/dev/null 2>&1
kubectl create deployment label-test --image="$OK_IMG" -n team-b-frontend >/dev/null 2>&1
team=$(kubectl get deploy label-test -n team-b-frontend -o jsonpath='{.metadata.labels.team}' 2>/dev/null)
cc=$(kubectl get deploy label-test -n team-b-frontend -o jsonpath='{.spec.template.metadata.labels.cost-center}' 2>/dev/null)
mb=$(kubectl get deploy label-test -n team-b-frontend -o jsonpath='{.metadata.labels.app\.kubernetes\.io/managed-by}' 2>/dev/null)
if [ "$team" = b ] && [ "$cc" = frontend ] && [ "$mb" = platform ]; then PASS=$((PASS+1)); echo "  ok    labels injected: team=$team cost-center=$cc managed-by=$mb"
else FAIL=$((FAIL+1)); echo "  FAIL  labels not injected (team='$team' cost-center='$cc' managed-by='$mb')"; fi
kubectl delete deploy label-test -n team-b-frontend --ignore-not-found >/dev/null 2>&1

echo; echo "passed=$PASS failed=$FAIL"
[ "$FAIL" -eq 0 ]
