variable "env" { type = string }
variable "zones" { type = list(string) }
variable "pool" {
  type = map(object({ nodes = number, cores = number, memory = number }))
}
variable "data" {
  type = object({ cores = number, memory = number, search_gib = number, events_gib = number })
}
variable "ceph" {
  type = object({ hosts_per_zone = number, cores = number, memory = number, disks = number, disk_gib = number })
}
variable "folder_id" { type = string }
variable "ssh_public_key" { type = string }

locals {
  name    = "board-${var.env}"
  version = "1.35"
  subnets = { for i, zone in var.zones : zone => "10.40.${i}.0/24" }
}
