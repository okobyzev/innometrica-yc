#!/usr/bin/env bash
# Install k3s on this VM. Run as root, on the VM.
#
# Cloud-init has already written /etc/rancher/k3s/config.yaml. This script reads
# that file and does not print it. The file holds the cluster token and the
# etcd backup key.
#
# k3s-prod is the node whose config contains cluster-init. The other two servers
# join https://10.10.1.10:6443 and retry for about ten minutes.

set -euo pipefail

K3S_VERSION="v1.35.10+k3s1"
CONFIG="/etc/rancher/k3s/config.yaml"
DATA="/var/lib/rancher/k3s/storage"
ETCD_DB="/var/lib/rancher/k3s/server/db"

if [[ "$(id -u)" -ne 0 ]]; then
  echo "Run this script as root." >&2
  exit 1
fi

if [[ ! -f "${CONFIG}" ]]; then
  echo "Missing ${CONFIG}." >&2
  echo "Cloud-init did not write it. This script does not invent the cluster token." >&2
  exit 1
fi

echo "Mounting the data disk."
mount -a
if ! findmnt -n "${DATA}" >/dev/null; then
  echo "The data disk is not mounted at ${DATA}. Not formatting it." >&2
  exit 1
fi

mkdir -p "${DATA}/etcd-db" "${ETCD_DB}"
if ! findmnt -n "${ETCD_DB}" >/dev/null; then
  mount --bind "${DATA}/etcd-db" "${ETCD_DB}"
fi

if systemctl is-active --quiet k3s; then
  echo "k3s is already running."
  k3s kubectl get nodes
  exit 0
fi

install_once() {
  curl -sfL https://get.k3s.io | INSTALL_K3S_VERSION="${K3S_VERSION}" INSTALL_K3S_EXEC="server" sh -s -
}

if grep -Eq 'cluster-init: true|"cluster-init": true' "${CONFIG}"; then
  echo "This node creates the cluster (${K3S_VERSION})."
  install_once
else
  echo "This node joins https://10.10.1.10:6443."
  joined=0
  for attempt in $(seq 1 30); do
    if install_once; then
      joined=1
      break
    fi
    echo "Join attempt ${attempt} failed. Waiting 20 seconds."
    sleep 20
  done
  if [[ "${joined}" -ne 1 ]]; then
    echo "k3s-prod did not accept this node." >&2
    exit 1
  fi
fi

k3s kubectl get nodes
