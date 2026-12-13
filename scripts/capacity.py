"""Check an explicit placement against the rendered workloads (mCPU and MiB)."""
from pathlib import Path
import math
import sys
import yaml

env, directory = sys.argv[1:]
prod = env == "prod"
zones = 3 if prod else 1


def objects(chart):
    with (Path(directory) / (chart + ".yaml")).open() as stream:
        return [o for o in yaml.safe_load_all(stream) if o]


def resources(values):
    cpu = str(values["cpu"])
    return (int(cpu[:-1]) if cpu.endswith("m") else int(cpu) * 1000,
            int(values["memory"].removesuffix("Mi")))


board = objects("board")
hpas = {o["metadata"]["name"]: o["spec"] for o in board if o["kind"] == "HorizontalPodAutoscaler"}
budgets = {o["metadata"]["name"] for o in board if o["kind"] == "PodDisruptionBudget"}
sizes, counts = {}, {}
names = ["gateway", "search-api", "listing-api", "outbox-relay", "search-indexer",
         "photo-worker", "istio-ingressgateway", "istiod", "cnpg-cloudnative-pg"]
assert set(hpas) == ({"search-api"} if prod else set())
assert budgets == (set(names[:6]) if prod else set())
for chart in ["board", "gateway", "istiod", "cloudnative-pg"]:
    for obj in objects(chart):
        if obj["kind"] != "Deployment":
            continue
        name, spec = obj["metadata"]["name"], obj["spec"]
        pod = spec["template"]
        container = pod["spec"]["containers"][0]
        cpu, mem = resources(container["resources"]["requests"])
        if chart == "board":
            a = pod["metadata"]["annotations"]
            assert a["sidecar.istio.io/nativeSidecar"] == "true"
            assert "readinessProbe" in container and pod["spec"]["terminationGracePeriodSeconds"] >= 75
            cpu += int(a["sidecar.istio.io/proxyCPU"].removesuffix("m"))
            mem += int(a["sidecar.istio.io/proxyMemory"].removesuffix("Mi"))
        if prod:
            spread = pod["spec"]["topologySpreadConstraints"][0]
            assert spread["topologyKey"] == "topology.kubernetes.io/zone" and spread["maxSkew"] == 1
        sizes[name] = cpu, mem
        counts[name] = hpas[name]["maxReplicas"] if name in hpas else spec["replicas"]

pg = [o["spec"] for o in board if o["kind"] == "Cluster"]
assert len(pg) == (8 if prod else 1)
for shard in pg:
    assert shard["instances"] == zones and shard["storage"]["size"] == ("160Gi" if prod else "10Gi")
    if prod:
        assert shard["postgresql"]["synchronous"]["dataDurability"] == "required"
        assert shard["backup"]["barmanObjectStore"]["endpointCA"] == {"name": "archive-b", "key": "ca.crt"}
        assert shard["replicationSlots"]["highAvailability"]["synchronizeLogicalDecoding"]
        assert shard["affinity"]["podAntiAffinityType"] == "required"
sizes["pg"] = resources(pg[0]["resources"]["requests"])
counts["pg"] = len(pg) * zones
sizes["monitoring"] = (2000, 8192) if prod else (500, 1024)
counts["monitoring"] = 1
if prod:
    sizes["canary"] = sizes["search-api"]
    counts["canary"] = 1


def total(items):
    return tuple(sum(sizes[key][i] * n for key, n in items.items()) for i in [0, 1])


for key, n in counts.items():
    print(key, n, sizes[key], total({key: n}))
print(env, "total", total(counts))
if not prod:
    assert all(n == 1 for n in counts.values())
    cpu, mem = total(counts)
    assert cpu <= 5250 and mem <= 10240
    sys.exit()

# G, S, L, R, I, P, ingress, istiod, CNPG. For two zones round up on both sides.
normal = [(1,1,2,0,0,3,1,0,0), (1,1,2,0,0,3,1,0,0),
          (1,1,1,1,1,2,1,1,1), (1,1,1,0,1,2,0,0,0)]
recovery = [(2,1,2,0,1,4,1,0,0), (1,2,2,1,1,4,1,0,0),
            (1,2,2,1,1,4,1,1,1), (2,1,3,0,0,3,2,1,1)]
for active, rows in [(3, normal), (2, recovery)]:
    assert [sum(col) for col in zip(*rows)] == [math.ceil(counts[k] / active) for k in names]
    for i, row in enumerate(rows):
        items = dict(zip(names, row))
        if i == 3:
            items.update(monitoring=1, canary=1)
        cpu, mem = total(items)
        print(active, "zones, node", i + 1, cpu, mem)
        assert cpu <= 34000 and mem <= 90 * 1024
    cpu, mem = total({"pg": 2})
    assert cpu <= 22000 and mem <= 90 * 1024
assert hpas["search-api"]["minReplicas"] == 9
assert hpas["search-api"]["metrics"][0]["containerResource"]["target"]["averageUtilization"] == 70
