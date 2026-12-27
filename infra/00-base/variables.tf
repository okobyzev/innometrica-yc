# Every address, size and setting of the layout lives here; the other files only derive from it.

# --- Cloud -------------------------------------------------------------------------------------

variable "cloud_id" {
  type = string
}

variable "folder_id" {
  type = string
}

variable "default_zone" {
  type    = string
  default = "ru-central1-a"
}

variable "image_family" {
  type    = string
  default = "ubuntu-2404-lts"
}

variable "platform_id" {
  type    = string
  default = "standard-v3"
}

# --- Network -----------------------------------------------------------------------------------

variable "network_name" {
  type    = string
  default = "innometrica"
}

variable "vpc_cidr" {
  description = "Aggregate of all subnets; pushed to VPN clients and allowed by the internal security group."
  type        = string
  default     = "10.10.0.0/16"
}

variable "subnets" {
  description = "One subnet per availability zone. Keys are referenced by vms[*].subnet."
  type = map(object({
    zone = string
    cidr = string
  }))
  default = {
    a = { zone = "ru-central1-a", cidr = "10.10.1.0/24" }
    e = { zone = "ru-central1-e", cidr = "10.10.2.0/24" }
    d = { zone = "ru-central1-d", cidr = "10.10.3.0/24" }
  }
}

variable "vpn" {
  type = object({
    client_cidr = string
    port        = number
  })
  default = {
    client_cidr = "10.8.0.0/24"
    port        = 1194
  }
}

variable "public_web_ports" {
  type    = list(number)
  default = [80, 443]
}

variable "breakglass_ssh_cidrs" {
  description = "Fixed admin IPs allowed to SSH to the vpn VM when OpenVPN is broken."
  type        = list(string)
  default     = []
}

# --- VMs ---------------------------------------------------------------------------------------

# Allowed sizes on standard-v3: at core_fraction 100, an even vCPU count and 1-16 GB per vCPU in
# whole GB; at 20 or 50, 2 or 4 vCPUs and 0.5-4 GB per vCPU in 0.5 GB steps.
variable "vms" {
  description = <<-EOT
    role: k3s-server | k3s-agent | gitlab. One k3s-server in each zone (etcd quorum).
    cluster_init: the first server. The other servers join it.
    vpn: OpenVPN and dnsmasq run on this VM. Exactly one, and it is a k3s server.
    public_ip: reserve a static public IP (zonal, so it follows the VM only within its zone).
    security_groups: any of internal, web, vpn.
  EOT
  type = map(object({
    role            = string
    subnet          = string
    ip              = string
    cores           = number
    memory          = number
    core_fraction   = number
    boot_disk_gb    = number
    data_disk_gb    = number
    data_disk_type  = optional(string)
    data_mount      = optional(string, "")
    public_ip       = bool
    security_groups = list(string)
    cluster_init    = optional(bool, false)
    vpn             = optional(bool, false)
    kubelet_args    = optional(list(string))
    k3s_labels      = optional(list(string), [])
    k3s_taints      = optional(list(string), [])
  }))
  default = {
    k3s-prod = {
      role       = "k3s-server", subnet = "a", ip = "10.10.1.10"
      cores      = 6, memory = 12, core_fraction = 100, boot_disk_gb = 20, data_disk_gb = 16
      data_disk_type = "network-ssd"
      data_mount     = "/var/lib/rancher/k3s/storage"
      public_ip    = true, security_groups = ["internal", "web"]
      cluster_init = true
      k3s_labels   = ["tier=prod", "svccontroller.k3s.cattle.io/enablelb=true"]
    }
    # Staging, MySQL standby and CI. Also an etcd voter. No public address: reach it through the VPN.
    # Container images and the BuildKit cache sit on the boot disk, hence its size.
    # No taint: k3s-prod and k3s-nonprod are both schedulable. CI, dumps and the
    # MySQL standby still select tier=nonprod.
    k3s-nonprod = {
      role       = "k3s-server", subnet = "e", ip = "10.10.2.10"
      cores      = 6, memory = 12, core_fraction = 100, boot_disk_gb = 80, data_disk_gb = 16
      data_disk_type = "network-ssd"
      data_mount     = "/var/lib/rancher/k3s/storage"
      public_ip  = false, security_groups = ["internal"]
      k3s_labels = ["tier=nonprod"]
    }
    gitlab = {
      role       = "gitlab", subnet = "e", ip = "10.10.2.20"
      cores      = 2, memory = 4, core_fraction = 20, boot_disk_gb = 30, data_disk_gb = 80
      data_disk_type = "network-hdd"
      data_mount     = "/var/opt/gitlab"
      public_ip  = false, security_groups = ["internal"]
    }
    # Third etcd voter. OpenVPN runs on this host, not in the cluster, so the VPN stays up
    # when k3s does not. Tainted so the only pods here are ones that tolerate it (none do).
    k3s-d = {
      role       = "k3s-server", subnet = "d", ip = "10.10.3.10"
      cores      = 2, memory = 2, core_fraction = 50, boot_disk_gb = 15, data_disk_gb = 8
      data_disk_type = "network-ssd"
      data_mount     = "/var/lib/rancher/k3s/storage"
      public_ip      = true, security_groups = ["internal", "vpn"], vpn = true
      kubelet_args   = ["kube-reserved=cpu=100m,memory=256Mi", "system-reserved=cpu=100m,memory=256Mi", "eviction-hard=memory.available<100Mi,nodefs.available<10%"]
      k3s_labels     = ["tier=quorum"], k3s_taints = ["dedicated=quorum:NoSchedule"]
    }
  }

  validation {
    condition     = length([for v in var.vms : v if v.role == "k3s-server"]) == 3 && length(distinct([for v in var.vms : v.subnet if v.role == "k3s-server"])) == 3
    error_message = "etcd quorum needs three k3s-servers, each in a different zone."
  }
  validation {
    condition     = length([for v in var.vms : v if v.cluster_init]) == 1 && one([for v in var.vms : v.role if v.cluster_init]) == "k3s-server"
    error_message = "Exactly one k3s-server must set cluster_init."
  }
  validation {
    condition     = length([for v in var.vms : v if v.vpn]) == 1 && one([for v in var.vms : v.role if v.vpn]) == "k3s-server"
    error_message = "OpenVPN must run on exactly one k3s-server."
  }
}

variable "ram_budget_gb" {
  description = "Hard limit on the total RAM of all VMs; plan fails if var.vms exceeds it."
  type        = number
  default     = 30
}

variable "vcpu_budget" {
  description = "Hard limit on the total vCPUs of all VMs; plan fails if var.vms exceeds it."
  type        = number
  default     = 16
}

variable "disk_type" {
  description = "Boot disk type. Data disks set data_disk_type when they differ."
  type        = string
  default     = "network-hdd"
}

variable "gitlab_swap" {
  type    = string
  default = "3G"
}

variable "admin_ssh_keys" {
  description = "Public SSH keys for the `ops` user on every VM."
  type        = list(string)
}

variable "data_snapshots" {
  description = "Daily crash-consistent snapshots of every data disk (an extra layer; S3 backups are the real ones)."
  type = object({
    cron  = string
    count = number
  })
  default = {
    cron  = "0 2 * * *"
    count = 7
  }
}

# --- DNS ---------------------------------------------------------------------------------------

variable "public_domain" {
  type    = string
  default = "innometrica.pro"
}

variable "public_hosts" {
  description = "Public A records (added by hand) pointing at the k3s-server's static IP."
  type        = list(string)
  default     = ["app", "api", "po"]
}

variable "dns_ttl" {
  type    = number
  default = 300
}

variable "internal_domain" {
  type    = string
  default = "int.innometrica.pro"
}

variable "internal_hosts" {
  description = "Names under internal_domain served by dnsmasq on the vpn VM, mapped to the VM that answers them."
  type        = map(string)
  default = {
    gitlab      = "gitlab"
    registry    = "gitlab"
    k3s         = "k3s-prod"
    grafana     = "k3s-prod"
    staging-api = "k3s-prod"
  }
}

# --- k3s ---------------------------------------------------------------------------------------

variable "registry_pull" {
  description = "Read-only GitLab deploy token written to /etc/rancher/k3s/registries.yaml on every k3s node. Supply it from registry-pull.sops.yaml; do not put the password in Git."
  type = object({
    username = string
    password = string
  })
  sensitive = true
}

variable "k3s" {
  type = object({
    version                 = string
    cluster_cidr            = string
    service_cidr            = string
    kubelet_args            = list(string)
    etcd_snapshot_cron      = string
    etcd_snapshot_retention = number
  })
  default = {
    version      = "v1.35.10+k3s1"
    cluster_cidr = "10.42.0.0/16"
    service_cidr = "10.43.0.0/16"
    kubelet_args = [
      "kube-reserved=cpu=250m,memory=768Mi",
      "system-reserved=cpu=250m,memory=512Mi",
      "eviction-hard=memory.available<300Mi,nodefs.available<10%",
    ]
    etcd_snapshot_cron      = "0 * * * *"
    etcd_snapshot_retention = 48
  }
}

# --- Object Storage ----------------------------------------------------------------------------

variable "s3" {
  type = object({
    endpoint = string
    region   = string
  })
  default = {
    endpoint = "storage.yandexcloud.net"
    region   = "ru-central1"
  }
}

variable "bucket_prefix" {
  description = "Bucket names are global in Object Storage."
  type        = string
  default     = "innometrica"
}

variable "object_lock_days" {
  description = "COMPLIANCE-mode retention on locked buckets. Nobody, including admins, can delete a locked version before it expires."
  type        = number
  default     = 14
}

variable "kms_rotation_period" {
  type    = string
  default = "8760h"
}

variable "buckets" {
  description = <<-EOT
    One bucket and one writer service account (with its own static key) per subsystem.
    role: storage.uploader (upload, no delete) or storage.editor (also deletes).
    expire: prefix => days after which objects expire ("" = whole bucket).
  EOT
  type = map(object({
    writer      = string
    role        = string
    object_lock = bool
    expire      = map(number)
    purpose     = string
  }))
  default = {
    mysql = {
      writer  = "mysql-backup", role = "storage.uploader", object_lock = true
      expire  = { "hourly/" = 2, "daily/" = 14, "weekly/" = 56, "binlog/" = 8 }
      purpose = "MySQL dumps and the binlog stream, written from the standby"
    }
    etcd = {
      writer  = "k3s-etcd", role = "storage.editor", object_lock = true
      expire  = { "" = 7 }
      purpose = "Hourly k3s etcd snapshots for the 1 h control-plane rebuild"
    }
    gitlab = {
      writer  = "gitlab-backup", role = "storage.uploader", object_lock = true
      expire  = { "backups/" = 30 }
      purpose = "GitLab backups, gitlab-secrets.json and gitlab.rb"
    }
    velero = {
      writer  = "velero", role = "storage.editor", object_lock = false
      expire  = {}
      purpose = "Velero cluster backups: manifests and PVC files (Velero prunes after 14 days)"
    }
    logs = {
      writer  = "loki", role = "storage.editor", object_lock = false
      expire  = { "" = 30 }
      purpose = "Loki log chunks and index (compactor deletes after 14 days)"
    }
    reports = {
      writer  = "reports", role = "storage.editor", object_lock = false
      expire  = { "reports/" = 180 }
      purpose = "PDF reports served to users"
    }
  }
}
