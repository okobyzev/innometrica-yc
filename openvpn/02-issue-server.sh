#!/usr/bin/env bash
# Issue the OpenVPN server certificate and the tls-crypt-v2 server key.
#
# Run this on this machine, after 01-create-ca.sh. It does not connect to a VM.
# The server certificate CN is vpn-server. The client checks that name.
# The server key has no passphrase, because OpenVPN on k3s-d starts unattended.
# The CA key keeps its passphrase. You will be asked for it.
# A certificate that already has the wrong CN is revoked and replaced.
# The tls-crypt-v2 key is left in place, so existing client profiles stay valid.

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

require_ca_outside_repo
require_tools easyrsa openvpn openssl
require_ca

export EASYRSA_REQ_CN="${SERVER_NAME}"

cert="${CA_DIR}/issued/${SERVER_NAME}.crt"
if [[ -f "${cert}" ]]; then
  cn=$(openssl x509 -in "${cert}" -noout -subject -nameopt multiline | sed -n 's/^ *commonName *= *//p')
  if [[ "${cn}" == "${SERVER_NAME}" ]]; then
    echo "Server certificate already has CN=${SERVER_NAME}."
  else
    echo "Server certificate CN is '${cn}', not ${SERVER_NAME}."
    echo "Revoking it. You will be asked for the CA passphrase."
    easyrsa revoke "${SERVER_NAME}" superseded
    easyrsa gen-crl
    echo "Issuing ${SERVER_NAME} for ${SERVER_DAYS} days."
    easyrsa --days="${SERVER_DAYS}" build-server-full "${SERVER_NAME}" nopass
  fi
else
  echo "Issuing ${SERVER_NAME} for ${SERVER_DAYS} days."
  easyrsa --days="${SERVER_DAYS}" build-server-full "${SERVER_NAME}" nopass
fi

tc_key="${CA_DIR}/private/tls-crypt-v2-server.key"
if [[ -f "${tc_key}" ]]; then
  echo "Keeping the existing tls-crypt-v2 server key."
else
  echo "Generating the tls-crypt-v2 server key."
  openvpn --genkey tls-crypt-v2-server "${tc_key}"
  chmod 600 "${tc_key}"
fi

echo
echo "Server certificate: ${CA_DIR}/issued/${SERVER_NAME}.crt"
echo "Server key:         ${CA_DIR}/private/${SERVER_NAME}.key"
echo "tls-crypt-v2 key:   ${CA_DIR}/private/tls-crypt-v2-server.key"
echo "Next: ./03-issue-client.sh <name>, for example ./03-issue-client.sh oleg-laptop"
