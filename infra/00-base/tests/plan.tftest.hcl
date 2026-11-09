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
}

run "layout" {
  command = apply

  assert {
    condition     = length(yandex_compute_instance.vm) == 4 && length(yandex_storage_bucket.this) == 6 && length(yandex_compute_disk.data) == 3
    error_message = "unexpected resource counts"
  }
  assert {
    condition     = sum([for v in var.vms : v.memory]) <= 30 && sum([for v in var.vms : v.cores]) == 16
    error_message = "VMs must fit 30 GB and use the 16 vCPUs"
  }
  assert {
    condition     = !yandex_compute_instance.vm["gitlab"].network_interface[0].nat
    error_message = "gitlab must not have a public IP"
  }
  assert {
    condition     = length(yandex_vpc_address.public) == 3
    error_message = "expected static IPs for k3s-prod, k3s-nonprod and vpn"
  }
}

run "over_budget" {
  command = plan
  variables {
    ram_budget_gb = 29
  }
  expect_failures = [yandex_compute_instance.vm]
}
