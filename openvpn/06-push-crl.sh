#!/usr/bin/env bash
# Copy a new certificate revocation list to k3s-d.
#
# Run this yourself after ./04-revoke-client.sh. This is the script that connects.
# OpenVPN re-reads crl.pem on the next connection, so the service is not restarted.
# Only crl.pem is copied. The CA key stays on this machine.

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

require_ca_outside_repo
require_tools ssh scp
require_ca

if [[ ! -f "${CA_DIR}/crl.pem" ]]; then
  echo "No CRL at ${CA_DIR}/crl.pem" >&2
  exit 1
fi

echo "Copying the CRL to ${VPN_SSH}:${REMOTE_DIR}/crl.pem"
scp "${CA_DIR}/crl.pem" "${VPN_SSH}:~/crl.pem"
ssh "${VPN_SSH}" "sudo install -m 600 -o root -g root ~/crl.pem ${REMOTE_DIR}/crl.pem && rm -f ~/crl.pem && sudo ls -l ${REMOTE_DIR}/crl.pem"

echo "The new CRL is in place. The next connection attempt uses it."
