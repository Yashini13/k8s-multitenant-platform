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
git push          # Argo CD only sees what is on GitHub (main)
make argocd       # Argo CD + root app-of-apps: from here on Git drives the cluster
make test-gitops  # GitOps acceptance tests (also re-runs the earlier suites)
make argocd-ui    # https://localhost:8080 (self-signed cert); make argocd-password = admin password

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
- [x] Phase 7 - Argo CD GitOps: app-of-apps, AppProject per team, local accounts + RBAC (`argocd/`)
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

## How GitOps works here

Argo CD (chart `argo/argo-cd` **10.20.12** = Argo CD v3.6.6, pinned in `scripts/install-argocd.sh`) runs in ns `argocd`.
`make argocd` installs it, applies the AppProjects, sets account passwords and creates the `root` Application.
`root` (project `platform`) syncs `argocd/applications/`, which creates one child Application per concern, in sync-wave order:

| Wave | Application | Project | Watches | Destination |
|------|-------------|---------|---------|-------------|
| -2 | `platform-projects` | platform | `argocd/projects/` | argocd |
| 0 | `platform-bootstrap` | platform | `bootstrap/` (namespaces, quotas, limitranges) | cluster |
| 1 | `platform-rbac` | platform | `rbac/` | cluster |
| 2 | `platform-netpol` | platform | `netpol/` | cluster |
| 3 | `platform-policies` | platform | `policies/` (Kyverno itself is still installed by `make kyverno`) | cluster |
| 4 | `app-team-a` / `-b` / `-c` | team-a / -b / -c | `apps/team-a/` / `team-b/` / `team-c/` | that team's namespace only |

All apps: `main` branch, automated sync, `prune: true`, `selfHeal: true`, `CreateNamespace=false`.
Tenant namespaces carry `Prune=false,Delete=false` so Argo CD can never delete them.

**Project boundaries**

| | `platform` | `team-a` / `team-b` / `team-c` |
|---|---|---|
| Destinations | any namespace | exactly one namespace (`team-x-...`) on the in-cluster server |
| Source repos | this repo | this repo |
| Cluster-scoped kinds | all | **none** (empty whitelist) |
| Namespaced kinds | all | Deployment, Service, ConfigMap; + Ingress (B); + CronJob, Job, PVC (C) |
| NetworkPolicy, ResourceQuota, LimitRange, Role, RoleBinding | yes | **blacklisted**: teams cannot weaken guardrails via GitOps |

Argo CD accounts (`argocd/values.yaml`): `alice`/`bob`/`carol` are login-only, default policy is deny, and each may
`get`, `sync`, run `action/*` and read `logs` for apps **in their own project only** (other teams' apps are 403 / absent from lists;
no create/update/delete of apps, no project/repo/cluster access). `platform-admin` maps to `role:admin`; the built-in `admin`
is the break-glass account. Passwords are random, written to git-ignored `users/argocd/*.password`, never to Git.

Behaviour worth knowing:
- **Drift**: `kubectl scale` on a Git-managed Deployment is reverted by selfHeal. A Deployment created by hand is *not* tracked, so it is neither reverted nor pruned; prune only deletes resources Argo CD manages that disappeared from Git.
- **Kyverno**: Kyverno adds `cost-center`/`managed-by` labels that Git doesn't have. Argo CD does not treat extra live labels as drift, so no `ignoreDifferences` is configured (`tests/gitops-tests.sh` asserts this).
- **Path isolation**: an AppProject can restrict repos and destinations but not paths inside a repo. Path isolation comes from teams being unable to create Applications (only `root` does, via PRs to `argocd/applications/`), plus the destination/kind limits above. Protect `argocd/`, `bootstrap/`, `rbac/`, `netpol/`, `policies/` with branch protection / CODEOWNERS.
- The repo is public; if it becomes private, add credentials as a Secret that is never committed:
  `kubectl -n argocd create secret generic repo-creds --from-literal=url=https://github.com/Yashini13/k8s-multitenant-platform.git --from-literal=username=<user> --from-literal=password=<token> && kubectl -n argocd label secret repo-creds argocd.argoproj.io/secret-type=repository`
- Not covered yet: managing Kyverno/Argo CD themselves via Argo CD, SSO, webhook-driven (instead of polled) refresh.

Generated keys and kubeconfigs live in `users/` and are git-ignored. Never commit them.
