#!/usr/bin/env bash
# Shared helpers (sourced): port-forward to argocd-server and call its REST API with TLS VERIFICATION ON.
# The server cert is the self-signed one Argo CD generates; we trust exactly that cert via --cacert.
ARGOCD_NS=argocd
ARGOCD_PF_PID=""
ARGOCD_CA=""
ARGOCD_PORT=""

argocd_pf_start() {
  ARGOCD_PORT="${ARGOCD_PORT:-$((20000 + RANDOM % 20000))}"
  kubectl -n "$ARGOCD_NS" port-forward svc/argocd-server "$ARGOCD_PORT:443" >/dev/null 2>&1 &
  ARGOCD_PF_PID=$!
  ARGOCD_CA="$(mktemp)"
  kubectl -n "$ARGOCD_NS" get secret argocd-secret -o jsonpath='{.data.tls\.crt}' | base64 -d > "$ARGOCD_CA"

  for _ in $(seq 1 30); do
    curl -s --cacert "$ARGOCD_CA" -o /dev/null "https://localhost:$ARGOCD_PORT/api/version" && return 0
    sleep 1
  done
  echo "argocd port-forward / TLS did not come up" >&2; return 1
}
argocd_pf_stop() { [ -n "$ARGOCD_PF_PID" ] && kill "$ARGOCD_PF_PID" 2>/dev/null; [ -n "$ARGOCD_CA" ] && rm -f "$ARGOCD_CA"; return 0; }

# argocd_api <token|-> <METHOD> <path> [json body]  -> prints "<http_code>\n<body>"
argocd_api() {
  local token="$1" method="$2" path="$3" body="${4:-}"
  local args=(-s --cacert "$ARGOCD_CA" -X "$method" -w '\n%{http_code}' "https://localhost:$ARGOCD_PORT$path" -H 'Content-Type: application/json')
  [ "$token" != "-" ] && args+=(-H "Authorization: Bearer $token")
  [ -n "$body" ] && args+=(-d "$body")
  curl "${args[@]}"
}
# argocd_login <user> <password> -> prints JWT
argocd_login() {
  local out
  out="$(argocd_api - POST /api/v1/session "$(jq -n --arg u "$1" --arg p "$2" '{username:$u,password:$p}')")"
  printf '%s' "${out%$'\n'*}" | jq -r '.token // empty'
}
argocd_admin_password() { kubectl -n "$ARGOCD_NS" get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; }
