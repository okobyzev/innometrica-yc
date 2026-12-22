# GitLab VM. Nothing here is secret.

SSH_USER="${SSH_USER:-ops}"
GITLAB_SSH="${GITLAB_SSH:-${SSH_USER}@10.10.2.20}"
GITLAB_HOST="${GITLAB_HOST:-gitlab.int.innometrica.pro}"
REGISTRY_HOST="${REGISTRY_HOST:-registry.int.innometrica.pro}"
DATA_MOUNT="${DATA_MOUNT:-/var/opt/gitlab}"
