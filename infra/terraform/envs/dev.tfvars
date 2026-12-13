env   = "dev"
zones = ["ru-central1-d"]
pool  = { shared = { nodes = 1, cores = 6, memory = 12 } }
data  = { cores = 4, memory = 8, search_gib = 10, events_gib = 10 }
ceph  = { hosts_per_zone = 1, cores = 4, memory = 12, disks = 2, disk_gib = 25 }
