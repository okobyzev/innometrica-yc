#!/usr/bin/env bash
# Install k3s on k3s-prod, the node that creates the etcd cluster.
# Run this on the laptop, over the VPN. Run it before the other two scripts.

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/config.sh"
script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

echo "Installing k3s on k3s-prod (${PROD_SSH})."
ssh -o BatchMode=yes "${PROD_SSH}" "sudo bash -s" < "${script_dir}/install-node.sh"
