# Offline check of the whole layout against a mocked provider: `tofu init -backend=false && tofu test`.
mock_provider "yandex" {
  mock_data "yandex_compute_image" {
    defaults = { id = "fd8imageid" }
  }
  mock_resource "yandex_vpc_address" {
    defaults = { external_ipv4_address = { address = "198.51.100.7" } }
  }
}

variables {
  cloud_id             = "c1"
  folder_id            = "f1"
  admin_ssh_keys       = ["ssh-ed25519 AAAAtest ops"]
  breakglass_ssh_cidrs = ["203.0.113.10/32"]
  registry_pull = {
    username = "pull"
    password = "test-token"
  }
}

run "layout" {
  command = apply

  assert {
    condition     = length(yandex_compute_instance.vm) == 4 && length(yandex_storage_bucket.this) == 6 && length(yandex_compute_disk.data) == 4
    error_message = "unexpected resource counts"
  }
  assert {
    condition     = sum([for v in var.vms : v.memory]) <= 30 && sum([for v in var.vms : v.cores]) == 16
    error_message = "VMs must fit 30 GB and use 16 vCPUs"
  }
  assert {
    condition     = !yandex_compute_instance.vm["gitlab"].network_interface[0].nat
    error_message = "gitlab must not have a public IP"
  }
  assert {
    condition     = length(yandex_vpc_address.public) == 2 && !yandex_compute_instance.vm["k3s-nonprod"].network_interface[0].nat
    error_message = "only k3s-prod and vpn have a public IP"
  }
  assert {
    condition     = yandex_compute_disk.data["gitlab"].type == "network-hdd" && yandex_compute_disk.data["gitlab"].size == 80
    error_message = "gitlab data disk must be 80 GB network-hdd"
  }
  assert {
    condition     = yandex_compute_disk.data["k3s-prod"].type == "network-ssd" && yandex_compute_disk.data["k3s-nonprod"].type == "network-ssd" && yandex_compute_disk.data["k3s-prod"].size == 16 && yandex_compute_disk.data["k3s-nonprod"].size == 16
    error_message = "k3s data disks stay 16 GB SSD"
  }
  assert {
    condition     = alltrue([for vm in yandex_compute_instance.vm : vm.boot_disk[0].initialize_params[0].type == "network-hdd"])
    error_message = "every boot disk must be network-hdd"
  }
  assert {
    condition     = strcontains(yandex_compute_instance.vm["k3s-prod"].metadata["user-data"], "/etcd-db") && strcontains(yandex_compute_instance.vm["k3s-nonprod"].metadata["user-data"], "/etcd-db") && strcontains(yandex_compute_instance.vm["k3s-d"].metadata["user-data"], "/etcd-db")
    error_message = "etcd must be bind-mounted onto the SSD of every k3s server"
  }
  assert {
    condition     = yandex_compute_instance.vm["k3s-prod"].resources[0].cores == 6 && yandex_compute_instance.vm["k3s-prod"].resources[0].core_fraction == 100 && yandex_compute_instance.vm["k3s-nonprod"].resources[0].cores == 6 && yandex_compute_instance.vm["k3s-nonprod"].resources[0].core_fraction == 100 && yandex_compute_instance.vm["gitlab"].resources[0].cores == 2 && yandex_compute_instance.vm["gitlab"].resources[0].core_fraction == 20 && yandex_compute_instance.vm["k3s-d"].resources[0].cores == 2 && yandex_compute_instance.vm["k3s-d"].resources[0].core_fraction == 50
    error_message = "workload nodes are 6 vCPU at 100%; gitlab and k3s-d stay small"
  }
  assert {
    condition     = strcontains(yandex_compute_instance.vm["k3s-prod"].metadata["user-data"], "\"cluster-init\": true") && !strcontains(yandex_compute_instance.vm["k3s-nonprod"].metadata["user-data"], "cluster-init") && strcontains(yandex_compute_instance.vm["k3s-nonprod"].metadata["user-data"], "https://10.10.1.10:6443") && strcontains(yandex_compute_instance.vm["k3s-d"].metadata["user-data"], "https://10.10.1.10:6443") && strcontains(yandex_compute_instance.vm["k3s-d"].metadata["user-data"], "port 1194")
    error_message = "only k3s-prod initializes etcd; the other zones join it, and OpenVPN runs on k3s-d"
  }
  assert {
    condition     = !strcontains(yandex_compute_instance.vm["k3s-nonprod"].metadata["user-data"], "dedicated=nonprod") && !strcontains(yandex_compute_instance.vm["k3s-prod"].metadata["user-data"], "node-taint") && strcontains(yandex_compute_instance.vm["k3s-d"].metadata["user-data"], "dedicated=quorum:NoSchedule")
    error_message = "k3s-nonprod is schedulable; only k3s-d keeps the quorum taint"
  }
  assert {
    condition     = yandex_compute_disk.data["k3s-d"].type == "network-ssd" && yandex_compute_disk.data["k3s-d"].size == 8 && yandex_compute_instance.vm["k3s-d"].network_interface[0].nat
    error_message = "k3s-d keeps etcd on an 8 GB SSD and holds the VPN public IP"
  }
  assert {
    condition     = strcontains(yandex_compute_instance.vm["gitlab"].metadata["user-data"], "gitlab-receive-cert") && strcontains(yandex_compute_instance.vm["gitlab"].metadata["user-data"], "cert-sync")
    error_message = "gitlab cloud-init must accept the cert-sync key and install the receiver"
  }
  assert {
    condition = alltrue([
      for k, vm in yandex_compute_instance.vm : !startswith(var.vms[k].role, "k3s-") || (
        strcontains(vm.metadata["user-data"], "/etc/rancher/k3s/registries.yaml") &&
        strcontains(vm.metadata["user-data"], "registry.int.innometrica.pro")
      )
    ])
    error_message = "every k3s node must receive registries.yaml during cloud-init"
  }
}

run "over_budget" {
  command = plan
  variables {
    ram_budget_gb = 29
  }
  expect_failures = [yandex_compute_instance.vm]
}
