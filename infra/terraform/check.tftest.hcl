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
}
