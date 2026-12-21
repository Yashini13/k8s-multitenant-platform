# Secure Multi-Tenant Kubernetes Platform (RBAC + GitOps)

Three teams share one cluster with strict isolation:

| Team | Namespace | Group |
|------|-----------|-------|
| A - Backend | `team-a-backend` | `team-a` |
| B - Frontend | `team-b-frontend` | `team-b` |
| C - Data Engineering | `team-c-data` | `team-c` |

Runs locally on **minikube (Calico CNI)**; EKS deployment is an optional later phase.

## Quick start

```bash
# prerequisites: docker, minikube, kubectl, openssl
make cluster      # minikube, 2 nodes, Calico
make bootstrap    # namespaces, quotas, RBAC
make users        # alice(team-a) bob(team-b) carol(team-c) + kubeconfigs in users/
make test         # RBAC acceptance tests
make apps netpol  # sample workloads + network policies
make test-netpol  # network isolation tests
make kyverno policies  # admission control
make test-policy  # admission policy tests

KUBECONFIG=users/alice/alice.kubeconfig kubectl get pods -n team-a-backend   # allowed
KUBECONFIG=users/alice/alice.kubeconfig kubectl get pods -n team-b-frontend  # forbidden
```

## Roadmap

- [x] Phase 0 - minikube + Calico, repo layout
- [x] Phase 1 - namespaces, quotas, LimitRanges, Pod Security Admission
- [x] Phase 2 - user auth via CSR API, certificates, kubeconfigs
- [x] Phase 3 - Roles, ClusterRoles, bindings, ServiceAccounts, RBAC tests
- [x] Phase 4 - hardened workloads (`apps/`), Sealed Secrets installer
- [x] Phase 5 - NetworkPolicies (`netpol/`, default deny, frontend->backend only)
- [x] Phase 6 - Kyverno: approved images, no latest tag, no privileged, label injection (`policies/`)
- [ ] Phase 7 - ArgoCD (AppProject per team)
- [ ] Phase 8 - `Tenant` CRD + operator
- [ ] Phase 9 - full verification, docs
- [ ] Optional - EKS port (Terraform, IRSA, ECR)

## Challenge to control mapping

| Requirement | Control |
|-------------|---------|
| Backend can create/update deployments, not delete namespaces | `rbac/roles.yaml` (no `delete` on deployments; namespaces are cluster-scoped, never granted) |
| Data engineers can't access frontend | Role/RoleBinding per namespace only |
| Only approved images | `policies/require-approved-images.yaml` |
| No privileged containers | PSA `restricted` + `policies/disallow-privileged.yaml` |
| Restrict cross-namespace traffic | `netpol/` |
| Auto-inject labels | `policies/inject-team-labels.yaml` (mutating) |

Generated keys and kubeconfigs live in `users/` and are git-ignored. Never commit them.
