# Hosts for the k3s install scripts. Nothing here is secret.
# The cluster token stays in /etc/rancher/k3s/config.yaml on each VM.

SSH_USER="${SSH_USER:-ops}"
PROD_SSH="${PROD_SSH:-${SSH_USER}@10.10.1.10}"
NONPROD_SSH="${NONPROD_SSH:-${SSH_USER}@10.10.2.10}"
K3S_D_SSH="${K3S_D_SSH:-${SSH_USER}@10.10.3.10}"
