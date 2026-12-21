.PHONY: cluster bootstrap users test lint clean apps netpol test-netpol sealed-secrets kyverno policies test-policy argocd argocd-password argocd-ui test-gitops operator-image test-operator test-challenges verify

cluster:    ## start minikube (2 nodes, Calico)
	./scripts/00-start-minikube.sh

bootstrap:  ## namespaces, quotas, RBAC
	kubectl apply -f bootstrap/
	kubectl apply -f rbac/

users:      ## create demo users (certs + kubeconfigs in users/)
	./scripts/create-user.sh alice team-a
	./scripts/create-user.sh bob   team-b
	./scripts/create-user.sh carol team-c

test:       ## RBAC acceptance tests
	./tests/rbac-tests.sh

apps:       ## hardened sample workloads
	kubectl apply -R -f apps/
	for ns in team-a-backend team-b-frontend team-c-data; do kubectl -n $$ns rollout status deploy/web deploy/client --timeout=180s; done

netpol:     ## default-deny + allow rules
	kubectl apply -f netpol/

test-netpol: ## network isolation tests
	./tests/netpol-tests.sh

sealed-secrets: ## install Sealed Secrets controller
	./scripts/install-sealed-secrets.sh

kyverno:    ## install Kyverno
	./scripts/install-kyverno.sh

policies:   ## apply admission policies
	kubectl apply -f policies/
	kubectl wait --for=condition=Ready clusterpolicy --all --timeout=120s
	@sleep 5   # let the admission webhooks register
	kubectl get clusterpolicy

test-policy: ## admission policy tests
	./tests/policy-tests.sh

argocd:     ## install Argo CD (pinned) + hand the cluster to GitOps (push to GitHub first!)
	./scripts/install-argocd.sh

argocd-password: ## print the initial admin password (account passwords: users/argocd/*.password)
	@kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo

argocd-ui:  ## UI at https://localhost:8080 (self-signed cert)
	kubectl -n argocd port-forward svc/argocd-server 8080:443

test-gitops: ## GitOps acceptance tests (needs make argocd)
	./tests/gitops-tests.sh

operator-image: ## build the Tenant operator image and load it into both minikube nodes (no registry)
	docker build -t tenant-operator:0.1.2 operator/
	minikube -p mt-platform image load tenant-operator:0.1.2

test-operator: ## Tenant operator acceptance tests (needs make argocd operator-image, and the repo pushed)
	./tests/operator-tests.sh

test-challenges: ## one test per brief challenge (RBAC, images, privileged, isolation, labels)
	./tests/challenge-tests.sh

verify:     ## everything: lint + every test suite
	$(MAKE) lint test test-netpol test-policy test-challenges test-gitops test-operator

lint:
	shellcheck scripts/*.sh tests/*.sh
	kubeconform -strict -summary bootstrap rbac apps netpol
	kubeconform -strict -summary -ignore-missing-schemas argocd/projects argocd/applications argocd/root-app.yaml policies operator/deploy tenants

clean:
	minikube delete -p mt-platform
	rm -rf users/
