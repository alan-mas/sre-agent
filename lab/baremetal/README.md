# Self-managed Kubernetes lab (kubeadm)

A three-node cluster on local VMs to practise the day-2 work that a managed
control plane (EKS, GKE, AKS) hides: version upgrades, etcd backup and restore,
certificate renewal, node drains, bare-metal load balancing. The stack mirrors
the one LangChain tests for self-hosted LangSmith on bare metal (kubeadm,
Calico, MetalLB).

| Piece | What it replaces from a managed cluster |
|---|---|
| kubeadm 1.35 (one minor behind, to practise the upgrade) | the managed control plane: certificates, etcd, API server |
| Calico v3.33 (pod CIDR `10.244.0.0/16`) | the cloud CNI; also enforces NetworkPolicy |
| MetalLB v0.16 in L2 mode (`192.168.104.200-220`) | the cloud load balancer behind `type: LoadBalancer` |
| metrics-server | the managed metrics add-on (HPA, `kubectl top`) |

## Requirements

- macOS on Apple silicon with [Lima](https://lima-vm.io) (`brew install lima`).
- About 8 GB of free memory: three VMs with 2 vCPU and 2.5 GB each.
  Stop Docker Desktop first; it reserves its own memory.

## Use

```bash
make bm-up       # VMs, kubeadm init/join, Calico, metrics-server, MetalLB (~4 min)
make bm-status   # VMs and nodes
export KUBECONFIG=$PWD/lab/baremetal/.kubeconfig   # gitignored admin kubeconfig
make bm-stop     # stop the VMs and keep their disks; make bm-start resumes
make bm-down     # delete everything
```

The VMs share Lima's `user-v2` network (`192.168.104.0/24`); the API server is
reached from the host through Lima's port forward on `127.0.0.1:6443`. MetalLB
addresses are reachable from the VMs, not from the host:
`limactl shell bm-cp -- curl http://192.168.104.200`.

## Notes

- `provision.sh` holds the kubelet, kubeadm and kubectl packages
  (`apt-mark hold`) so an unattended upgrade never moves the cluster version.
- containerd uses the systemd cgroup driver to match the kubelet.
- The admin kubeconfig carries cluster-admin credentials: it stays local
  (`*.kubeconfig` is gitignored) and is deleted by `make bm-down`.
