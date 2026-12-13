env   = "prod"
zones = ["ru-central1-a", "ru-central1-b", "ru-central1-d"]
pool = {
  apps = { nodes = 4, cores = 48, memory = 96 }
  pg   = { nodes = 4, cores = 24, memory = 96 }
}
data = { cores = 40, memory = 128, search_gib = 256, events_gib = 100 }
ceph = { hosts_per_zone = 8, cores = 32, memory = 128, disks = 4, disk_gib = 32768 }
