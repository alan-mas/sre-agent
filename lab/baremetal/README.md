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

## Architecture

What runs where. The Mac hosts three Lima VMs on one virtual network; each VM
is a Kubernetes node running containerd.

```mermaid
flowchart TB
  subgraph MAC["macOS host (Apple silicon)"]
    KCTL["kubectl / make<br/>KUBECONFIG=lab/baremetal/.kubeconfig"]
    FWD["Lima port forward<br/>127.0.0.1:6443"]
    subgraph NET["Lima user-v2 network 192.168.104.0/24"]
      subgraph CP["VM bm-cp 192.168.104.1 (control plane)"]
        API["kube-apiserver"]
        ETCD[("etcd<br/>cluster state")]
        SCHED["scheduler +<br/>controller-manager"]
        KL0["kubelet + containerd"]
      end
      subgraph W1["VM bm-w1 192.168.104.3 (worker)"]
        KL1["kubelet + containerd"]
        P1["app pods"]
      end
      subgraph W2["VM bm-w2 192.168.104.4 (worker)"]
        KL2["kubelet + containerd"]
        P2["app pods"]
      end
      LBIP(["MetalLB IP pool<br/>192.168.104.200-220"])
    end
  end
  KCTL --> FWD --> API
  API --> ETCD
  SCHED --> API
  KL0 & KL1 & KL2 --> API
  LBIP -. "ARP: this IP is me" .-> W1
```

Cluster add-ons, and the managed-cloud piece each one replaces:

```mermaid
flowchart LR
  subgraph ADDONS["Add-ons installed by make bm-platform"]
    CAL["Calico v3.33<br/>CNI: pod IPs 10.244.0.0/16<br/>+ NetworkPolicy"]
    MLB["MetalLB v0.16 L2<br/>IPs for type LoadBalancer"]
    MS["metrics-server<br/>kubectl top, HPA"]
  end
  subgraph EKS["What EKS gave you"]
    VPCCNI["VPC CNI"]
    ELB["ELB / NLB"]
    MADD["managed metrics add-on"]
  end
  CAL -. replaces .- VPCCNI
  MLB -. replaces .- ELB
  MS -. replaces .- MADD
```

## Networking: four layers

Each layer has its own address range and its own owner. Lower layers carry the
traffic of the layers above them.

```mermaid
flowchart TB
  subgraph L4["4 · External access — MetalLB (192.168.104.200-220)"]
    LB(["LoadBalancer IP<br/>192.168.104.200"])
  end
  subgraph L3["3 · Service network — kube-proxy, iptables (10.96.0.0/12)"]
    SVC["Service smoke<br/>ClusterIP 10.106.44.140"]
  end
  subgraph L2["2 · Pod network — Calico CNI (10.244.0.0/16)"]
    PA["pod on bm-w1<br/>10.244.a.x"]
    PB["pod on bm-w2<br/>10.244.b.y"]
  end
  subgraph L1["1 · Node network — Lima user-v2, like a VPC (192.168.104.0/24)"]
    N0["bm-cp<br/>192.168.104.1"]
    N1["bm-w1<br/>192.168.104.3"]
    N2["bm-w2<br/>192.168.104.4"]
  end
  LB -- "MetalLB maps the IP to the Service" --> SVC
  SVC -- "kube-proxy picks a pod" --> PA
  SVC --> PB
  PA <-. "Calico routes pod-to-pod<br/>across nodes" .-> PB
  N1 -- "kubeadm join / kubelet<br/>to API :6443" --> N0
  N2 --> N0
  L2 -. "rides on" .-> L1
```

| Layer | Range | Who owns it | Managed-cloud equivalent |
|---|---|---|---|
| 1 · Nodes | `192.168.104.0/24` | Lima (virtual switch) | VPC subnets |
| 2 · Pods | `10.244.0.0/16` | Calico (CNI) | VPC CNI (pods get VPC IPs) |
| 3 · Services | `10.96.0.0/12` (kubeadm default) | kube-proxy, installed by kubeadm | same, kube-proxy add-on |
| 4 · External | `192.168.104.200-220` | MetalLB | ELB / NLB |

Life of one request (the smoke test: `curl http://192.168.104.200` from
`bm-cp`):

```mermaid
sequenceDiagram
  participant C as curl on bm-cp
  participant W as bm-w1 (MetalLB speaker)
  participant KP as kube-proxy rules on bm-w1
  participant P as nginx pod (10.244.x.x)
  C->>W: ARP "who has 192.168.104.200?"
  W-->>C: "I do" (L2 announcement)
  C->>KP: TCP :80 to 192.168.104.200
  KP->>P: DNAT to a pod IP (Service endpoints)
  Note over KP,P: if the pod lives on another node,<br/>Calico routes it over the node network
  P-->>C: HTTP 200
```

## How `make bm-up` builds it

```mermaid
flowchart TD
  A["make bm-up"] --> B["bm-vms<br/>limactl create/start x3"]
  B --> C["provision.sh in each VM<br/>swap off, kernel modules,<br/>containerd (systemd cgroups),<br/>kubeadm/kubelet/kubectl 1.35 held"]
  C --> D["bm-init<br/>kubeadm init on bm-cp:<br/>CA + certs, etcd, API server;<br/>copy admin kubeconfig to host"]
  D --> E["bm-join<br/>kubeadm token create<br/>then kubeadm join on bm-w1, bm-w2"]
  E --> F["bm-platform<br/>Calico CRDs, operator, Installation CR<br/>then nodes become Ready"]
  F --> G["metrics-server, MetalLB<br/>+ IPAddressPool / L2Advertisement"]
  G --> H["bm-status<br/>3 nodes Ready"]
```

Tools and what each one does:

| Tool | Runs on | Role |
|---|---|---|
| Lima (`limactl`) | Mac | creates the Ubuntu VMs (Apple Virtualization.framework) and their shared network |
| `provision.sh` | each VM | prepares the OS: swap off, `br_netfilter`, containerd, Kubernetes packages |
| containerd | each VM | pulls images and runs containers; the kubelet drives it |
| kubeadm | each VM | `init` builds the control plane, `join` adds nodes, `upgrade` moves versions |
| kubelet | each VM | node agent: starts the pods the API server assigns |
| kubectl | Mac | talks to the API server through the forwarded port |
| Calico, MetalLB, metrics-server | in the cluster | network, load balancing, metrics (see above) |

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

## Roadmap (planned, not built yet)

```mermaid
flowchart LR
  NOW["Built: kubeadm 1.35<br/>Calico, MetalLB"] --> D2["Day-2 drills<br/>upgrade 1.35 to 1.36,<br/>etcd snapshot/restore,<br/>cert renewal, drain with PDB"]
  D2 --> FAIL["Failure drills<br/>expired cert, NotReady node,<br/>unreachable LB IP, full disk"]
  FAIL --> DS["LangSmith bare-metal infra pass<br/>(langchain-ai/terraform modules/baremetal):<br/>Envoy Gateway, Postgres x2,<br/>Redis, RustFS; budget gate first"]
  DS -. "needs a license" .-> APP["LangSmith app<br/>(Helm pass)"]
```

## Notes

- `provision.sh` holds the kubelet, kubeadm and kubectl packages
  (`apt-mark hold`) so an unattended upgrade never moves the cluster version.
- containerd uses the systemd cgroup driver to match the kubelet.
- The admin kubeconfig carries cluster-admin credentials: it stays local
  (`*.kubeconfig` is gitignored) and is deleted by `make bm-down`.
