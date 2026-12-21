.PHONY: cluster bootstrap users test lint clean apps netpol test-netpol sealed-secrets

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
	kubectl apply -f apps/
	for ns in team-a-backend team-b-frontend team-c-data; do kubectl -n $$ns rollout status deploy/web deploy/client --timeout=180s; done

netpol:     ## default-deny + allow rules
	kubectl apply -f netpol/

test-netpol: ## network isolation tests
	./tests/netpol-tests.sh

sealed-secrets: ## install Sealed Secrets controller
	./scripts/install-sealed-secrets.sh

lint:
	shellcheck scripts/*.sh tests/*.sh
	kubeconform -strict -summary bootstrap rbac apps netpol

clean:
	minikube delete -p mt-platform
	rm -rf users/
