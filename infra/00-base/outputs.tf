output "public_ips" {
  description = "Static public IPs. Public hosts point at the k3s server; k3s-nonprod is the recovery fallback; .ovpn profiles use the vpn VM."
  value       = local.public_ip
}

output "private_ips" {
  value = { for k, v in var.vms : k => v.ip }
}

output "manual_dns_records" {
  description = "Records to add by hand in the public zone."
  value = concat(
    [for h in var.public_hosts : "${h}.${var.public_domain}.  ${var.dns_ttl}  A  ${local.public_ip[local.server_name]}"],
    ["_acme-challenge.${var.internal_domain}.  CNAME  <challenge zone, see plan section 9>"],
  )
}

output "buckets" {
  value = { for k, b in yandex_storage_bucket.this : k => b.bucket }
}

# Copied into SOPS-encrypted Secrets in the fleet repo (velero, loki, mysql-backup, reports)
# and into gitlab.rb / the PKI backup script on the gitlab VM. Read with `tofu output -json bucket_keys`.
output "bucket_keys" {
  sensitive = true
  value = {
    for k, key in yandex_iam_service_account_static_access_key.bucket_writer : k => {
      access_key = key.access_key
      secret_key = key.secret_key
    }
  }
}

output "k3s_token" {
  sensitive = true
  value     = random_password.k3s_token.result
}
