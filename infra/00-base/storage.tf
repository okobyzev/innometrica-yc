# One bucket and one service account (with its own static key) per writer, so a compromised
# cluster cannot delete GitLab's backups and vice versa. On versioned buckets a delete only adds
# a delete marker, and Object Lock keeps locked versions regardless of the writer's role.

resource "yandex_kms_symmetric_key" "storage" {
  name              = "storage-sse"
  description       = "Server-side encryption of all buckets"
  default_algorithm = "AES_256"
  rotation_period   = var.kms_rotation_period

  # Destroying this key makes every object in every bucket unreadable.
  lifecycle {
    prevent_destroy = true
  }
}

resource "yandex_iam_service_account" "bucket_writer" {
  for_each    = var.buckets
  name        = "s3-${each.value.writer}"
  description = "Writes only to ${var.bucket_prefix}-${each.key}"
}

resource "yandex_iam_service_account_static_access_key" "bucket_writer" {
  for_each           = var.buckets
  service_account_id = yandex_iam_service_account.bucket_writer[each.key].id
  description        = "S3 key for ${var.bucket_prefix}-${each.key}"
}

# Object Storage encrypts and decrypts with KMS on behalf of the caller, so each writer needs the key.
resource "yandex_kms_symmetric_key_iam_member" "bucket_writer" {
  for_each         = var.buckets
  symmetric_key_id = yandex_kms_symmetric_key.storage.id
  role             = "kms.keys.encrypterDecrypter"
  member           = "serviceAccount:${yandex_iam_service_account.bucket_writer[each.key].id}"
}

resource "yandex_storage_bucket" "this" {
  for_each  = var.buckets
  bucket    = "${var.bucket_prefix}-${each.key}"
  folder_id = var.folder_id

  versioning {
    enabled = true
  }

  dynamic "object_lock_configuration" {
    for_each = each.value.object_lock ? [1] : []
    content {
      object_lock_enabled = "Enabled"
      rule {
        default_retention {
          mode = "COMPLIANCE"
          days = var.object_lock_days
        }
      }
    }
  }

  server_side_encryption_configuration {
    rule {
      apply_server_side_encryption_by_default {
        kms_master_key_id = yandex_kms_symmetric_key.storage.id
        sse_algorithm     = "aws:kms"
      }
    }
  }

  dynamic "lifecycle_rule" {
    for_each = each.value.expire
    content {
      id      = "expire-${lifecycle_rule.key == "" ? "all" : trimsuffix(lifecycle_rule.key, "/")}"
      enabled = true
      # The live rules with a prefix already use filter. Rules with an empty prefix
      # (the whole bucket) do not, and adding filter is a change.
      prefix = lifecycle_rule.key == "" ? "" : null
      dynamic "filter" {
        for_each = lifecycle_rule.key == "" ? [] : [lifecycle_rule.key]
        content {
          prefix = filter.value
        }
      }
      expiration {
        days = lifecycle_rule.value
      }
    }
  }

  lifecycle_rule {
    id                                     = "cleanup"
    enabled                                = true
    prefix                                 = ""
    abort_incomplete_multipart_upload_days = 3
    noncurrent_version_expiration {
      days = each.value.object_lock ? var.object_lock_days + 1 : 30
    }
  }

  tags = {
    purpose = each.key
  }

  lifecycle {
    prevent_destroy = true
  }
}

resource "yandex_storage_bucket_iam_binding" "writer" {
  for_each = var.buckets
  bucket   = yandex_storage_bucket.this[each.key].bucket
  role     = each.value.role
  members  = ["serviceAccount:${yandex_iam_service_account.bucket_writer[each.key].id}"]
}
