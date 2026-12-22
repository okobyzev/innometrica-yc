#!/bin/bash
# Install the cert-manager wildcard onto GitLab nginx.
# Reads a tar of tls.crt and tls.key on stdin. Installed as a forced command
# for the cert-sync key, so that key cannot open a shell.
set -euo pipefail

if [[ "$(id -u)" -ne 0 && -z "${RECEIVE_CERT_NO_SUDO:-}" ]]; then
  exec sudo -n "$0"
fi

SSL_DIR="${SSL_DIR:-/etc/gitlab/ssl}"
GITLAB_HOST="${GITLAB_HOST:-gitlab.int.innometrica.pro}"
REGISTRY_HOST="${REGISTRY_HOST:-registry.int.innometrica.pro}"
GITLAB_CTL="${GITLAB_CTL:-gitlab-ctl}"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
tar -xf - -C "$work" tls.crt tls.key

crt="${work}/tls.crt"
key="${work}/tls.key"
if [[ ! -s "$crt" || ! -s "$key" ]]; then
  echo "receive-cert: tls.crt and tls.key are required" >&2
  exit 1
fi

openssl x509 -in "$crt" -noout >/dev/null
openssl pkey -in "$key" -noout >/dev/null
cert_pub=$(openssl x509 -in "$crt" -pubkey -noout)
key_pub=$(openssl pkey -in "$key" -pubout 2>/dev/null || true)
if [[ -z "$cert_pub" || "$cert_pub" != "$key_pub" ]]; then
  echo "receive-cert: key does not match certificate" >&2
  exit 1
fi

san=$(openssl x509 -in "$crt" -noout -ext subjectAltName 2>/dev/null || true)
if ! grep -Fq "DNS:*.int.innometrica.pro" <<<"$san" \
  && ! { grep -Fq "DNS:${GITLAB_HOST}" <<<"$san" && grep -Fq "DNS:${REGISTRY_HOST}" <<<"$san"; }; then
  echo "receive-cert: certificate is not for ${GITLAB_HOST}" >&2
  exit 1
fi

fingerprint() { openssl dgst -sha256 "$1" | awk '{print $NF}'; }
stamp="${SSL_DIR}/.synced"
new="$(fingerprint "$crt") $(fingerprint "$key")"
if [[ -f "$stamp" ]] && [[ "$(cat "$stamp")" == "$new" ]]; then
  exit 0
fi

install -d -m 0755 "$SSL_DIR"
for host in "$GITLAB_HOST" "$REGISTRY_HOST"; do
  install -m 0644 "$crt" "${SSL_DIR}/${host}.crt"
  install -m 0600 "$key" "${SSL_DIR}/${host}.key"
done

if command -v "$GITLAB_CTL" >/dev/null 2>&1; then
  "$GITLAB_CTL" hup nginx
  "$GITLAB_CTL" hup registry
fi
printf '%s\n' "$new" >"$stamp"
