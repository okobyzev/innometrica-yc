#!/usr/bin/env bash
# Revoke one client certificate and write a new certificate revocation list.
#
# Usage: ./04-revoke-client.sh oleg-laptop
#
# Run this on this machine. You will be asked for the CA passphrase.
# OpenVPN on k3s-d keeps accepting the old certificate until the new CRL is copied.
# After this script finishes, run ./06-push-crl.sh.

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

require_ca_outside_repo
require_tools easyrsa
require_ca

name="${1:-}"
if [[ ! "${name}" =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,62}$ ]]; then
  echo "Usage: ./04-revoke-client.sh <name>" >&2
  exit 1
fi

if [[ ! -f "${CA_DIR}/issued/${name}.crt" ]]; then
  echo "No certificate for ${name} under ${CA_DIR}/issued." >&2
  exit 1
fi

echo "Revoking ${name}."
easyrsa revoke "${name}"
easyrsa gen-crl

echo
echo "New CRL: ${CA_DIR}/crl.pem"
echo "It is valid for ${CRL_DAYS} days. An expired CRL locks out every client."
echo "Next: ./06-push-crl.sh"
