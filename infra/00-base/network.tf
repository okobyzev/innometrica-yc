locals {
  server_name = one([for k, v in var.vms : k if v.role == "k3s-server"])
  vpn_name    = one([for k, v in var.vms : k if v.role == "vpn"])
  server      = var.vms[local.server_name]
  vpn_vm      = var.vms[local.vpn_name]
}

resource "yandex_vpc_network" "main" {
  name = var.network_name
}

# Internet egress for VMs without a public IP. VMs with a public IP keep using their own
# address: a NAT-gateway default route has lower priority than a public IP.
resource "yandex_vpc_gateway" "egress" {
  name = "${var.network_name}-egress"
  shared_egress_gateway {}
}

resource "yandex_vpc_route_table" "main" {
  name       = var.network_name
  network_id = yandex_vpc_network.main.id

  static_route {
    destination_prefix = "0.0.0.0/0"
    gateway_id         = yandex_vpc_gateway.egress.id
  }

  # Return path to VPN clients, so their source IPs stay visible in logs and NetworkPolicies.
  static_route {
    destination_prefix = var.vpn.client_cidr
    next_hop_address   = local.vpn_vm.ip
  }
}

resource "yandex_vpc_subnet" "main" {
  for_each       = var.subnets
  name           = "${var.network_name}-${each.key}"
  zone           = each.value.zone
  network_id     = yandex_vpc_network.main.id
  v4_cidr_blocks = [each.value.cidr]
  route_table_id = yandex_vpc_route_table.main.id
}

# Static public IPs are zonal: each one can only be attached to a VM in its own zone.
resource "yandex_vpc_address" "public" {
  for_each            = { for k, v in var.vms : k => var.subnets[v.subnet].zone if v.public_ip }
  name                = "${each.key}-public"
  deletion_protection = true

  external_ipv4_address {
    zone_id = each.value
  }
}
