#!/usr/bin/env bash
# Install k3s on k3s-d. It joins the cluster created by k3s-prod.
# Run this on the laptop, over the VPN, after 01-install-prod.sh.
# OpenVPN on this host is separate and is not restarted here.

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/config.sh"
script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

echo "Installing k3s on k3s-d (${K3S_D_SSH})."
ssh -o BatchMode=yes "${K3S_D_SSH}" "sudo bash -s" < "${script_dir}/install-node.sh"
