mock_provider "yandex" {}

variables {
  folder_id      = "mock-folder"
  ssh_public_key = "mock-key"
}

run "topology" {
  command = plan
  assert {
    condition     = length(yandex_kubernetes_node_group.pool) == (var.env == "prod" ? 6 : 1)
    error_message = "Expected one shared dev group or two pools per production zone."
  }
  assert {
    condition     = length(yandex_compute_disk.data) == (var.env == "prod" ? 102 : 3)
    error_message = "Check Ceph OSD, search and Kafka disks."
  }
  assert {
    condition = var.env != "prod" || anytrue([
      for rule in yandex_vpc_security_group.private.ingress : try(contains(rule.v4_cidr_blocks, "10.41.3.0/28"), false)
    ])
    error_message = "Allow the two recovery agents over the private link."
  }
  assert {
    condition = var.env == "prod" ? (
      var.pool.apps.nodes == 4 && var.pool.apps.cores == 48 && var.pool.apps.memory == 96 &&
      var.pool.pg.nodes == 4 && var.pool.pg.cores == 24 && var.pool.pg.memory == 96 &&
      var.ceph.disk_gib == 32768 && var.data.search_gib == 256 && var.data.events_gib == 100
    ) : (var.pool.shared.nodes == 1 && var.pool.shared.cores == 6 && var.pool.shared.memory == 12)
    error_message = "Check node capacity and persistent disks against NODES and STORAGE."
  }
  assert {
    condition = alltrue([
      for disk in yandex_compute_disk.data : disk.block_size == (disk.size > 8192 ? 16384 : 4096)
    ])
    error_message = "A 32 TiB network SSD requires at least a 16 KiB block."
  }
}
