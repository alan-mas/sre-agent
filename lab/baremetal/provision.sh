#!/usr/bin/env bash
# Prepare one Ubuntu VM as a kubeadm node: kernel settings, containerd and the
# Kubernetes packages for one minor version. Runs as root inside the VM and is
# safe to re-run. Usage: provision.sh <minor>   (e.g. 1.35)
set -euo pipefail
MINOR="${1:?usage: provision.sh <k8s minor, e.g. 1.35>}"

# kubelet refuses to run with swap on (by default).
swapoff -a
sed -i '/\sswap\s/s/^/#/' /etc/fstab

# Pod traffic crosses Linux bridges: load the modules and let iptables see it.
cat >/etc/modules-load.d/k8s.conf <<'EOF'
overlay
br_netfilter
EOF
modprobe overlay
modprobe br_netfilter
cat >/etc/sysctl.d/99-k8s.conf <<'EOF'
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
EOF
sysctl --system >/dev/null

# Container runtime. kubelet and containerd must agree on the cgroup driver
# (systemd); a mismatch makes pods restart in a loop.
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq containerd apt-transport-https ca-certificates curl gpg >/dev/null
mkdir -p /etc/containerd
containerd config default >/etc/containerd/config.toml
sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
systemctl restart containerd
systemctl enable containerd >/dev/null

# Kubernetes packages from the community repo, one repo per minor version.
mkdir -p /etc/apt/keyrings
curl -fsSL "https://pkgs.k8s.io/core:/stable:/v${MINOR}/deb/Release.key" \
  | gpg --dearmor --yes -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v${MINOR}/deb/ /" \
  >/etc/apt/sources.list.d/kubernetes.list
apt-get update -qq
apt-mark unhold kubelet kubeadm kubectl >/dev/null 2>&1 || true
apt-get install -y -qq kubelet kubeadm kubectl >/dev/null
# Hold: an unattended apt upgrade must never move the cluster version.
apt-mark hold kubelet kubeadm kubectl >/dev/null
systemctl enable kubelet >/dev/null
echo "provisioned: $(hostname) kubeadm $(kubeadm version -o short)"
