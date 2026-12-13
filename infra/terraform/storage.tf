# Один узел данных и N узлов RGW/OSD на зону. Адреса совпадают с инвентарём установки.
locals {
  hosts = merge([for i, zone in var.zones : merge({
    "data-${i}" = {
      zone  = zone, address = cidrhost(local.subnets[zone], 10)
      cores = var.data.cores, memory = var.data.memory
      disks = { search = var.data.search_gib, events = var.data.events_gib }
    }
    }, { for j in range(var.ceph.hosts_per_zone) : "ceph-${i}-${j}" => {
      zone  = zone, address = cidrhost(local.subnets[zone], 20 + j)
      cores = var.ceph.cores, memory = var.ceph.memory
      disks = { for n in range(var.ceph.disks) : "osd-${n}" => var.ceph.disk_gib }
    }
  })]...)
}

data "yandex_compute_image" "ubuntu" {
  family = "ubuntu-2404-lts"
}

resource "yandex_compute_disk" "data" {
  for_each = merge([for host, vm in local.hosts : {
    for disk, size in vm.disks : "${host}-${disk}" => { size = size, zone = vm.zone }
  }]...)
  name       = "${local.name}-${each.key}"
  zone       = each.value.zone
  type       = "network-ssd"
  size       = each.value.size
  block_size = each.value.size > 8192 ? 16384 : 4096
}

resource "yandex_compute_instance" "data" {
  for_each    = local.hosts
  name        = "${local.name}-${each.key}"
  hostname    = each.key
  platform_id = "standard-v3"
  zone        = each.value.zone
  resources {
    cores  = each.value.cores
    memory = each.value.memory
  }
  boot_disk {
    initialize_params {
      image_id = data.yandex_compute_image.ubuntu.id
      type     = "network-ssd"
      size     = 64
    }
  }
  dynamic "secondary_disk" {
    for_each = each.value.disks
    content {
      disk_id     = yandex_compute_disk.data["${each.key}-${secondary_disk.key}"].id
      device_name = secondary_disk.key
      auto_delete = false
    }
  }
  network_interface {
    subnet_id  = yandex_vpc_subnet.zone[each.value.zone].id
    ip_address = each.value.address
    security_group_ids = concat(
      [yandex_vpc_security_group.private.id],
      startswith(each.key, "ceph-") ? yandex_vpc_security_group.origin[*].id : []
    )
  }
  metadata = { ssh-keys = "ubuntu:${var.ssh_public_key}" }
}
