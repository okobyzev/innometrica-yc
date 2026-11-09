terraform {
  required_version = ">= 1.10"

  required_providers {
    yandex = {
      source  = "registry.terraform.io/yandex-cloud/yandex"
      version = "~> 0.244"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
  }

  # Settings in backend.hcl (`tofu init -backend-config=backend.hcl`); keys come from
  # AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY (the terraform service account's static key).
  backend "s3" {}
}

provider "yandex" {
  cloud_id                 = var.cloud_id
  folder_id                = var.folder_id
  zone                     = var.default_zone
  service_account_key_file = var.service_account_key_file
}
