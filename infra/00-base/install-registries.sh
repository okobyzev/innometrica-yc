#!/usr/bin/env bash
# Writes the same registries.yaml that cloud-init installs on a new k3s node.
# Running nodes ignore later user-data changes, so this applies the file and
# restarts k3s one server at a time.
set -euo pipefail
cd "$(dirname "$0")"

if [[ -z "${SOPS_AGE_KEY:-}" ]]; then
  SOPS_AGE_KEY="$(kubectl -n flux-system get secret sops-age -o jsonpath='{.data.age\.agekey}' | base64 -d)"
  export SOPS_AGE_KEY
fi

user="$(sops -d --extract '["username"]' registry-pull.sops.yaml)"
pass="$(sops -d --extract '["password"]' registry-pull.sops.yaml)"
tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
chmod 600 "$tmp"
cat >"$tmp" <<EOF
configs:
  registry.int.innometrica.pro:
    auth:
      username: ${user}
      password: ${pass}
EOF

# Quorum node first, then the workload nodes. k3s reads registries.yaml only at start.
nodes=(10.10.3.10 10.10.2.10 10.10.1.10)
for ip in "${nodes[@]}"; do
  echo "installing registries.yaml on ${ip}"
  scp -q -o BatchMode=yes "$tmp" "ops@${ip}:/tmp/registries.yaml"
  ssh -o BatchMode=yes "ops@${ip}" 'sudo install -m 0600 /tmp/registries.yaml /etc/rancher/k3s/registries.yaml && rm -f /tmp/registries.yaml && sudo systemctl restart k3s'
  for _ in $(seq 1 36); do
    if kubectl get nodes --no-headers 2>/dev/null | awk '$2 != "Ready" { bad=1 } END { exit bad+0 }' \
      && [[ "$(kubectl get nodes --no-headers 2>/dev/null | wc -l | tr -d ' ')" == "3" ]]; then
      break
    fi
    sleep 5
  done
  kubectl get nodes
done
