#!/usr/bin/env bash
# Verifies the RBAC "additional challenges" using admin impersonation.
# Usage: tests/rbac-tests.sh   (run with your admin kubeconfig/context)
set -uo pipefail

PASS=0; FAIL=0
# check <yes|no> <user> <group> <can-i args...>
check() {
  local want="$1" user="$2" group="$3"; shift 3
  local got err
  err=$(mktemp)
  got=$(kubectl auth can-i "$@" --as="$user" --as-group="$group" 2>"$err")
  if [ "$got" = "$want" ]; then
    PASS=$((PASS+1)); printf '  ok    %-4s %s: %s\n' "$want" "$user" "$*"
  else
    FAIL=$((FAIL+1)); printf '  FAIL  want=%s got=%s %s: %s\n' "$want" "$got" "$user" "$*"
    [ -s "$err" ] && sed 's/^/          kubectl: /' "$err"
  fi
  rm -f "$err"
}

echo "Team A (alice) - backend"
check yes alice team-a create deployments -n team-a-backend
check yes alice team-a update deployments -n team-a-backend
check no  alice team-a delete deployments -n team-a-backend
check no  alice team-a delete namespaces
check no  alice team-a delete namespaces/team-a-backend
check yes alice team-a get namespaces/team-a-backend
check no  alice team-a create clusterrolebindings

echo "Team B (bob) - frontend"
check yes bob team-b create deployments -n team-b-frontend
check yes bob team-b create ingresses.networking.k8s.io -n team-b-frontend
check no  bob team-b get pods -n team-a-backend

echo "Team C (carol) - data"
check yes carol team-c create cronjobs.batch -n team-c-data
check no  carol team-c get pods -n team-b-frontend
check no  carol team-c get deployments -n team-b-frontend
check no  carol team-c create deployments -n team-a-backend
check no  carol team-c get secrets -n team-c-data

echo "CI service account"
check yes system:serviceaccount:team-a-backend:ci-deployer system:serviceaccounts \
  patch deployments -n team-a-backend
check no  system:serviceaccount:team-a-backend:ci-deployer system:serviceaccounts \
  patch deployments -n team-b-frontend

echo; echo "passed=$PASS failed=$FAIL"
[ "$FAIL" -eq 0 ]
