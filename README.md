# Secure Multi-Tenant Kubernetes Platform (RBAC + GitOps + Tenant operator)

Several teams share one cluster with strict, **layered** isolation: identity (RBAC), admission (Pod Security + Kyverno),
network (Calico NetworkPolicies) and delivery (Argo CD projects). Guardrails are delivered from Git, and onboarding a
new team is one small `Tenant` YAML handled by a custom operator.

| Team | Namespace | Group / users | Provisioned by |
|------|-----------|---------------|----------------|
| A - Backend | `team-a-backend` | `team-a` / alice | `bootstrap/`, `rbac/`, `netpol/` (hand-written, via Argo CD) |
| B - Frontend | `team-b-frontend` | `team-b` / bob | same |
| C - Data Engineering | `team-c-data` | `team-c` / carol | same |
| D - Analytics | `team-d-analytics` | dave | **`Tenant` operator** (`tenants/team-d.yaml`) |

Runs locally on **minikube (Calico CNI, 2 nodes)**; an EKS port is an optional later step.

## Architecture

```mermaid
flowchart LR
  dev([Platform admin / teams]) -- "git push (PR)" --> gh[(GitHub repo, main)]
  subgraph cluster[minikube cluster]
    direction TB
    subgraph argons[ns argocd]
      argo[Argo CD<br/>root app-of-apps]
      proj[AppProjects<br/>platform / team-a / team-b / team-c]
    end
    subgraph kyv[ns kyverno]
      kyverno[Kyverno admission<br/>validate + mutate]
    end
    subgraph opns[ns tenant-operator]
      op[Tenant operator<br/>kopf]
    end
    crd{{Tenant CRD}}
    subgraph tenants[Tenant namespaces - PSA restricted, quota, default-deny NetworkPolicy]
      a[team-a-backend]
      b[team-b-frontend]
      c[team-c-data]
      d[team-d-analytics]
    end
    api((kube-apiserver<br/>authn + RBAC))
  end
  gh -- "poll / sync" --> argo
  argo -- "platform apps: bootstrap, rbac, netpol, policies, operator, tenants" --> api
  argo -- "team apps (own namespace, namespaced kinds only)" --> api
  proj -. "enforce boundaries" .-> argo
  api -- "every create/update" --> kyverno
  gh -. "tenants/*.yaml" .-> crd
  crd --> op
  op -- "Namespace, Quota, LimitRange,<br/>Role/RoleBinding, NetworkPolicies" --> d
  api --- a & b & c & d
  a -- "only B -> A:8080" --- b
```

Request path for a team member: **client cert -> API server authn -> RBAC (namespaced Role) -> Pod Security Admission ->
Kyverno (approved images, no privileged, label injection) -> ResourceQuota/LimitRange -> NetworkPolicy at runtime.**

## Repository layout

| Path | What | Delivered by |
|------|------|--------------|
| `bootstrap/` | Namespaces (PSA + labels), ResourceQuotas, LimitRanges | Argo CD `platform-bootstrap` |
| `rbac/` | Roles, RoleBindings, ClusterRoles, ServiceAccounts | `platform-rbac` |
| `netpol/` | default-deny, allow-dns, allow-same-namespace, B -> A:8080 | `platform-netpol` |
| `policies/` | Kyverno ClusterPolicies | `platform-policies` |
| `apps/team-{a,b,c}/` | Team workloads (hardened `web` + `client`) | `app-team-{a,b,c}` (team projects) |
| `operator/` | Tenant CRD, operator source, Dockerfile, deploy manifests | `platform-operator` |
| `tenants/` | `Tenant` objects (one file per onboarded team) | `platform-tenants` |
| `argocd/` | values (accounts, RBAC), AppProjects, Applications, root app | `make argocd` (once), then self-managed |
| `scripts/` | cluster, users (CSR API), Kyverno, Sealed Secrets, Argo CD installers | manual |
| `tests/` | one suite per layer + challenge tests | `make verify` |

## Quick start

```bash
# prerequisites: docker, minikube, helm, kubectl, openssl, jq, curl
make cluster            # minikube, 2 nodes, Calico
make bootstrap users    # namespaces, quotas, RBAC; alice/bob/carol certs + kubeconfigs in users/
make apps netpol        # sample workloads + network policies
make kyverno policies   # admission control
make operator-image     # build the Tenant operator image into both minikube nodes (no registry)
git push                # Argo CD only sees what is on GitHub (main)
make argocd             # Argo CD + root app-of-apps: from here on Git drives the cluster
make verify             # lint + every test suite (about 15 minutes)
make argocd-ui          # https://localhost:8080 (self-signed cert); make argocd-password = admin password
```

Individual suites: `make test` (RBAC) · `test-netpol` · `test-policy` · `test-challenges` · `test-gitops` · `test-operator`.

```bash
KUBECONFIG=users/alice/alice.kubeconfig kubectl get pods -n team-a-backend   # allowed
KUBECONFIG=users/alice/alice.kubeconfig kubectl get pods -n team-b-frontend  # forbidden
```

## Onboarding a team = one Tenant YAML

```yaml
# tenants/team-d.yaml
apiVersion: platform.example.com/v1alpha1
kind: Tenant
metadata: {name: team-d}
spec:
  team: d
  costCenter: analytics
  quotaCPU: "2"
  quotaMemory: 4Gi
  members: [dave]
```

Commit, push, Argo CD (`platform-tenants`) applies it, and the operator (Python/kopf, `operator/src/operator.py`) reconciles
namespace `team-<team>-<costCenter>` with: PSA `restricted` + `team`/`cost-center` labels (so Kyverno applies), ResourceQuota,
LimitRange, ServiceAccount `app`, Role `tenant-developer` + RoleBinding for `members`, and default-deny / DNS / same-namespace
NetworkPolicies. Status shows a `Ready` condition (`kubectl get tenant`).

Design choices worth knowing:
- **Cluster-scoped CRD**: only platform admins can write Tenants; teams cannot (tested).
- **Never adopts** a namespace it did not create: a Tenant pointing at `team-a-backend` gets `Ready=False / NamespaceConflict`.
- **Finalizer** `platform.example.com/tenant-cleanup`; `deletionPolicy: Delete` (default) removes the namespace, `Retain` keeps it (the ownerReference that would let garbage collection delete it is then omitted).
- **Drift repair** every 60 s, and immediate reconcile on spec change. Deleting a Tenant file from Git (with Argo CD prune) offboards the team and, with `Delete`, **deletes its namespace and workloads**: use `Retain` for anything precious.
- **Operator RBAC**: no secrets, no pods, no delete on deployments, no `escalate`/`bind`. Kubernetes' escalation check requires it to hold the permissions it grants in the tenant Role, so those rules are listed in its ClusterRole (kept in sync with `TENANT_RULES`). The check caught a missing permission during development.
- The operator image is built locally (`imagePullPolicy: Never`); a real setup would push to a registry and let Argo CD pin the digest. Single replica (`--standalone`), so no leader election.

## Challenge verification

`tests/challenge-tests.sh` (`make test-challenges`) uses real requests: alice's and carol's own kubeconfigs, server-side dry-runs and live traffic.

| Challenge | Test |
|-----------|------|
| Backend can create/update deployments | alice creates (dry-run) and patches a Deployment in `team-a-backend`; `can-i create deployments --as=alice` -> yes |
| Backend can't delete namespaces | `can-i delete namespaces --as=alice` -> no; real `delete ns team-a-backend` is Forbidden |
| Data can't touch frontend | `can-i get pods --as=carol -n team-b-frontend` -> no; carol's `kubectl get pods` is Forbidden |
| Only approved images | `docker.io/nginx` Pod rejected by `require-approved-images` (approved image accepted) |
| No privileged containers | privileged Pod rejected |
| Namespace isolation | team-c -> team-a:8080 times out (curl exit 28); control: team-b -> team-a allowed |
| Auto labels | Deployment created without labels gets `team`, `cost-center`, `managed-by` (also on the pod template) |

## Threat -> control

| Threat | Control | Where | Test |
|--------|---------|-------|------|
| A team reads or changes another team's workloads | Namespaced Roles bound to groups, no ClusterRoles for tenants | `rbac/`, tenant Role | `make test`, C3 |
| A developer deletes namespaces or escalates (RBAC, secrets) | Namespaces are cluster-scoped and never granted; Roles have no RBAC/secrets verbs; deployments have no `delete` | `rbac/roles.yaml` | `make test`, C2 |
| Lateral movement / data exfiltration between namespaces or to the internet | default-deny ingress+egress; only DNS, same-namespace, and B -> A:8080 | `netpol/`, operator | `make test-netpol`, C6 |
| Untrusted or backdoored image | Kyverno allow-list of registries; no `latest` tag | `policies/require-approved-images.yaml`, `disallow-latest-tag.yaml` | `make test-policy`, C4 |
| Container breakout via privileged / root pods | PSA `restricted` enforced on every tenant namespace + Kyverno `disallow-privileged`; hardened `securityContext` in sample apps | `bootstrap/`, `policies/` | `make test-policy`, C5 |
| Noisy neighbour / resource exhaustion | ResourceQuota + LimitRange per namespace | `bootstrap/quotas.yaml`, operator | `make test-operator` |
| Unattributed workloads (no owner/cost centre) | Mutating policy injects `team`, `cost-center`, `managed-by` | `policies/inject-team-labels.yaml` | C7 |
| Team weakens guardrails via GitOps | Team AppProjects: one namespace, no cluster kinds, NetworkPolicy/Quota/LimitRange/Role/RoleBinding blacklisted; teams cannot create Applications | `argocd/projects/` | `make test-gitops` |
| Team sees or syncs another team's apps in the Argo CD UI | Local accounts, deny-by-default `argocd-rbac-cm`, per-project grants | `argocd/values.yaml` | `make test-gitops` |
| Out-of-band change / config drift | Argo CD `selfHeal` + `prune`; operator drift repair | `argocd/applications/`, operator | `make test-gitops`, `test-operator` |
| Operator becomes a privilege-escalation path | Minimal ClusterRole (no secrets/pods/escalate), non-root read-only pod, refuses to adopt foreign namespaces, Tenant is cluster-scoped | `operator/deploy/` | `make test-operator` §6, §8 |
| Admin credentials / keys leak into Git | `users/`, keys, kubeconfigs git-ignored; Argo CD account passwords generated at runtime into `users/argocd/` | `.gitignore`, `scripts/argocd-accounts.sh` | review |
| Tampered cluster traffic to Argo CD | TLS never disabled; clients trust the generated cert explicitly | `scripts/argocd-lib.sh` | `make test-gitops` |

## Known limitations

- Single minikube cluster, self-signed Argo CD cert, no SSO, polling instead of webhooks.
- Argo CD projects cannot restrict **paths** within a repo: path isolation relies on teams being unable to create Applications. Protect `argocd/`, `bootstrap/`, `rbac/`, `netpol/`, `policies/`, `tenants/` with branch protection / CODEOWNERS.
- Teams cannot `kubectl scale` (the Roles grant `deployments`, not `deployments/scale`); use `patch` or Git.
- Kyverno uses the legacy `ClusterPolicy` API (chart pinned to 3.9.2); migrating to CEL-based `policies.kyverno.io` is future work. Kyverno and Argo CD themselves are installed by scripts, not by Argo CD.
- Teams A-C are still hand-written manifests; only team D uses the Tenant operator.
- No egress allow-list for team workloads beyond DNS and same-namespace traffic.

## Roadmap

- [x] Phase 0 - minikube + Calico, repo layout
- [x] Phase 1 - namespaces, quotas, LimitRanges, Pod Security Admission
- [x] Phase 2 - user auth via CSR API, certificates, kubeconfigs
- [x] Phase 3 - Roles, ClusterRoles, bindings, ServiceAccounts, RBAC tests
- [x] Phase 4 - hardened workloads (`apps/`), Sealed Secrets installer
- [x] Phase 5 - NetworkPolicies (default deny, frontend->backend only)
- [x] Phase 6 - Kyverno: approved images, no latest tag, no privileged, label injection
- [x] Phase 7 - Argo CD GitOps: app-of-apps, AppProject per team, local accounts + RBAC
- [x] Phase 8 - `Tenant` CRD + kopf operator, delivered by Argo CD
- [x] Phase 9 - challenge tests, `make verify`, architecture + threat model docs
- [ ] Optional - EKS port (Terraform, IRSA, ECR)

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
