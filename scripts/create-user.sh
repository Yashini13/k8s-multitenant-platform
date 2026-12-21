#!/usr/bin/env bash
# Create a cluster user via the Kubernetes CSR API and emit a ready-to-use kubeconfig.
# Usage: scripts/create-user.sh <username> <group> [validity_days]
#   group becomes the cert's Organization (O=) and is what RoleBindings match on.
# Output: users/<username>/{<username>.key,<username>.crt,<username>.kubeconfig}
set -euo pipefail

USER_NAME="${1:?usage: $0 <username> <group> [validity_days]}"
GROUP="${2:?usage: $0 <username> <group> [validity_days]}"
DAYS="${3:-30}"

OUT="users/${USER_NAME}"
mkdir -p "$OUT"
chmod 700 "$OUT"

# 1. Key + CSR (CN = username, O = group)
openssl genrsa -out "$OUT/${USER_NAME}.key" 2048 2>/dev/null
chmod 600 "$OUT/${USER_NAME}.key"
openssl req -new -key "$OUT/${USER_NAME}.key" \
  -subj "/CN=${USER_NAME}/O=${GROUP}" -out "$OUT/${USER_NAME}.csr"

# 2. Submit CSR object and approve it
kubectl delete csr "${USER_NAME}" --ignore-not-found >/dev/null
cat <<EOF | kubectl apply -f - >/dev/null
apiVersion: certificates.k8s.io/v1
kind: CertificateSigningRequest
metadata:
  name: ${USER_NAME}
spec:
  request: $(base64 -w0 < "$OUT/${USER_NAME}.csr")
  signerName: kubernetes.io/kube-apiserver-client
  expirationSeconds: $((DAYS * 86400))
  usages: ["client auth"]
EOF
kubectl certificate approve "${USER_NAME}" >/dev/null

# 3. Fetch the signed cert
for _ in $(seq 1 15); do
  CERT=$(kubectl get csr "${USER_NAME}" -o jsonpath='{.status.certificate}')
  [ -n "$CERT" ] && break
  sleep 1
done
[ -n "$CERT" ] || { echo "certificate not issued" >&2; exit 1; }
echo "$CERT" | base64 -d > "$OUT/${USER_NAME}.crt"

# 4. Build a kubeconfig (cluster info comes from the admin's current context)
CLUSTER_NAME=$(kubectl config view --minify -o jsonpath='{.clusters[0].name}')
SERVER=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')
kubectl config view --raw --minify --flatten \
  -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d > "$OUT/ca.crt"

KC="$OUT/${USER_NAME}.kubeconfig"
rm -f "$KC"
kubectl --kubeconfig="$KC" config set-cluster "$CLUSTER_NAME" \
  --server="$SERVER" --certificate-authority="$OUT/ca.crt" --embed-certs=true >/dev/null
kubectl --kubeconfig="$KC" config set-credentials "$USER_NAME" \
  --client-certificate="$OUT/${USER_NAME}.crt" --client-key="$OUT/${USER_NAME}.key" \
  --embed-certs=true >/dev/null
kubectl --kubeconfig="$KC" config set-context "${USER_NAME}@${CLUSTER_NAME}" \
  --cluster="$CLUSTER_NAME" --user="$USER_NAME" >/dev/null
kubectl --kubeconfig="$KC" config use-context "${USER_NAME}@${CLUSTER_NAME}" >/dev/null

echo "Created ${USER_NAME} (group ${GROUP}, ${DAYS}d). Try:"
echo "  KUBECONFIG=${KC} kubectl get pods -n <team-namespace>"
