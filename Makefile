.PHONY: cluster bootstrap users test lint clean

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

lint:
	shellcheck scripts/*.sh tests/*.sh
	kubeconform -strict -summary bootstrap rbac

clean:
	minikube delete -p mt-platform
	rm -rf users/
