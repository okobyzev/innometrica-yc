#!/usr/bin/env bash
# Create the OpenVPN certificate authority on this machine.
#
# Run this once, from this directory. It does not connect to a VM.
# You will be asked for a passphrase. Keep that passphrase in the password manager.
# The private key is written to ~/innometrica-openvpn-ca/private/ca.key and stays there.

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

require_ca_outside_repo
require_tools easyrsa

if [[ -f "${CA_DIR}/private/ca.key" ]]; then
  echo "A CA already exists at ${CA_DIR}." >&2
  echo "Leave it. Creating a second one would invalidate every certificate." >&2
  exit 1
fi

echo "CA directory: ${CA_DIR}"
echo "This directory stays on this machine. The CA key is not copied to Yandex Cloud."
echo

easyrsa init-pki
EASYRSA_REQ_CN="Innometrica OpenVPN CA" easyrsa build-ca
easyrsa gen-crl

chmod 700 "${CA_DIR}" "${CA_DIR}/private"

echo
echo "CA certificate: ${CA_DIR}/ca.crt"
echo "CA key:         ${CA_DIR}/private/ca.key"
echo "Next: ./02-issue-server.sh"
