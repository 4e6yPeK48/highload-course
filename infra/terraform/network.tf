resource "yandex_vpc_network" "board" {
  name = local.name
}

resource "yandex_vpc_gateway" "nat" {
  name = local.name
  shared_egress_gateway {}
}

resource "yandex_vpc_route_table" "egress" {
  network_id = yandex_vpc_network.board.id
  static_route {
    destination_prefix = "0.0.0.0/0"
    gateway_id         = yandex_vpc_gateway.nat.id
  }
}

resource "yandex_vpc_subnet" "zone" {
  for_each       = local.subnets
  network_id     = yandex_vpc_network.board.id
  route_table_id = yandex_vpc_route_table.egress.id
  zone           = each.key
  v4_cidr_blocks = [each.value]
}

resource "yandex_vpc_address" "ingress" {
  name = "${local.name}-public"
  external_ipv4_address { zone_id = var.zones[0] }
}

resource "yandex_vpc_security_group" "private" {
  name       = "${local.name}-private"
  network_id = yandex_vpc_network.board.id
  ingress {
    protocol          = "ANY"
    predefined_target = "self_security_group"
  }
  ingress {
    protocol       = "ANY"
    v4_cidr_blocks = ["10.80.0.0/16", "10.81.0.0/16"]
  }
  # Частный канал B. Только агенты контрольных точек, HTTPS и PostgreSQL.
  dynamic "ingress" {
    for_each = var.env == "prod" ? [443, 5432] : []
    content {
      protocol       = "TCP"
      port           = ingress.value
      v4_cidr_blocks = ["10.41.3.0/28"]
    }
  }
  # Сеть администрирования за существующим VPN.
  dynamic "ingress" {
    for_each = [22, 443, 6443]
    content {
      protocol       = "TCP"
      port           = ingress.value
      v4_cidr_blocks = ["10.90.0.0/24"]
    }
  }
  egress {
    protocol       = "ANY"
    v4_cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "yandex_vpc_security_group" "nlb" {
  name       = "${local.name}-nlb"
  network_id = yandex_vpc_network.board.id
  ingress {
    protocol       = "TCP"
    port           = 30443
    v4_cidr_blocks = ["0.0.0.0/0"]
  }
  ingress {
    protocol          = "TCP"
    predefined_target = "loadbalancer_healthchecks"
    from_port         = 30000
    to_port           = 32767
  }
}

output "ingress_ip" {
  value = yandex_vpc_address.ingress.external_ipv4_address[0].address
}
