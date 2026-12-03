# Self-managed Kubernetes lab (kubeadm on Lima VMs), included by the root
# Makefile. Practises the day-2 work a managed control plane hides: upgrades,
# etcd backup/restore, certificate renewal, drains. Needs Lima; Docker Desktop
# should be stopped to free memory. Every kubectl call pins this kubeconfig.
BM_NODES := bm-cp bm-w1 bm-w2
BM_WORKERS := bm-w1 bm-w2
BM_K8S_MINOR ?= 1.35
BM_CPUS ?= 2
BM_MEMORY ?= 2.5
BM_POD_CIDR := 10.244.0.0/16
# Inside Lima's user-v2 network (192.168.104.0/24), outside the VMs' addresses.
BM_LB_RANGE ?= 192.168.104.200-192.168.104.220
CALICO_VERSION := v3.33.0
METALLB_VERSION := v0.16.1
BM_METRICS_SERVER_VERSION := v0.9.1
BM_KUBECONFIG := lab/baremetal/.kubeconfig
BM_K := kubectl --kubeconfig $(BM_KUBECONFIG)
BM_SH := limactl shell

.PHONY: bm-up bm-vms bm-init bm-join bm-platform bm-status bm-stop bm-start bm-down

bm-up: bm-vms bm-init bm-join bm-platform ## Create the kubeadm lab: 3 VMs, cluster, Calico, MetalLB, metrics-server
	@$(MAKE) --no-print-directory bm-status

bm-vms: ## Create, start and provision the Lima VMs (idempotent)
	@for n in $(BM_NODES); do \
	  limactl list -q 2>/dev/null | grep -qx $$n || limactl create --name=$$n --cpus=$(BM_CPUS) \
	    --memory=$(BM_MEMORY) --disk=20 --network=lima:user-v2 --containerd=none --mount-none \
	    --tty=false template://ubuntu-24.04; \
	  limactl start $$n >/dev/null 2>&1 || true; \
	  $(BM_SH) $$n sudo bash -s -- $(BM_K8S_MINOR) < lab/baremetal/provision.sh; \
	done

bm-init: ## kubeadm init on bm-cp and copy the admin kubeconfig to the host
	@CP_IP=$$($(BM_SH) bm-cp -- ip -4 -o addr show eth0 | awk '{print $$4}' | cut -d/ -f1); \
	$(BM_SH) bm-cp -- test -f /etc/kubernetes/admin.conf \
	  && echo "bm-cp already initialised" \
	  || $(BM_SH) bm-cp sudo kubeadm init --pod-network-cidr=$(BM_POD_CIDR) \
	       --apiserver-advertise-address=$$CP_IP --apiserver-cert-extra-sans=127.0.0.1
	@# Lima forwards the guest's 6443 to the host's 127.0.0.1:6443.
	@$(BM_SH) bm-cp sudo cat /etc/kubernetes/admin.conf \
	  | sed -E 's#server: https://[0-9.]+:6443#server: https://127.0.0.1:6443#' > $(BM_KUBECONFIG)
	@chmod 600 $(BM_KUBECONFIG)

bm-join: ## Join the workers with a fresh token (skips nodes already joined)
	@JOIN=$$($(BM_SH) bm-cp sudo kubeadm token create --print-join-command); \
	for n in $(BM_WORKERS); do \
	  $(BM_SH) $$n -- test -f /etc/kubernetes/kubelet.conf && echo "$$n already joined" \
	    || $(BM_SH) $$n sudo $$JOIN; \
	done

bm-platform: ## Install Calico (CNI), metrics-server and MetalLB with an L2 pool
	@# Since Calico 3.30 the operator's CRDs ship in their own manifest.
	$(BM_K) apply --server-side -f https://raw.githubusercontent.com/projectcalico/calico/$(CALICO_VERSION)/manifests/operator-crds.yaml
	$(BM_K) apply --server-side -f https://raw.githubusercontent.com/projectcalico/calico/$(CALICO_VERSION)/manifests/tigera-operator.yaml
	curl -fsSL https://raw.githubusercontent.com/projectcalico/calico/$(CALICO_VERSION)/manifests/custom-resources.yaml \
	  | sed 's#cidr: 192.168.0.0/16#cidr: $(BM_POD_CIDR)#' | $(BM_K) apply -f -
	$(BM_K) wait --for=condition=Ready nodes --all --timeout=300s
	$(BM_K) apply -f https://github.com/kubernetes-sigs/metrics-server/releases/download/$(BM_METRICS_SERVER_VERSION)/components.yaml
	@# kubeadm kubelets serve self-signed certs unless serverTLSBootstrap is on.
	@$(BM_K) -n kube-system get deployment metrics-server -o jsonpath='{.spec.template.spec.containers[0].args}' \
	  | grep -q kubelet-insecure-tls \
	  || $(BM_K) -n kube-system patch deployment metrics-server --type=json \
	     -p='[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]'
	$(BM_K) apply -f https://raw.githubusercontent.com/metallb/metallb/$(METALLB_VERSION)/config/manifests/metallb-native.yaml
	$(BM_K) -n metallb-system wait --for=condition=Available deployment/controller --timeout=180s
	sed 's#__RANGE__#$(BM_LB_RANGE)#' lab/baremetal/metallb-pool.yaml | $(BM_K) apply -f -

bm-status: ## Show VMs, nodes and system pods of the kubeadm lab
	@limactl list 2>/dev/null | grep -E '^NAME|^bm-' || true
	@$(BM_K) get nodes -o wide 2>/dev/null || echo "cluster not reachable (run make bm-up)"

bm-stop: ## Stop the VMs, keep their disks (frees memory; make bm-start resumes)
	@for n in $(BM_NODES); do limactl stop $$n 2>/dev/null || true; done

bm-start: ## Start stopped VMs
	@for n in $(BM_NODES); do limactl start $$n >/dev/null; done
	@$(MAKE) --no-print-directory bm-status

bm-down: ## Delete the VMs and the kubeconfig (recreate with make bm-up)
	@for n in $(BM_NODES); do limactl delete -f $$n 2>/dev/null || true; done
	@rm -f $(BM_KUBECONFIG)
