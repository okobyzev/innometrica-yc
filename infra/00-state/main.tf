# One-time stack: the versioned state bucket and the service account that writes it.
# The operator account already exists; its IAM token is in YC_TOKEN. This stack does not
# create that account. It does create s3-tfstate and a static key, because the S3 backend
# cannot sign with an IAM token. Applied once with local state; keep this stack's
# terraform.tfstate in the password manager (it holds the static key).

terraform {
  required_version = ">= 1.10"
  required_providers {
    yandex = {
      source  = "registry.terraform.io/yandex-cloud/yandex"
      version = "~> 0.244"
    }
  }
}

variable "cloud_id" { type = string }
variable "folder_id" { type = string }
variable "bucket_prefix" {
  type    = string
  default = "innometrica"
}
variable "zone" {
  type    = string
  default = "ru-central1-a"
}
variable "state_version_retention_days" {
  type    = number
  default = 90
}

provider "yandex" {
  cloud_id  = var.cloud_id
  folder_id = var.folder_id
  zone      = var.zone
}

resource "yandex_iam_service_account" "tfstate" {
  name        = "s3-tfstate"
  description = "Administers the Terraform state bucket, including versioning"
}

# Versioning is a bucket setting. storage.editor cannot change it, and a binding
# on the bucket cannot exist before the bucket does, so the role is on the folder.
resource "yandex_resourcemanager_folder_iam_member" "tfstate" {
  folder_id = var.folder_id
  role      = "storage.admin"
  member    = "serviceAccount:${yandex_iam_service_account.tfstate.id}"
}

resource "yandex_iam_service_account_static_access_key" "tfstate" {
  service_account_id = yandex_iam_service_account.tfstate.id
  description        = "S3 key for ${var.bucket_prefix}-tfstate"
}

resource "yandex_storage_bucket" "tfstate" {
  bucket     = "${var.bucket_prefix}-tfstate"
  folder_id  = var.folder_id
  access_key = yandex_iam_service_account_static_access_key.tfstate.access_key
  secret_key = yandex_iam_service_account_static_access_key.tfstate.secret_key

  depends_on = [yandex_resourcemanager_folder_iam_member.tfstate]

  versioning {
    enabled = true
  }

  lifecycle_rule {
    id      = "old-state-versions"
    enabled = true
    noncurrent_version_expiration {
      days = var.state_version_retention_days
    }
  }

  lifecycle {
    prevent_destroy = true
  }
}

resource "yandex_storage_bucket_iam_binding" "tfstate" {
  bucket  = yandex_storage_bucket.tfstate.bucket
  role    = "storage.admin"
  members = ["serviceAccount:${yandex_iam_service_account.tfstate.id}"]
}

output "tfstate_bucket" {
  value = yandex_storage_bucket.tfstate.bucket
}

output "state_access_key" {
  value     = yandex_iam_service_account_static_access_key.tfstate.access_key
  sensitive = true
}

output "state_secret_key" {
  value     = yandex_iam_service_account_static_access_key.tfstate.secret_key
  sensitive = true
}
