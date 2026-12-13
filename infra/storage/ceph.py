"""Generate cephadm specs. Run separately for the primary and recovery sites."""
import sys

import yaml

site = sys.argv[1]
network, zones, hosts, disks = {
    "dev": (40, 1, 1, 1),
    "prod": (40, 3, 8, 4),
    "vault": (41, 3, 8, 4),
}[site]
specs = []
for zone in range(zones):
    for node in range(hosts):
        specs.append({
            "service_type": "host",
            "hostname": f"ceph-{zone}-{node}",
            "addr": f"10.{network}.{zone}.{20 + node}",
            "location": {"root": "default", "rack": f"az-{zone}"},
            "labels": ["osd", "rgw"] + (["mon", "mgr"] if node == 0 else []),
        })

for service in ["mon", "mgr"]:
    specs.append({"service_type": service, "placement": {"label": service}})
specs.append({
    "service_type": "osd",
    "service_id": "board",
    "placement": {"label": "osd"},
    "spec": {
        "data_devices": {"paths": [f"/dev/disk/by-id/virtio-osd-{n}" for n in range(disks)]
                         if site != "vault" else [f"/dev/disk/by-board/osd-{n}" for n in range(disks)]},
        "encrypted": True,
    },
})
specs.append({
    "service_type": "rgw",
    "service_id": "board",
    "placement": {"label": "rgw"},
    "spec": {"rgw_frontend_port": 443, "ssl": True, "certificate_source": "reference"},
})
yaml.safe_dump_all(specs, sys.stdout, explicit_start=True)
