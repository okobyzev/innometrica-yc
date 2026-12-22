#!/usr/bin/env bash
# Copy the OpenVPN server files to k3s-d and start OpenVPN.
#
# Run this yourself, after 02-issue-server.sh. This is the script that connects.
# It installs server.conf, the sysctl settings and the netfilter table, then five
# PKI files. The CA private key is not among them.
#
#   ca.crt
#   server.crt
#   server.key
#   crl.pem
#   tls-crypt-v2-server.key

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

require_tools ssh scp
require_ca

case "${CA_DIR}" in
  "${REPO_ROOT}" | "${REPO_ROOT}"/*)
    echo "CA_DIR is inside the git repo: ${CA_DIR}" >&2
    echo "The CA private key is not copied. Do not commit this directory." >&2
    ;;
esac

server_crt="${CA_DIR}/issued/${SERVER_NAME}.crt"
server_key="${CA_DIR}/private/${SERVER_NAME}.key"
tc_key="${CA_DIR}/private/tls-crypt-v2-server.key"

for path in "${CA_DIR}/ca.crt" "${server_crt}" "${server_key}" "${CA_DIR}/crl.pem" "${tc_key}"; do
  if [[ ! -f "${path}" ]]; then
    echo "Missing ${path}" >&2
    echo "Run ./01-create-ca.sh and ./02-issue-server.sh first." >&2
    exit 1
  fi
done

upload="openvpn-upload"

echo "Copying server files to ${VPN_SSH}. The CA key stays on this machine."
ssh "${VPN_SSH}" "rm -rf ~/${upload} && mkdir -m 700 ~/${upload}"

scp \
  "${SCRIPT_DIR}/server.conf" \
  "${SCRIPT_DIR}/90-vpn.conf" \
  "${SCRIPT_DIR}/openvpn.nft" \
  "${SCRIPT_DIR}/openvpn-nft.service" \
  "${CA_DIR}/ca.crt" \
  "${server_crt}" \
  "${server_key}" \
  "${CA_DIR}/crl.pem" \
  "${tc_key}" \
  "${VPN_SSH}:~/${upload}/"

# The uploaded server certificate still has its easyrsa filename. Install renames it
# to the path written in server.conf.
ssh "${VPN_SSH}" "set -e
sudo install -m 644 -o root -g root ~/${upload}/90-vpn.conf /etc/sysctl.d/90-vpn.conf
sudo sysctl --system >/dev/null
sudo install -d -m 755 -o root -g root /etc/nftables.d
sudo install -m 644 -o root -g root ~/${upload}/openvpn.nft /etc/nftables.d/openvpn.nft
sudo install -m 644 -o root -g root ~/${upload}/openvpn-nft.service /etc/systemd/system/openvpn-nft.service
sudo systemctl daemon-reload
sudo systemctl enable --now openvpn-nft.service
sudo install -m 644 -o root -g root ~/${upload}/server.conf /etc/openvpn/server/server.conf
sudo install -d -m 700 -o root -g root ${REMOTE_DIR}
sudo install -m 600 -o root -g root ~/${upload}/ca.crt ${REMOTE_DIR}/ca.crt
sudo install -m 600 -o root -g root ~/${upload}/${SERVER_NAME}.crt ${REMOTE_DIR}/server.crt
sudo install -m 600 -o root -g root ~/${upload}/${SERVER_NAME}.key ${REMOTE_DIR}/server.key
sudo install -m 600 -o root -g root ~/${upload}/crl.pem ${REMOTE_DIR}/crl.pem
sudo install -m 600 -o root -g root ~/${upload}/tls-crypt-v2-server.key ${REMOTE_DIR}/tls-crypt-v2-server.key
rm -rf ~/${upload}
sudo systemctl enable --now openvpn-server@server
sudo systemctl --no-pager --lines=20 status openvpn-server@server
echo
echo Files now in ${REMOTE_DIR}:
sudo ls -l ${REMOTE_DIR}
"

echo
echo "OpenVPN is started on ${VPN_HOST}:${VPN_PORT}/udp."
echo "Import the client profile from ./03-issue-client.sh and connect."
