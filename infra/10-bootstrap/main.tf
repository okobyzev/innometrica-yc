# Applied once, over the VPN, after phase 1 (k3s is Ready) and after GitLab and the `fleet`
# repository exist. This stack does not install k3s. Cloud-init on the VMs does, and only on
# first boot. Needs the admin kubeconfig copied from k3s-prod (/etc/rancher/k3s/k3s.yaml, server
# rewritten to https://10.10.1.10:6443) and a GitLab deploy key with write access to `fleet`.

terraform {
  required_version = ">= 1.13"

  required_providers {
    flux = {
      source  = "fluxcd/flux"
      version = "~> 1.7"
    }
    yandex = {
      source  = "registry.terraform.io/yandex-cloud/yandex"
      version = "~> 0.244"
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
