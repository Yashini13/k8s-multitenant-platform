#!/usr/bin/env bash
# GitOps acceptance tests. Prereq: make argocd (and everything pushed to GitHub: Argo CD only sees Git).
# Talks to the Argo CD API through a port-forward with TLS verification ON (self-signed cert trusted via --cacert).
# SKIP_REGRESSION=1 skips the final re-run of make test / test-netpol / test-policy.
# shellcheck disable=SC2015  # ok() always succeeds, so "A && ok || bad" is a true if/else here
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
# shellcheck source=/dev/null
source scripts/argocd-lib.sh
REPO=https://github.com/Yashini13/k8s-multitenant-platform.git
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  ok    $1"; }
bad()  { FAIL=$((FAIL+1)); echo "  FAIL  $1"; [ -n "${2:-}" ] && echo "          $2"; }
check() { # description, command...  (passes when command succeeds)
  local d="$1"; shift
  if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi
}
cleanup() {
  kubectl -n argocd delete app gt-dest gt-repo gt-clusterrole gt-networkpolicy --ignore-not-found --wait=false >/dev/null 2>&1
  kubectl -n team-a-backend delete deploy gitops-rogue gitops-rogue-tracked --ignore-not-found >/dev/null 2>&1
  argocd_pf_stop
}
trap cleanup EXIT

# wait_until <timeout-seconds> <command...>
wait_until() { local t="$1"; shift; local end=$((SECONDS+t)); while [ $SECONDS -lt $end ]; do "$@" >/dev/null 2>&1 && return 0; sleep 2; done; return 1; }
app_ok() { [ "$(kubectl -n argocd get app "$1" -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null)" = "Synced/Healthy" ]; }
replicas_is() { [ "$(kubectl -n team-a-backend get deploy web -o jsonpath='{.spec.replicas}')" = "$1" ]; }
gone() { ! kubectl -n team-a-backend get deploy "$1" >/dev/null 2>&1; }
app_json() { # name, project, path, dest-ns, repo [revision]
  jq -n --arg n "$1" --arg p "$2" --arg path "$3" --arg ns "$4" --arg r "$5" --arg rev "${6:-main}" \
   '{metadata:{name:$n,namespace:"argocd"},spec:{project:$p,source:{repoURL:$r,targetRevision:$rev,path:$path},destination:{server:"https://kubernetes.default.svc",namespace:$ns}}}'
}
expect_code() { # description, expected-code, api-output ; shows the error message on failure
  local code="${3##*$'\n'}" body="${3%$'\n'*}"
  if [ "$code" = "$2" ]; then ok "$1 (HTTP $code)"; else bad "$1: expected HTTP $2, got $code" "${body:0:200}"; fi
}
body_of() { printf '%s' "${1%$'\n'*}"; }

APPS="root platform-projects platform-bootstrap platform-rbac platform-netpol platform-policies app-team-a app-team-b app-team-c"

echo "1. All Applications Synced + Healthy"
for a in $APPS; do
  if wait_until 180 app_ok "$a"; then ok "$a Synced/Healthy"
  else bad "$a not Synced/Healthy" "$(kubectl -n argocd get app "$a" -o jsonpath='{.status.sync.status}/{.status.health.status}')"; fi
done
# No ignoreDifferences needed: Kyverno adds labels that Git does not have, and Argo CD does not treat that as drift.
for a in app-team-a app-team-b app-team-c; do
  n=$(kubectl -n argocd get app "$a" -o json | jq '.spec.ignoreDifferences // [] | length')
  [ "$n" = 0 ] && ok "$a has no ignoreDifferences (Kyverno labels are not drift)" || bad "$a uses ignoreDifferences"
done
check "live web Deployment carries Kyverno labels absent from Git" \
  bash -c "kubectl -n team-a-backend get deploy web -o json | jq -e '.metadata.labels[\"cost-center\"]==\"backend\"'"

echo "2. Drift correction (selfHeal / prune)"
kubectl -n team-a-backend scale deploy/web --replicas=3 >/dev/null
check "manual scale to 3 applied" replicas_is 3
if wait_until 120 replicas_is 1; then ok "selfHeal reverted replicas 3 -> 1 (Git value)"; else bad "replicas not reverted"; fi
# A Deployment created by hand is NOT tracked by Argo CD, so it is neither pruned nor reverted: prune only
# removes resources that Argo CD manages (tracking annotation) and that disappeared from Git.
kubectl -n team-a-backend create deploy gitops-rogue --image=nginxinc/nginx-unprivileged:1.27-alpine --replicas=0 >/dev/null 2>&1
kubectl -n argocd annotate app app-team-a argocd.argoproj.io/refresh=hard --overwrite >/dev/null
sleep 20
check "hand-made (untracked) Deployment survives: Argo CD does not own it" kubectl -n team-a-backend get deploy gitops-rogue
# Simulate "Argo CD manages it but Git no longer has it": copy the tracking annotation onto a Deployment.
TRACK="app-team-a:apps/Deployment:team-a-backend/gitops-rogue-tracked"
kubectl -n team-a-backend create deploy gitops-rogue-tracked --image=nginxinc/nginx-unprivileged:1.27-alpine --replicas=0 >/dev/null 2>&1
kubectl -n team-a-backend annotate deploy gitops-rogue-tracked "argocd.argoproj.io/tracking-id=$TRACK" >/dev/null
if wait_until 120 gone gitops-rogue-tracked; then ok "tracked-but-not-in-Git Deployment pruned"; else bad "tracked orphan was not pruned (check app-team-a)"; fi
kubectl -n team-a-backend delete deploy gitops-rogue --ignore-not-found >/dev/null

echo "3. Project boundaries (as platform-admin, so only the PROJECT can refuse)"
ADMIN_TOKEN=""
argocd_pf_start || { echo "cannot reach Argo CD API"; exit 1; }
ADMIN_TOKEN="$(argocd_login platform-admin "$(cat users/argocd/platform-admin.password)")"
[ -n "$ADMIN_TOKEN" ] && ok "platform-admin can log in" || { bad "platform-admin login failed"; exit 1; }

out="$(argocd_api "$ADMIN_TOKEN" POST /api/v1/applications "$(app_json gt-dest team-a apps/team-a team-b-frontend $REPO)")"
expect_code "team-a app targeting team-b-frontend is rejected" 400 "$out"
grep -q "do not match any of the allowed destinations in project 'team-a'" <<<"$(body_of "$out")" && ok "  reason: destination not allowed in project team-a" || bad "  unexpected reason" "$(body_of "$out" | cut -c1-200)"

out="$(argocd_api "$ADMIN_TOKEN" POST /api/v1/applications "$(app_json gt-repo team-a guestbook team-a-backend https://github.com/argoproj/argocd-example-apps.git HEAD)")"
expect_code "team-a app with a foreign repo is rejected" 400 "$out"
grep -q "not permitted in project 'team-a'" <<<"$(body_of "$out")" && ok "  reason: repo not permitted in project team-a" || bad "  unexpected reason" "$(body_of "$out" | cut -c1-200)"

for kind in clusterrole:ClusterRole networkpolicy:NetworkPolicy; do
  dir="${kind%%:*}"; k="${kind##*:}"; name="gt-$dir"
  out="$(argocd_api "$ADMIN_TOKEN" POST /api/v1/applications "$(app_json "$name" team-a "tests/fixtures/gitops/$dir" team-a-backend $REPO)")"
  [ "${out##*$'\n'}" = 200 ] || { bad "could not create $name" "$(body_of "$out" | cut -c1-200)"; continue; }
  argocd_api "$ADMIN_TOKEN" POST "/api/v1/applications/$name/sync" '{}' >/dev/null
  syncmsg() { grep -q "$k is not permitted in project team-a" <<<"$(kubectl -n argocd get app "$name" -o jsonpath='{.status.operationState.message}')"; }
  if wait_until 60 syncmsg; then ok "team-a app containing a $k fails to sync: 'not permitted in project team-a'"
  else bad "$k was not refused" "$(kubectl -n argocd get app "$name" -o jsonpath='{.status.operationState.message}')"; fi
done
check "no gitops-test ClusterRole leaked into the cluster" bash -c '! kubectl get clusterrole gitops-test-escalation'
check "no gitops-test NetworkPolicy leaked into team-a-backend" bash -c '! kubectl -n team-a-backend get netpol gitops-test-allow-all'
check "team-a project has an empty clusterResourceWhitelist" bash -c "kubectl -n argocd get appproject team-a -o json | jq -e '(.spec.clusterResourceWhitelist // []) | length == 0'"

echo "4. Argo CD RBAC (local accounts, default deny)"
tok() { argocd_login "$1" "$(cat "users/argocd/$1.password")"; }
BOB="$(tok bob)"; ALICE="$(tok alice)"; CAROL="$(tok carol)"
{ [ -n "$BOB" ] && [ -n "$ALICE" ] && [ -n "$CAROL" ]; } && ok "alice, bob, carol can log in" || { bad "team account login failed"; exit 1; }
out="$(argocd_api - POST /api/v1/session '{"username":"bob","password":"wrong"}')"; expect_code "wrong password is refused" 401 "$out"

out="$(argocd_api "$BOB" GET /api/v1/applications)"
names="$(body_of "$out" | jq -r '[.items[]?.metadata.name]|sort|join(",")')"
[ "$names" = "app-team-b" ] && ok "bob lists only app-team-b (sees: $names)" || bad "bob sees: $names"
expect_code "bob cannot get app-team-a" 403 "$(argocd_api "$BOB" GET /api/v1/applications/app-team-a)"
expect_code "bob cannot sync app-team-a" 403 "$(argocd_api "$BOB" POST /api/v1/applications/app-team-a/sync '{}')"
expect_code "bob can get app-team-b" 200 "$(argocd_api "$BOB" GET /api/v1/applications/app-team-b)"
expect_code "bob can sync app-team-b" 200 "$(argocd_api "$BOB" POST /api/v1/applications/app-team-b/sync '{}')"
expect_code "bob cannot delete app-team-b" 403 "$(argocd_api "$BOB" DELETE /api/v1/applications/app-team-b)"
expect_code "bob cannot create an application in team-b" 403 "$(argocd_api "$BOB" POST /api/v1/applications "$(app_json gt-dest team-b apps/team-b team-b-frontend $REPO)")"
expect_code "bob cannot create a project" 403 "$(argocd_api "$BOB" POST /api/v1/projects '{"project":{"metadata":{"name":"bob-proj","namespace":"argocd"},"spec":{"clusterResourceWhitelist":[{"group":"*","kind":"*"}]}}}')"
expect_code "bob cannot modify project team-b" 403 "$(argocd_api "$BOB" DELETE /api/v1/projects/team-b)"
expect_code "bob cannot read project team-a" 403 "$(argocd_api "$BOB" GET /api/v1/projects/team-a)"
expect_code "bob cannot read the platform project" 403 "$(argocd_api "$BOB" GET /api/v1/projects/platform)"
# Argo CD answers list calls with 200 + a list FILTERED by RBAC: bob must get nothing back.
for what in repositories clusters; do
  out="$(argocd_api "$BOB" GET "/api/v1/$what")"
  c="$(body_of "$out" | jq '(.items // []) | length')"
  [ "${out##*$'\n'}" = 200 ] && [ "$c" = 0 ] && ok "bob sees 0 $what (RBAC-filtered list)" || bad "bob can see $what" "$(body_of "$out" | cut -c1-150)"
done
expect_code "bob cannot see root (platform app)" 403 "$(argocd_api "$BOB" GET /api/v1/applications/root)"
expect_code "alice can sync app-team-a" 200 "$(argocd_api "$ALICE" POST /api/v1/applications/app-team-a/sync '{}')"
expect_code "alice cannot sync app-team-c" 403 "$(argocd_api "$ALICE" POST /api/v1/applications/app-team-c/sync '{}')"
expect_code "carol cannot get app-team-a" 403 "$(argocd_api "$CAROL" GET /api/v1/applications/app-team-a)"
expect_code "carol can get app-team-c" 200 "$(argocd_api "$CAROL" GET /api/v1/applications/app-team-c)"
expect_code "platform-admin can list all apps" 200 "$(argocd_api "$ADMIN_TOKEN" GET /api/v1/applications)"
n="$(body_of "$(argocd_api "$ADMIN_TOKEN" GET /api/v1/applications)" | jq '.items|length')"
[ "$n" -ge 9 ] && ok "platform-admin sees all $n apps" || bad "platform-admin sees only $n apps"

echo "5. Everything still Synced/Healthy after the tests"
for a in $APPS; do wait_until 120 app_ok "$a" && ok "$a Synced/Healthy" || bad "$a not Synced/Healthy"; done

if [ "${SKIP_REGRESSION:-0}" != 1 ]; then
  echo "6. Regression: earlier phases still pass with Argo CD in control"
  for t in test test-netpol test-policy; do
    if make --no-print-directory "$t" >/dev/null 2>&1; then ok "make $t"; else bad "make $t"; fi
  done
fi

echo; echo "passed=$PASS failed=$FAIL"
[ "$FAIL" -eq 0 ]
