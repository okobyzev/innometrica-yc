#!/usr/bin/env bash
# Issue one OpenVPN client certificate and write a profile for that device.
#
# Usage: ./03-issue-client.sh oleg-laptop
#
# One name per person and device, so one lost laptop can be revoked on its own.
# Run this on this machine. It does not connect to a VM.
# You will be asked for the CA passphrase.
# The profile is written next to the CA, mode 600. Copy that .ovpn file to the device.

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

require_ca_outside_repo
require_tools easyrsa openvpn
require_ca

name="${1:-}"
if [[ ! "${name}" =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,62}$ ]]; then
  echo "Usage: ./03-issue-client.sh <name>" >&2
  echo "The name is the certificate CN, for example oleg-laptop." >&2
  exit 1
fi

if [[ -f "${CA_DIR}/issued/${name}.crt" ]]; then
  echo "A certificate for ${name} already exists." >&2
  exit 1
fi

if [[ ! -f "${CA_DIR}/private/tls-crypt-v2-server.key" ]]; then
  echo "No tls-crypt-v2 server key. Run ./02-issue-server.sh first." >&2
  exit 1
fi

echo "Issuing ${name} for ${CLIENT_DAYS} days."
EASYRSA_REQ_CN="${name}" easyrsa --days="${CLIENT_DAYS}" build-client-full "${name}" nopass

client_tc="${CA_DIR}/private/${name}.tc2"
openvpn --tls-crypt-v2 "${CA_DIR}/private/tls-crypt-v2-server.key" \
  --genkey tls-crypt-v2-client "${client_tc}"
chmod 600 "${client_tc}" "${CA_DIR}/private/${name}.key"

profiles="${CA_DIR}/profiles"
mkdir -p "${profiles}"
chmod 700 "${profiles}"
profile="${profiles}/${name}.ovpn"

umask 077
{
  cat "${SCRIPT_DIR}/client.ovpn"
  echo "<ca>"
  cat "${CA_DIR}/ca.crt"
  echo "</ca>"
  echo "<cert>"
  cat "${CA_DIR}/issued/${name}.crt"
  echo "</cert>"
  echo "<key>"
  cat "${CA_DIR}/private/${name}.key"
  echo "</key>"
  echo "<tls-crypt-v2>"
  cat "${client_tc}"
  echo "</tls-crypt-v2>"
} > "${profile}"

echo
echo "Profile: ${profile}"
echo "Import that file into OpenVPN on the device. Do not commit it."
