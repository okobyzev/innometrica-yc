# Helpers for the scripts in this directory. Each script sources this file.

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=config.sh
source "${SCRIPT_DIR}/config.sh"

REPO_ROOT=$(cd "${SCRIPT_DIR}/.." && pwd)

# A CA directory inside the repo would be one commit away from the cloud.
require_ca_outside_repo() {
  case "${CA_DIR}" in
    "${REPO_ROOT}" | "${REPO_ROOT}"/*)
      echo "CA_DIR is inside the git repo: ${CA_DIR}" >&2
      echo "Leave it at the default, ${HOME}/innometrica-openvpn-ca." >&2
      exit 1
      ;;
  esac
}

require_tools() {
  local missing=0
  local cmd
  for cmd in "$@"; do
    if ! command -v "${cmd}" >/dev/null 2>&1; then
      echo "Missing command: ${cmd}" >&2
      missing=1
    fi
  done
  if [[ "${missing}" -ne 0 ]]; then
    echo "Install them first. On this Mac: brew install easy-rsa openvpn" >&2
    exit 1
  fi
}

require_ca() {
  if [[ ! -f "${CA_DIR}/private/ca.key" ]]; then
    echo "No CA key at ${CA_DIR}/private/ca.key" >&2
    echo "Run ./01-create-ca.sh first." >&2
    exit 1
  fi
}

# easyrsa reads these from the environment. EASYRSA_BATCH skips the "type yes"
# prompts. OpenSSL still asks for the CA passphrase, and that prompt stays.
export EASYRSA_PKI="${CA_DIR}"
export EASYRSA_BATCH=1
export EASYRSA_CA_EXPIRE="${CA_DAYS}"
export EASYRSA_CRL_DAYS="${CRL_DAYS}"
# Do not set EASYRSA_REQ_CN here. easy-rsa uses it as the certificate CN,
# so a value meant for the CA would also be written on the server certificate.
unset EASYRSA_REQ_CN
