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

  # Settings in backend.hcl (`terraform init -backend-config=backend.hcl`).
  # The S3 backend signs with the s3-tfstate static key from 00-state
  # (AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY). API calls use YC_TOKEN.
  backend "s3" {}
}

provider "yandex" {
  cloud_id  = var.cloud_id
  folder_id = var.folder_id
  zone      = var.default_zone
}
