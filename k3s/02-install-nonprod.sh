#!/usr/bin/env bash
# Install k3s on k3s-nonprod. It joins the cluster created by k3s-prod.
# Run this on the laptop, over the VPN, after 01-install-prod.sh.

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/config.sh"
script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

echo "Installing k3s on k3s-nonprod (${NONPROD_SSH})."
ssh -o BatchMode=yes "${NONPROD_SSH}" "sudo bash -s" < "${script_dir}/install-node.sh"
