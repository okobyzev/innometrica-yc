# Applied once, over the VPN, after GitLab is up and the `fleet` repository exists (phase 2).
# Needs the k3s admin kubeconfig from k3s-prod (/etc/rancher/k3s/k3s.yaml, server rewritten to
# https://k3s.int.innometrica.pro:6443) and a GitLab deploy key with write access to `fleet`.

terraform {
  required_version = ">= 1.10"

  required_providers {
    flux = {
      source  = "fluxcd/flux"
      version = "~> 1.7"
    }
  }

  # Settings in backend.hcl (`tofu init -backend-config=backend.hcl`).
  backend "s3" {}
}

variable "kubeconfig_path" {
  type    = string
  default = "~/.kube/innometrica-prod.yaml"
}

variable "fleet_repo_url" {
  type    = string
  default = "ssh://git@gitlab.int.innometrica.pro/infra/fleet.git"
}

variable "fleet_deploy_key_path" {
  description = "Private SSH key of the `fleet` deploy key (write access)."
  type        = string
}

provider "flux" {
  kubernetes = {
    config_path = var.kubeconfig_path
  }
  git = {
    url    = var.fleet_repo_url
    branch = "main"
    ssh = {
      username    = "git"
      private_key = file(var.fleet_deploy_key_path)
    }
  }
}

resource "flux_bootstrap_git" "prod" {
  path               = "clusters/prod"
  components_extra   = ["image-reflector-controller", "image-automation-controller"]
  embedded_manifests = true
}
