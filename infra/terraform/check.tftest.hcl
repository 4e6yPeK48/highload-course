mock_provider "yandex" {}

variables {
  folder_id      = "mock-folder"
  ssh_public_key = "mock-key"
}

override_resource {
  target          = yandex_vpc_security_group.k8s_checks
  override_during = plan
  values          = { id = "checks" }
}

override_resource {
  target          = yandex_vpc_security_group.origin
  override_during = plan
  values          = { id = "origin" }
}

override_resource {
  target          = yandex_vpc_security_group.private
  override_during = plan
  values          = { id = "private" }
}

run "topology" {
  command = plan
  assert {
    condition     = length(yandex_kubernetes_node_group.pool) == (var.env == "prod" ? 6 : 1)
    error_message = "Expected one shared dev group or two pools per production zone."
  }
  assert {
    condition     = length(yandex_compute_disk.data) == (var.env == "prod" ? 102 : 4)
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
      ) : (var.pool.shared.nodes == 1 && var.pool.shared.cores == 6 && var.pool.shared.memory == 12 &&
    var.ceph.memory == 12 && var.ceph.disks == 2 && var.ceph.disk_gib == 25)
    error_message = "Check node capacity and persistent disks against NODES and STORAGE."
  }
  assert {
    condition = alltrue([
      for disk in yandex_compute_disk.data : disk.block_size == (disk.size > 8192 ? 16384 : 4096)
    ])
    error_message = "A 32 TiB network SSD requires at least a 16 KiB block."
  }
  assert {
    condition = anytrue([
      for rule in yandex_vpc_security_group.k8s_checks.ingress :
      rule.protocol == "TCP" && rule.predefined_target == "loadbalancer_healthchecks" &&
      rule.from_port == 0 && rule.to_port == 65535
      ]) && contains(one(yandex_kubernetes_cluster.board.master).security_group_ids, "checks") && alltrue([
      for group in yandex_kubernetes_node_group.pool :
      contains(one(one(group.instance_template).network_interface).security_group_ids, "checks")
    ])
    error_message = "Allow NLB probes on the master and every node group."
  }
  assert {
    condition = var.env == "prod" ? (
      length(yandex_vpc_security_group.origin) == 1 &&
      alltrue([for rule in yandex_vpc_security_group.origin[0].ingress :
      rule.protocol == "TCP" && rule.port == 443 && toset(rule.v4_cidr_blocks) == toset(["10.42.0.0/28"])]) &&
      length(yandex_vpc_security_group.origin[0].ingress) == 1
    ) : length(yandex_vpc_security_group.origin) == 0
    error_message = "Only the private CDN egress range can reach the production origin over HTTPS."
  }
  assert {
    condition = alltrue([for name, vm in yandex_compute_instance.data :
    contains(one(vm.network_interface).security_group_ids, "origin") == (var.env == "prod" && startswith(name, "ceph-"))])
    error_message = "The origin security group belongs only on production RGW hosts."
  }
}
