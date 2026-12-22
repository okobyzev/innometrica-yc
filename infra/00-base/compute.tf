data "yandex_compute_image" "ubuntu" {
  family = var.image_family
}

resource "random_password" "k3s_token" {
  length  = 48
  special = false
}

locals {
  public_ip = { for k, a in yandex_vpc_address.public : k => a.external_ipv4_address[0].address }

  etcd_s3 = {
    "etcd-s3"            = true
    "etcd-s3-endpoint"   = var.s3.endpoint
    "etcd-s3-region"     = var.s3.region
    "etcd-s3-bucket"     = yandex_storage_bucket.this["etcd"].bucket
    "etcd-s3-folder"     = local.server_name
    "etcd-s3-access-key" = yandex_iam_service_account_static_access_key.bucket_writer["etcd"].access_key
    "etcd-s3-secret-key" = yandex_iam_service_account_static_access_key.bucket_writer["etcd"].secret_key
  }

  k3s_server_raw = {
    for k, v in var.vms : k => merge({
      "cluster-init"                = v.cluster_init ? true : null
      "server"                      = v.cluster_init ? null : "https://${var.vms[local.server_name].ip}:6443"
      "token"                       = random_password.k3s_token.result
      "node-ip"                     = v.ip
      "node-external-ip"            = contains(v.security_groups, "web") ? lookup(local.public_ip, k, null) : null
      # k3s otherwise advertises node-external-ip, which VPC nodes cannot reach on 6443.
      "advertise-address"           = v.ip
      "cluster-cidr"                = var.k3s.cluster_cidr
      "service-cidr"                = var.k3s.service_cidr
      "tls-san"                     = concat(["k3s.${var.internal_domain}", v.ip], contains(v.security_groups, "web") ? compact([lookup(local.public_ip, k, "")]) : [])
      "write-kubeconfig-mode"       = "0600"
      "secrets-encryption"          = true
      "node-label"                  = v.k3s_labels
      "node-taint"                  = v.k3s_taints
      "kubelet-arg"                 = v.kubelet_args != null ? v.kubelet_args : var.k3s.kubelet_args
      "etcd-snapshot-schedule-cron" = var.k3s.etcd_snapshot_cron
      "etcd-snapshot-retention"     = var.k3s.etcd_snapshot_retention
    }, local.etcd_s3) if v.role == "k3s-server"
  }

  k3s_agent_raw = {
    for k, v in var.vms : k => {
      "server"      = "https://${local.server.ip}:6443"
      "token"       = random_password.k3s_token.result
      "node-ip"     = v.ip
      "node-label"  = v.k3s_labels
      "node-taint"  = v.k3s_taints
      "kubelet-arg" = var.k3s.kubelet_args
    } if v.role == "k3s-agent"
  }

  # Drop unset keys (no public IP, no taints) instead of writing `null` / `[]` into config.yaml.
  k3s_config = merge(
    { for k, c in local.k3s_server_raw : k => yamlencode({ for key, val in c : key => val if val != null && try(length(val) > 0, true) }) },
    { for k, c in local.k3s_agent_raw : k => yamlencode({ for key, val in c : key => val if val != null && try(length(val) > 0, true) }) },
  )

  cloud_init_common = {
    ssh_keys        = var.admin_ssh_keys
    internal_domain = var.internal_domain
    resolver_ip     = local.vpn_vm.ip
  }

  user_data = {
    for k, v in var.vms : k => (
      startswith(v.role, "k3s-") ? templatefile("${path.module}/templates/k3s-node.yaml.tftpl", merge(local.cloud_init_common, {
        hostname        = k
        k3s_exec        = v.role == "k3s-server" ? "server" : "agent"
        k3s_config      = local.k3s_config[k]
        k3s_version     = var.k3s.version
        cluster_cidr    = var.k3s.cluster_cidr
        cluster_init    = v.cluster_init
        data_mount      = v.data_disk_gb > 0 ? v.data_mount : ""
        etcd_on_data    = v.role == "k3s-server"
        vpn             = v.vpn
        vpc_cidr        = var.vpc_cidr
        vpn_client_cidr = var.vpn.client_cidr
        vpn_port        = var.vpn.port
        vpn_ip          = v.ip
        vpc_resolver    = cidrhost(var.subnets[v.subnet].cidr, 2)
        dns_hosts       = { for name, vm in var.internal_hosts : name => var.vms[vm].ip }
        # k3s reads this before the first image pull. The registry certificate is Let's Encrypt.
        registries_yaml = yamlencode({
          configs = {
            "registry.${var.internal_domain}" = {
              auth = {
                username = var.registry_pull.username
                password = var.registry_pull.password
              }
            }
          }
        })
      })) :
      v.role == "gitlab" ? templatefile("${path.module}/templates/gitlab.yaml.tftpl", merge(local.cloud_init_common, {
        hostname         = k
        data_mount       = v.data_mount
        swap_size        = var.gitlab_swap
        receive_cert_b64 = base64encode(file("${path.module}/../../gitlab/receive-cert.sh"))
        cert_sync_pub    = trimspace(file("${path.module}/../../gitlab/cert-sync.pub"))
      })) :
      templatefile("${path.module}/templates/vpn.yaml.tftpl", merge(local.cloud_init_common, {
        hostname        = k
        vpc_cidr        = var.vpc_cidr
        vpn_client_cidr = var.vpn.client_cidr
        vpn_port        = var.vpn.port
        vpn_ip          = v.ip
        vpc_resolver    = cidrhost(var.subnets[v.subnet].cidr, 2)
        dns_hosts       = { for name, vm in var.internal_hosts : name => var.vms[vm].ip }
      }))
    )
  }

  data_disks = { for k, v in var.vms : k => v if v.data_disk_gb > 0 }
}

# Separate data disks survive `tofu apply -replace` of their VM (an in-zone rebuild keeps the data).
resource "yandex_compute_disk" "data" {
  for_each = local.data_disks
  name     = "${each.key}-data"
  zone     = var.subnets[each.value.subnet].zone
  type     = coalesce(each.value.data_disk_type, var.disk_type)
  size     = each.value.data_disk_gb

  lifecycle {
    prevent_destroy = true
  }
}

resource "yandex_compute_instance" "vm" {
  for_each    = var.vms
  name        = each.key
  hostname    = each.key
  zone        = var.subnets[each.value.subnet].zone
  platform_id = var.platform_id

  allow_stopping_for_update = true

  resources {
    cores         = each.value.cores
    memory        = each.value.memory
    core_fraction = each.value.core_fraction
  }

  boot_disk {
    initialize_params {
      image_id = data.yandex_compute_image.ubuntu.id
      type     = var.disk_type
      size     = each.value.boot_disk_gb
    }
  }

  dynamic "secondary_disk" {
    for_each = each.value.data_disk_gb > 0 ? [yandex_compute_disk.data[each.key].id] : []
    content {
      disk_id     = secondary_disk.value
      device_name = "data"
      auto_delete = false
    }
  }

  network_interface {
    subnet_id          = yandex_vpc_subnet.main[each.value.subnet].id
    ip_address         = each.value.ip
    nat                = each.value.public_ip
    nat_ip_address     = lookup(local.public_ip, each.key, null)
    security_group_ids = [for sg in each.value.security_groups : local.security_group_ids[sg]]
  }

  metadata = {
    user-data          = local.user_data[each.key]
    serial-port-enable = "1"
  }

  lifecycle {
    # A new Ubuntu image or edited cloud-init must not silently rebuild a running node;
    # rebuilds are explicit (`tofu apply -replace=...`).
    ignore_changes = [boot_disk[0].initialize_params[0].image_id, metadata["user-data"]]

    precondition {
      condition     = sum([for v in var.vms : v.memory]) <= var.ram_budget_gb && sum([for v in var.vms : v.cores]) <= var.vcpu_budget
      error_message = "var.vms exceeds the RAM (ram_budget_gb) or vCPU (vcpu_budget) budget."
    }
  }
}

resource "yandex_compute_snapshot_schedule" "data" {
  name = "data-disks-daily"

  schedule_policy {
    expression = var.data_snapshots.cron
  }

  snapshot_count = var.data_snapshots.count

  snapshot_spec {
    description = "daily crash-consistent snapshot (extra layer; S3 backups are the real ones)"
  }

  disk_ids = [for d in yandex_compute_disk.data : d.id]
}
