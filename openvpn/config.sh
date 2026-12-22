# Settings shared by the scripts in this directory.
# Nothing here is secret. The CA private key is created later, under CA_DIR.

# The CA stays on this machine. Do not point this at a VM or at the git repo.
CA_DIR="${CA_DIR:-${HOME}/innometrica-openvpn-ca}"

# k3s-d. SSH is the break-glass path. OpenVPN listens on the same address, UDP.
VPN_SSH="${VPN_SSH:-ops@153.51.162.42}"
VPN_HOST="${VPN_HOST:-153.51.162.42}"
VPN_PORT="${VPN_PORT:-1194}"

# Certificate name the client checks. Matches verify-x509-name in the .ovpn profile.
SERVER_NAME="vpn-server"

# Where k3s-d cloud-init told OpenVPN to read its files. The CA key is not one of them.
REMOTE_DIR="/etc/openvpn/pki"

# CA 10 years, server 2 years, each client 1 year. The CRL is valid for 1 year.
CA_DAYS=3650
SERVER_DAYS=730
CLIENT_DAYS=365
CRL_DAYS=365
