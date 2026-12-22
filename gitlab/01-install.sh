#!/usr/bin/env bash
# Install GitLab on the gitlab VM.
# Run this on the laptop, over the VPN. It does not create a project or a deploy key.
set -euo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/config.sh"
script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

echo "Installing GitLab on ${GITLAB_SSH}."
echo "Repositories and deploy keys are left for you."
ssh -o BatchMode=yes "${GITLAB_SSH}" "mkdir -p /tmp/gitlab-cert-sync"
scp -o BatchMode=yes \
  "${script_dir}/receive-cert.sh" \
  "${script_dir}/cert-sync.pub" \
  "${GITLAB_SSH}:/tmp/gitlab-cert-sync/"
ssh -o BatchMode=yes "${GITLAB_SSH}" "sudo DATA_MOUNT=${DATA_MOUNT} GITLAB_HOST=${GITLAB_HOST} REGISTRY_HOST=${REGISTRY_HOST} GITLAB_VERSION=${GITLAB_VERSION:-} bash -s" < "${script_dir}/install-on-vm.sh"
