#!/usr/bin/env bash
# Install GitLab Omnibus on this VM. Run as root, on the gitlab VM.
#
# Cloud-init has already mounted the data disk, added swap, and added the
# gitlab-ce apt repository. This script installs the package and writes
# /etc/gitlab/gitlab.rb. It does not create projects, users, or deploy keys.
#
# A fresh install of the current gitlab-ce package. Set GITLAB_VERSION to pin
# one (the version string only, for example 18.5.1) when restoring a backup:
# a backup restores only onto the same version and edition.
#
# Port 22 stays with the system sshd. GitLab adds the `git` user to it.
# Admin SSH as `ops` stays on port 22.

set -euo pipefail

DATA_MOUNT="${DATA_MOUNT:-/var/opt/gitlab}"
GITLAB_HOST="${GITLAB_HOST:-gitlab.int.innometrica.pro}"
REGISTRY_HOST="${REGISTRY_HOST:-registry.int.innometrica.pro}"
SSL_DIR="/etc/gitlab/ssl"

if [[ "$(id -u)" -ne 0 ]]; then
  echo "Run this script as root." >&2
  exit 1
fi

if [[ "$(hostname)" != "gitlab" ]] && ! hostname -I | grep -qw 10.10.2.20; then
  echo "This is not the gitlab VM (hostname gitlab, address 10.10.2.20)." >&2
  exit 1
fi

# The laptop installer uploads these. Cloud-init writes the same files on a new VM.
# A re-run still installs the receiver when GitLab itself is already up.
if [[ -f /tmp/gitlab-cert-sync/receive-cert.sh && -f /tmp/gitlab-cert-sync/cert-sync.pub ]]; then
  install -m 0755 /tmp/gitlab-cert-sync/receive-cert.sh /usr/local/sbin/gitlab-receive-cert
  mkdir -p /home/ops/.ssh
  line="restrict,command=\"/usr/local/sbin/gitlab-receive-cert\" $(tr -d '\n' < /tmp/gitlab-cert-sync/cert-sync.pub)"
  touch /home/ops/.ssh/authorized_keys
  if ! grep -qxF "$line" /home/ops/.ssh/authorized_keys; then
    printf '%s\n' "$line" >> /home/ops/.ssh/authorized_keys
  fi
  chown -R ops:ops /home/ops/.ssh
  chmod 700 /home/ops/.ssh
  chmod 600 /home/ops/.ssh/authorized_keys
  rm -rf /tmp/gitlab-cert-sync
fi

echo "Mounting the data disk."
mount -a
if ! findmnt -n "${DATA_MOUNT}" >/dev/null; then
  echo "The data disk is not mounted at ${DATA_MOUNT}. Not formatting it." >&2
  exit 1
fi

if ! swapon --show | grep -q .; then
  if [[ -f /swapfile ]]; then
    swapon /swapfile
  else
    echo "No swap. Cloud-init should have created a 3G swap file. Refusing to install into 4 GB without it." >&2
    exit 1
  fi
fi

avail_gb=$(df -BG --output=avail / | tail -1 | tr -dc '0-9')
if [[ "${avail_gb}" -lt 3 ]]; then
  echo "Less than 3 GB free on /. The package installs on the boot disk." >&2
  exit 1
fi

if dpkg -s gitlab-ce >/dev/null 2>&1 && gitlab-ctl status nginx >/dev/null 2>&1; then
  echo "GitLab is already running."
  gitlab-ctl status
  if [[ -f /etc/gitlab/initial_root_password ]]; then
    echo "Initial root password:"
    cat /etc/gitlab/initial_root_password
  fi
  exit 0
fi

if [[ ! -f /etc/apt/sources.list.d/gitlab_gitlab-ce.list ]]; then
  echo "Adding the gitlab-ce apt repository."
  curl -sfL https://packages.gitlab.com/install/repositories/gitlab/gitlab-ce/script.deb.sh | bash
fi

mkdir -p "${SSL_DIR}"
chmod 755 "${SSL_DIR}"
if [[ ! -f "${SSL_DIR}/${GITLAB_HOST}.crt" && ! -f "${SSL_DIR}/${REGISTRY_HOST}.crt" ]]; then
  echo "Writing a temporary self-signed certificate so nginx can listen on 443."
  echo "The gitlab-cert-sync CronJob replaces it with the cert-manager wildcard."
  openssl req -x509 -nodes -days 825 -newkey rsa:2048 \
    -keyout "${SSL_DIR}/${GITLAB_HOST}.key" \
    -out "${SSL_DIR}/${GITLAB_HOST}.crt" \
    -subj "/CN=${GITLAB_HOST}" \
    -addext "subjectAltName=DNS:${GITLAB_HOST},DNS:${REGISTRY_HOST}"
  cp "${SSL_DIR}/${GITLAB_HOST}.crt" "${SSL_DIR}/${REGISTRY_HOST}.crt"
  cp "${SSL_DIR}/${GITLAB_HOST}.key" "${SSL_DIR}/${REGISTRY_HOST}.key"
  chmod 600 "${SSL_DIR}/${GITLAB_HOST}.key" "${SSL_DIR}/${REGISTRY_HOST}.key"
fi
if [[ ! -f "${SSL_DIR}/${GITLAB_HOST}.crt" || ! -f "${SSL_DIR}/${REGISTRY_HOST}.crt" ]]; then
  echo "Need both ${SSL_DIR}/${GITLAB_HOST}.crt and ${SSL_DIR}/${REGISTRY_HOST}.crt." >&2
  exit 1
fi

write_gitlab_rb() {
  echo "Writing /etc/gitlab/gitlab.rb."
  cat > /etc/gitlab/gitlab.rb <<EOF
external_url 'https://${GITLAB_HOST}'
registry_external_url 'https://${REGISTRY_HOST}'
letsencrypt['enable'] = false

registry['enable'] = true

# 4 GB VM. Puma single mode, Sidekiq capped, no bundled Prometheus or KAS.
puma['worker_processes'] = 0
sidekiq['max_concurrency'] = 5
prometheus_monitoring['enable'] = false
gitlab_kas['enable'] = false

gitlab_rails['env'] = { 'MALLOC_CONF' => 'dirty_decay_ms:1000,muzzy_decay_ms:1000' }
gitaly['env'] = {
  'MALLOC_CONF' => 'dirty_decay_ms:1000,muzzy_decay_ms:1000',
  'GITALY_COMMAND_SPAWN_MAX_PARALLEL' => '2'
}
gitlab_rails['gitlab_ssh_host'] = '${GITLAB_HOST}'
EOF
  chmod 600 /etc/gitlab/gitlab.rb
}

if [[ ! -f /etc/gitlab/gitlab.rb ]] || ! grep -q "external_url 'https://${GITLAB_HOST}'" /etc/gitlab/gitlab.rb; then
  write_gitlab_rb
fi

if ! dpkg -s gitlab-ce >/dev/null 2>&1; then
  pkg="gitlab-ce"
  if [[ -n "${GITLAB_VERSION:-}" ]]; then
    pkg="gitlab-ce=${GITLAB_VERSION}-ce.0"
  fi
  echo "Installing ${pkg}. This takes a while on 2 vCPU at 20%."
  export EXTERNAL_URL="https://${GITLAB_HOST}"
  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::="--force-confold" "${pkg}"
fi

# The package can replace gitlab.rb during install. Put our file back before reconfigure.
rewritten=0
if [[ ! -f /etc/gitlab/gitlab.rb ]] || ! grep -q "external_url 'https://${GITLAB_HOST}'" /etc/gitlab/gitlab.rb; then
  write_gitlab_rb
  rewritten=1
fi

if [[ "${rewritten}" -eq 1 ]] || ! gitlab-ctl status nginx >/dev/null 2>&1; then
  echo "Running gitlab-ctl reconfigure."
  gitlab-ctl reconfigure
fi

gitlab-ctl status
echo
echo "GitLab is up."
echo "Web:  https://${GITLAB_HOST}  (self-signed until the wildcard certificate replaces it)"
echo "Git:  ssh://git@${GITLAB_HOST}/<group>/<project>.git"
if [[ -f /etc/gitlab/initial_root_password ]]; then
  echo
  echo "Initial root password (removed automatically after 24 hours):"
  cat /etc/gitlab/initial_root_password
fi
