"""Tenant operator (kopf). One Tenant object -> the whole guardrail set for one team:

  Namespace (PSA restricted + team/cost-center labels), ResourceQuota, LimitRange,
  Role + RoleBinding (members), ServiceAccount "app", NetworkPolicies (default-deny, DNS, same-namespace).

It mirrors what bootstrap/, rbac/ and netpol/ do by hand for teams A-C.
Safety rules: it only ever touches a namespace carrying its own ownership label (it refuses to adopt
team-a-backend & co), and deleting a Tenant removes the namespace only when spec.deletionPolicy=Delete.
"""
import datetime
import json

import kopf
from kubernetes import client, config, dynamic

GROUP = "platform.example.com"
OWNER_LABEL = f"{GROUP}/tenant"
FIELD_MANAGER = "tenant-operator"
READY = "Ready"


@kopf.on.startup()
def configure(settings: kopf.OperatorSettings, **_):
    settings.persistence.finalizer = f"{GROUP}/tenant-cleanup"
    settings.persistence.progress_storage = kopf.AnnotationsProgressStorage(prefix=GROUP)
    settings.scanning.disabled = True          # we only need our own CRD: no cluster-wide discovery RBAC
    settings.posting.level = 20


def dyn():
    try:
        config.load_incluster_config()
    except config.ConfigException:
        config.load_kube_config()
    return dynamic.DynamicClient(client.ApiClient())


def namespace_name(spec):
    return f"team-{spec['team']}-{spec['costCenter']}"


def desired(name, uid, spec):
    """Every child object as a manifest dict. Pure function: easy to read, easy to test."""
    ns = namespace_name(spec)
    labels = {OWNER_LABEL: name, "app.kubernetes.io/managed-by": "tenant-operator"}
    meta = lambda n, namespaced=True: {"name": n, **({"namespace": ns} if namespaced else {}), "labels": labels}  # noqa: E731
    cpu, mem = spec["quotaCPU"], spec["quotaMemory"]
    return [
        {"apiVersion": "v1", "kind": "Namespace", "metadata": {
            "name": ns,
            "labels": {
                **labels,
                "team": spec["team"], "cost-center": spec["costCenter"],
                "pod-security.kubernetes.io/enforce": "restricted",
                "pod-security.kubernetes.io/audit": "restricted",
                "pod-security.kubernetes.io/warn": "restricted",
            }}},
        {"apiVersion": "v1", "kind": "ResourceQuota", "metadata": meta("team-quota"), "spec": {"hard": {
            "requests.cpu": cpu, "requests.memory": mem, "limits.cpu": cpu, "limits.memory": mem,
            "pods": str(spec.get("maxPods", 20)), "services": "10", "persistentvolumeclaims": "5"}}},
        {"apiVersion": "v1", "kind": "LimitRange", "metadata": meta("team-defaults"), "spec": {"limits": [{
            "type": "Container",
            "default": {"cpu": "250m", "memory": "256Mi"},
            "defaultRequest": {"cpu": "100m", "memory": "128Mi"},
            "max": {"cpu": "1", "memory": "1Gi"}}]}},
        {"apiVersion": "v1", "kind": "ServiceAccount", "metadata": meta("app"), "automountServiceAccountToken": False},
        {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "Role", "metadata": meta("tenant-developer"), "rules": TENANT_RULES},
        {"apiVersion": "rbac.authorization.k8s.io/v1", "kind": "RoleBinding", "metadata": meta("tenant-developers"),
         "roleRef": {"apiGroup": "rbac.authorization.k8s.io", "kind": "Role", "name": "tenant-developer"},
         "subjects": [{"kind": "User", "name": m, "apiGroup": "rbac.authorization.k8s.io"} for m in spec["members"]]},
        {"apiVersion": "networking.k8s.io/v1", "kind": "NetworkPolicy", "metadata": meta("default-deny-all"),
         "spec": {"podSelector": {}, "policyTypes": ["Ingress", "Egress"]}},
        {"apiVersion": "networking.k8s.io/v1", "kind": "NetworkPolicy", "metadata": meta("allow-dns"), "spec": {
            "podSelector": {}, "policyTypes": ["Egress"],
            "egress": [{"to": [{"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "kube-system"}},
                                "podSelector": {"matchLabels": {"k8s-app": "kube-dns"}}}],
                        "ports": [{"protocol": "UDP", "port": 53}, {"protocol": "TCP", "port": 53}]}]}},
        {"apiVersion": "networking.k8s.io/v1", "kind": "NetworkPolicy", "metadata": meta("allow-same-namespace"), "spec": {
            "podSelector": {}, "policyTypes": ["Ingress", "Egress"],
            "ingress": [{"from": [{"podSelector": {}}]}], "egress": [{"to": [{"podSelector": {}}]}]}},
    ]


# Same rules as rbac/roles.yaml backend-developer: no delete on deployments, no secrets, no RBAC.
# The operator's own ClusterRole must contain these rules too (Kubernetes escalation prevention).
TENANT_RULES = [
    {"apiGroups": ["apps"], "resources": ["deployments", "replicasets", "statefulsets"], "verbs": ["get", "list", "watch", "create", "update", "patch"]},
    {"apiGroups": [""], "resources": ["services", "configmaps", "serviceaccounts"], "verbs": ["get", "list", "watch", "create", "update", "patch"]},
    {"apiGroups": [""], "resources": ["pods"], "verbs": ["get", "list", "watch", "delete"]},
    {"apiGroups": [""], "resources": ["pods/log", "events"], "verbs": ["get", "list", "watch"]},
    {"apiGroups": ["batch"], "resources": ["jobs", "cronjobs"], "verbs": ["get", "list", "watch", "create", "update", "patch"]},
]


def condition(status, reason, message, generation):
    return {"type": READY, "status": status, "reason": reason, "message": message,
            "observedGeneration": generation,
            "lastTransitionTime": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")}


def set_status(patch, status, reason, message, generation, ns=None):
    patch.status["conditions"] = [condition(status, reason, message, generation)]
    patch.status["phase"] = "Ready" if status == "True" else "NotReady"
    if ns:
        patch.status["namespace"] = ns


def api_message(e):
    """The API server's own message instead of a 40-line HTTP trace."""
    body = getattr(e, "body", None)
    if body:
        try:
            return json.loads(body).get("message", str(e))[:300]
        except ValueError:
            pass
    return str(e)[:300]


def reconcile_tenant(name, uid, spec, generation, patch, logger):
    ns = namespace_name(spec)
    c = dyn()
    # Never adopt a namespace we did not create (team-a-backend, kube-system, ...).
    nsres = c.resources.get(api_version="v1", kind="Namespace")
    try:
        existing = nsres.get(name=ns)
        owner = (existing.metadata.labels or {}).get(OWNER_LABEL)
        if owner != name:
            msg = f"namespace {ns} already exists and is not owned by Tenant {name}; refusing to adopt it"
            set_status(patch, "False", "NamespaceConflict", msg, generation)
            logger.error(msg)
            raise kopf.PermanentError(msg)
    except dynamic.exceptions.NotFoundError:
        pass
    for obj in desired(name, uid, spec):
        res = c.resources.get(api_version=obj["apiVersion"], kind=obj["kind"])
        # Garbage collection deletes owned objects when the Tenant goes away, so the ownerReference is only
        # set for deletionPolicy=Delete. With Retain it is omitted (server-side apply also drops an old one).
        if obj["kind"] == "Namespace" and spec.get("deletionPolicy", "Delete") == "Delete":
            obj["metadata"]["ownerReferences"] = [{
                "apiVersion": f"{GROUP}/v1alpha1", "kind": "Tenant", "name": name, "uid": uid,
                "controller": True, "blockOwnerDeletion": True}]
        res.server_side_apply(body=obj, name=obj["metadata"]["name"], namespace=obj["metadata"].get("namespace"),
                              field_manager=FIELD_MANAGER, force_conflicts=True)
    set_status(patch, "True", "Reconciled", f"namespace {ns} and guardrails are in place", generation, ns)


@kopf.on.create(GROUP, "v1alpha1", "tenants")
@kopf.on.update(GROUP, "v1alpha1", "tenants")
@kopf.on.resume(GROUP, "v1alpha1", "tenants")
@kopf.timer(GROUP, "v1alpha1", "tenants", interval=60, initial_delay=60)   # drift repair
def reconcile(name, uid, spec, meta, patch, logger, **_):
    try:
        reconcile_tenant(name, uid, spec, meta.get("generation", 0), patch, logger)
    except kopf.PermanentError:
        raise
    except Exception as e:  # noqa: BLE001  retry with backoff, surface the reason in status
        msg = api_message(e)
        set_status(patch, "False", "ReconcileError", msg, meta.get("generation", 0))
        raise kopf.TemporaryError(msg, delay=20)


@kopf.on.delete(GROUP, "v1alpha1", "tenants")
def cleanup(name, spec, logger, **_):
    ns = namespace_name(spec)
    if spec.get("deletionPolicy", "Delete") != "Delete":
        logger.info("deletionPolicy=Retain: leaving namespace %s in place", ns)
        return
    c = dyn()
    nsres = c.resources.get(api_version="v1", kind="Namespace")
    try:
        existing = nsres.get(name=ns)
    except dynamic.exceptions.NotFoundError:
        return
    if (existing.metadata.labels or {}).get(OWNER_LABEL) != name:
        logger.warning("namespace %s is not owned by Tenant %s; not deleting it", ns, name)
        return
    nsres.delete(name=ns)
    logger.info("deleted namespace %s", ns)
