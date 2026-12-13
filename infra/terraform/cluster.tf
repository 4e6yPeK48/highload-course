resource "yandex_iam_service_account" "k8s" {
  for_each = toset(["master", "node"])
  name     = "${local.name}-${each.key}"
}

resource "yandex_resourcemanager_folder_iam_member" "access" {
  for_each = {
    "k8s.clusters.agent"               = "master"
    "vpc.publicAdmin"                  = "master"
    "load-balancer.admin"              = "master"
    "container-registry.images.puller" = "node"
  }
  folder_id = var.folder_id
  role      = each.key
  member    = "serviceAccount:${yandex_iam_service_account.k8s[each.value].id}"
}

resource "yandex_kubernetes_cluster" "board" {
  name                    = local.name
  network_id              = yandex_vpc_network.board.id
  cluster_ipv4_ranges     = ["10.80.0.0/16"]
  service_ipv4_range      = "10.81.0.0/16"
  service_account_id      = yandex_iam_service_account.k8s["master"].id
  node_service_account_id = yandex_iam_service_account.k8s["node"].id
  release_channel         = "STABLE"
  master {
    version            = local.version
    public_ip          = false
    security_group_ids = [yandex_vpc_security_group.private.id, yandex_vpc_security_group.k8s_checks.id]
    dynamic "master_location" {
      for_each = yandex_vpc_subnet.zone
      content {
        zone      = master_location.key
        subnet_id = master_location.value.id
      }
    }
  }
  depends_on = [yandex_resourcemanager_folder_iam_member.access]
}

resource "yandex_kubernetes_node_group" "pool" {
  for_each = { for p in setproduct(var.zones, keys(var.pool)) :
    "${p[1]}-${p[0]}" => merge(var.pool[p[1]], { zone = p[0], role = p[1] })
  }
  cluster_id  = yandex_kubernetes_cluster.board.id
  name        = each.key
  version     = local.version
  node_labels = { pool = each.value.role }
  node_taints = each.value.role == "pg" ? ["dedicated=pg:NoSchedule"] : []
  instance_template {
    platform_id = "standard-v3"
    resources {
      cores  = each.value.cores
      memory = each.value.memory
    }
    boot_disk {
      type = "network-ssd"
      size = 64
    }
    network_interface {
      subnet_ids         = [yandex_vpc_subnet.zone[each.value.zone].id]
      security_group_ids = [yandex_vpc_security_group.private.id, yandex_vpc_security_group.k8s_checks.id, yandex_vpc_security_group.nlb.id]
      nat                = false
    }
  }
  scale_policy {
    fixed_scale { size = each.value.nodes }
  }
  allocation_policy {
    location { zone = each.value.zone }
  }
}
