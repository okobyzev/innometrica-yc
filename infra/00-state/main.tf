# One-time stack: the bucket that holds the state of every other stack.
# Applied once with local state; keep terraform.tfstate of this stack in the
# password manager (it holds the static key of the terraform service account).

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
variable "terraform_roles" {
  type    = list(string)
  default = ["compute.admin", "vpc.admin", "storage.admin", "iam.serviceAccounts.admin", "kms.admin", "resource-manager.viewer"]
}

provider "yandex" {
  cloud_id  = var.cloud_id
  folder_id = var.folder_id
  zone      = var.zone
}

# Service account used by admins to run `tofu plan/apply` for 00-base and 10-bootstrap.
resource "yandex_iam_service_account" "terraform" {
  name        = "terraform"
  description = "Runs Terraform/OpenTofu for innometrica infra (admins only, over VPN)"
}

resource "yandex_resourcemanager_folder_iam_member" "terraform" {
  for_each  = toset(var.terraform_roles)
  folder_id = var.folder_id
  role      = each.value
  member    = "serviceAccount:${yandex_iam_service_account.terraform.id}"
}

resource "yandex_iam_service_account_static_access_key" "terraform" {
  service_account_id = yandex_iam_service_account.terraform.id
  description        = "S3 backend access for Terraform state"
}

resource "yandex_storage_bucket" "tfstate" {
  bucket     = "${var.bucket_prefix}-tfstate"
  folder_id  = var.folder_id
  access_key = yandex_iam_service_account_static_access_key.terraform.access_key
  secret_key = yandex_iam_service_account_static_access_key.terraform.secret_key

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

  depends_on = [yandex_resourcemanager_folder_iam_member.terraform]

  lifecycle {
    prevent_destroy = true
  }
}

output "tfstate_bucket" {
  value = yandex_storage_bucket.tfstate.bucket
}

output "terraform_access_key" {
  value     = yandex_iam_service_account_static_access_key.terraform.access_key
  sensitive = true
}

output "terraform_secret_key" {
  value     = yandex_iam_service_account_static_access_key.terraform.secret_key
  sensitive = true
}

output "terraform_service_account_id" {
  value = yandex_iam_service_account.terraform.id
}
