#!/usr/bin/env bash
# Tenant operator acceptance tests.
# Prereq: make argocd operator-image, and the repo pushed (team-d comes from tenants/team-d.yaml via Argo CD).
# shellcheck disable=SC2015  # ok() always succeeds, so "A && ok || bad" is a true if/else here
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok    $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL  $1"; [ -n "${2:-}" ] && echo "          $2"; }
wait_until() { local t="$1"; shift; local end=$((SECONDS+t)); while [ $SECONDS -lt $end ]; do "$@" >/dev/null 2>&1 && return 0; sleep 2; done; return 1; }
jp() { kubectl get "$@" 2>/dev/null; }
eq() { # description actual expected
  [ "$2" = "$3" ] && ok "$1 ($2)" || bad "$1" "got '$2', want '$3'"
}
can() { # want user group verb resource ns
  local got; got=$(kubectl auth can-i "$4" "$5" ${6:+-n "$6"} --as="$2" ${3:+--as-group="$3"} 2>/dev/null)
  eq "$2 can-i $4 $5 ${6:+in $6}" "$got" "$1"
}
tenant_ready() { [ "$(jp tenant "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" = True ]; }
ns_gone() { ! kubectl get ns "$1" >/dev/null 2>&1; }
cleanup() {
  kubectl delete tenant gt-tmp gt-retain gt-conflict --ignore-not-found --wait=false >/dev/null 2>&1
  kubectl delete ns team-t-tmp team-t-retain --ignore-not-found --wait=false >/dev/null 2>&1
  kubectl -n team-d-analytics delete pod nettest --ignore-not-found --wait=false >/dev/null 2>&1
}
trap cleanup EXIT
tenant_yaml() { # name team costCenter cpu mem members policy
cat <<YAML
apiVersion: platform.example.com/v1alpha1
kind: Tenant
metadata: {name: $1}
spec: {team: $2, costCenter: $3, quotaCPU: "$4", quotaMemory: $5, members: [$6], deletionPolicy: ${7:-Delete}}
YAML
}

echo "1. Operator and GitOps delivery"
kubectl -n tenant-operator wait --for=condition=Available deploy/tenant-operator --timeout=120s >/dev/null 2>&1 && ok "operator Deployment available" || bad "operator not available"
for a in platform-operator platform-tenants; do
  s=$(jp -n argocd app "$a" -o jsonpath='{.status.sync.status}/{.status.health.status}')
  eq "Argo CD app $a" "$s" "Synced/Healthy"
done
eq "operator runs non-root, read-only rootfs" \
  "$(jp -n tenant-operator deploy tenant-operator -o jsonpath='{.spec.template.spec.securityContext.runAsNonRoot}/{.spec.template.spec.containers[0].securityContext.readOnlyRootFilesystem}')" "true/true"

echo "2. team-d (declared in tenants/team-d.yaml) was fully provisioned"
wait_until 120 tenant_ready team-d && ok "Tenant team-d Ready=True" || bad "Tenant team-d not Ready" "$(jp tenant team-d -o jsonpath='{.status.conditions[0].message}')"
NS=team-d-analytics
eq "status.namespace" "$(jp tenant team-d -o jsonpath='{.status.namespace}')" "$NS"
eq "namespace label team" "$(jp ns $NS -o jsonpath='{.metadata.labels.team}')" d
eq "namespace label cost-center" "$(jp ns $NS -o jsonpath='{.metadata.labels.cost-center}')" analytics
eq "PSA enforce=restricted" "$(jp ns $NS -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')" restricted
eq "ResourceQuota requests.cpu" "$(jp quota team-quota -n $NS -o jsonpath='{.spec.hard.requests\.cpu}')" 2
eq "ResourceQuota limits.memory" "$(jp quota team-quota -n $NS -o jsonpath='{.spec.hard.limits\.memory}')" 4Gi
eq "LimitRange present" "$(jp limitrange team-defaults -n $NS -o jsonpath='{.metadata.name}')" team-defaults
eq "RoleBinding subject = member dave" "$(jp rolebinding tenant-developers -n $NS -o jsonpath='{.subjects[*].name}')" dave
eq "NetworkPolicies" "$(jp netpol -n $NS -o jsonpath='{range .items[*]}{.metadata.name}{" "}{end}' | tr ' ' '\n' | sort | tr '\n' ' ')" "allow-dns allow-same-namespace default-deny-all "
eq "Namespace owned by the Tenant (ownerReference)" "$(jp ns $NS -o jsonpath='{.metadata.ownerReferences[0].kind}')" Tenant

echo "3. RBAC produced by the operator"
can yes dave "" create deployments $NS
can yes dave "" update deployments $NS
can no  dave "" delete deployments $NS
can no  dave "" get secrets $NS
can no  dave "" get pods team-a-backend
can no  dave "" delete namespaces ""
can no  alice team-a get pods $NS
can no  alice team-a create tenants ""
can no  dave "" create tenants ""

echo "4. Existing guardrails apply to the new namespace"
out=$(cat <<'YAML' | kubectl create -n team-d-analytics --dry-run=server -f - 2>&1
apiVersion: v1
kind: Pod
metadata: {name: policy-probe}
spec:
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 1000, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: c
      image: docker.io/nginx
      securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
YAML
)
grep -q "require-approved-images\|not approved\|denied" <<<"$out" && ok "unapproved image rejected by Kyverno in $NS" || bad "unapproved image was not rejected" "$out"
cat <<'YAML' | kubectl apply -n team-d-analytics -f - >/dev/null 2>&1
apiVersion: v1
kind: Pod
metadata: {name: nettest}
spec:
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 100, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: c
      image: curlimages/curl:8.10.1
      command: [sleep, infinity]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
YAML
kubectl -n $NS wait --for=condition=Ready pod/nettest --timeout=90s >/dev/null 2>&1 && ok "hardened pod runs in $NS (quota/limitrange defaults satisfied)" || bad "test pod did not start" "$(kubectl -n $NS get events 2>&1 | tail -2)"
kubectl -n $NS exec nettest -- curl -s -o /dev/null -m 4 http://web.team-a-backend.svc.cluster.local:8080 >/dev/null 2>&1 && bad "team-d reached team-a (default-deny not working)" || ok "team-d -> team-a-backend denied"
kubectl -n $NS exec nettest -- curl -s -o /dev/null -m 4 http://example.com >/dev/null 2>&1 && bad "team-d reached the internet" || ok "team-d egress to internet denied"
kubectl -n $NS delete pod nettest --wait=false >/dev/null 2>&1

echo "5. Reconcile: spec update, drift repair, validation"
tenant_yaml gt-tmp t tmp 1 2Gi "dave, erin" | kubectl apply -f - >/dev/null
wait_until 90 tenant_ready gt-tmp && ok "new Tenant gt-tmp Ready" || bad "gt-tmp not Ready" "$(jp tenant gt-tmp -o jsonpath='{.status.conditions[0].message}')"
eq "gt-tmp namespace created" "$(jp ns team-t-tmp -o jsonpath='{.metadata.labels.team}')" t
eq "two members bound" "$(jp rolebinding tenant-developers -n team-t-tmp -o jsonpath='{.subjects[*].name}')" "dave erin"
tenant_yaml gt-tmp t tmp 3 6Gi "dave" | kubectl apply -f - >/dev/null
q() { [ "$(jp quota team-quota -n team-t-tmp -o jsonpath='{.spec.hard.requests\.cpu}/{.spec.hard.limits\.memory}')" = "3/6Gi" ]; }
wait_until 60 q && ok "spec update propagated to the quota (3 CPU / 6Gi)" || bad "quota not updated" "$(jp quota team-quota -n team-t-tmp -o jsonpath='{.spec.hard}')"
kubectl -n team-t-tmp delete netpol default-deny-all >/dev/null
np() { kubectl -n team-t-tmp get netpol default-deny-all >/dev/null 2>&1; }
wait_until 170 np && ok "deleted default-deny NetworkPolicy was restored (periodic drift repair)" || bad "drift not repaired within 170s"
out=$(tenant_yaml gt-bad t bad 2 lots dave | kubectl apply --dry-run=server -f - 2>&1)
grep -q "quotaMemory" <<<"$out" && ok "invalid quotaMemory rejected by CRD schema" || bad "invalid Tenant accepted" "$out"
out=$(tenant_yaml gt-bad t bad 2 1Gi "" | sed 's/members: \[\]/members: []/' | kubectl apply --dry-run=server -f - 2>&1)
grep -qi "members" <<<"$out" && ok "empty members rejected by CRD schema" || bad "empty members accepted" "$out"

echo "6. Safety: never adopt a namespace it does not own"
tenant_yaml gt-conflict a backend 1 1Gi alice | kubectl apply -f - >/dev/null
c() { [ "$(jp tenant gt-conflict -o jsonpath='{.status.conditions[0].reason}')" = NamespaceConflict ]; }
wait_until 60 c && ok "Tenant targeting team-a-backend gets Ready=False/NamespaceConflict" || bad "no conflict reported" "$(jp tenant gt-conflict -o jsonpath='{.status}')"
eq "team-a-backend not modified (no owner label)" "$(jp ns team-a-backend -o jsonpath='{.metadata.labels.platform\.example\.com/tenant}')" ""
kubectl delete tenant gt-conflict --wait=true --timeout=60s >/dev/null 2>&1
eq "deleting the conflicting Tenant leaves team-a-backend alone" "$(jp ns team-a-backend -o jsonpath='{.status.phase}')" Active

echo "7. Finalizer: cleanup on delete"
eq "finalizer present" "$(jp tenant gt-tmp -o jsonpath='{.metadata.finalizers[0]}')" "platform.example.com/tenant-cleanup"
kubectl delete tenant gt-tmp --wait=true --timeout=90s >/dev/null 2>&1
wait_until 120 ns_gone team-t-tmp && ok "deletionPolicy=Delete: namespace removed with the Tenant" || bad "namespace team-t-tmp still exists"
tenant_yaml gt-retain t retain 1 1Gi dave Retain | kubectl apply -f - >/dev/null
wait_until 90 tenant_ready gt-retain && ok "Tenant gt-retain Ready" || bad "gt-retain not Ready"
kubectl delete tenant gt-retain --wait=true --timeout=90s >/dev/null 2>&1
sleep 5
eq "deletionPolicy=Retain: namespace kept" "$(jp ns team-t-retain -o jsonpath='{.status.phase}')" Active
kubectl delete ns team-t-retain --wait=false >/dev/null 2>&1

echo "8. The operator's own privileges are limited"
SA=system:serviceaccount:tenant-operator:tenant-operator
can no  "$SA" "" get secrets ""
can no  "$SA" "" create pods team-d-analytics
can no  "$SA" "" delete deployments team-d-analytics
can no  "$SA" "" create clusterrolebindings ""
can yes "$SA" "" create networkpolicies team-d-analytics

echo; echo "passed=$PASS failed=$FAIL"
[ "$FAIL" -eq 0 ]
