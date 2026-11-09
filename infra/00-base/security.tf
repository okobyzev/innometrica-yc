# Security groups are the firewall; nftables on the hosts is a second layer only.

resource "yandex_vpc_security_group" "internal" {
  name        = "internal"
  description = "Private traffic between VMs and from VPN clients"
  network_id  = yandex_vpc_network.main.id

  ingress {
    protocol       = "ANY"
    description    = "VMs, k3s node traffic (flannel VXLAN, kubelet, etcd, API)"
    v4_cidr_blocks = [var.vpc_cidr]
  }

  ingress {
    protocol       = "ANY"
    description    = "VPN clients (admins)"
    v4_cidr_blocks = [var.vpn.client_cidr]
  }

  ingress {
    protocol       = "ICMP"
    description    = "ping and path MTU discovery"
    v4_cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    protocol       = "ANY"
    description    = "everything out"
    v4_cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "yandex_vpc_security_group" "web" {
  name        = "web"
  description = "Public ingress to Traefik via k3s ServiceLB"
  network_id  = yandex_vpc_network.main.id

  dynamic "ingress" {
    for_each = var.public_web_ports
    content {
      protocol       = "TCP"
      description    = "public web port ${ingress.value}"
      v4_cidr_blocks = ["0.0.0.0/0"]
      port           = ingress.value
    }
  }
}

resource "yandex_vpc_security_group" "vpn" {
  name        = "vpn"
  description = "OpenVPN and break-glass SSH"
  network_id  = yandex_vpc_network.main.id

  ingress {
    protocol       = "UDP"
    description    = "OpenVPN"
    v4_cidr_blocks = ["0.0.0.0/0"]
    port           = var.vpn.port
  }

  dynamic "ingress" {
    for_each = length(var.breakglass_ssh_cidrs) > 0 ? [1] : []
    content {
      protocol       = "TCP"
      description    = "break-glass SSH from fixed admin IPs"
      v4_cidr_blocks = var.breakglass_ssh_cidrs
      port           = 22
    }
  }
}

locals {
  security_group_ids = {
    internal = yandex_vpc_security_group.internal.id
    web      = yandex_vpc_security_group.web.id
    vpn      = yandex_vpc_security_group.vpn.id
  }
}
