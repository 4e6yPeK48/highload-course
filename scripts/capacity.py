"""Check an explicit placement against the rendered workloads (mCPU and MiB)."""
from pathlib import Path
import math
import re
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
routes = {o["metadata"]["name"]: o["spec"] for o in board if o["kind"] == "VirtualService"}
assert set(routes) == {"public", "listing-api", "search-api"}
# Outer and inner attempt timeouts from BUDGET, in milliseconds.
timeouts = {
    "searchListings": (570, 490), "getPublicListing": (280, 220),
    "createListing": (1450, 1200), "preparePhotoBatch": (670, 565),
    "uploadPhoto": (42000, 10000), "updateListing": (670, 565),
    "getSellerListing": (470, 370), "listSellerListings": (470, 370),
    "getModerationListing": (470, 370), "decideModeration": (670, 565),
}
contracts = {}
for service in ["search-api", "listing-api"]:
    api = yaml.safe_load(Path(f"api/{service}.openapi.yaml").read_text())
    for path, methods in api["paths"].items():
        for method, operation in methods.items():
            if "operationId" in operation:
                contracts[operation["operationId"]] = (service, method.upper(), path)
assert contracts.keys() == timeouts.keys()
assert {path for _, _, path in contracts.values()} == set(yaml.safe_load(Path("api/gateway.openapi.yaml").read_text())["paths"])

for name, route in routes.items():
    public = name == "public"
    service = "gateway" if public else name
    host = f"{service}.board.svc.cluster.local"
    domain = "api.board.example.ru" if prod else "api.dev.board.example.ru"
    assert route["gateways"] == (["public"] if public else ["mesh"])
    assert route["hosts"] == [domain if public else host]
    expected = {op for op, (owner, _, _) in contracts.items() if public or owner == service}
    assert len(route["http"]) == len(expected)
    for rule in route["http"]:
        op = rule["name"]
        expected.remove(op)
        match, = rule["match"]
        owner, method, path = contracts[op]
        assert match["method"] == {"exact": method}
        uri = re.sub(r"{[^}]+}", "[^/]+", path)
        assert match["uri"] == ({"exact": path} if uri == path else {"regex": f"^{uri}$"})
        assert rule["timeout"] == f"{timeouts[op][0 if public else 1]}ms"
        assert rule["retries"] == {"attempts": 0}
        assert rule["route"] == [{"destination": {"host": host, "port": {"number": 8080}}}]
print(env, "20 routes match OpenAPI and BUDGET")

hpas = {o["metadata"]["name"]: o["spec"] for o in board if o["kind"] == "HorizontalPodAutoscaler"}
budgets = {o["metadata"]["name"] for o in board if o["kind"] == "PodDisruptionBudget"}
sizes, counts = {}, {}
names = ["gateway", "search-api", "listing-api", "outbox-relay", "search-indexer",
         "photo-worker", "istio-ingressgateway", "istiod", "cnpg-cloudnative-pg"]
assert set(hpas) == ({"search-api"} if prod else set())
assert budgets == (set(names[:6]) if prod else set())
# CPU milliseconds per second from REPLICAS, including cold search and catch-up.
demand = {
    "gateway": 30_675 * .30 + 200 * 5,
    "search-api": 10_000 * .7,
    "listing-api": 20_000 * .35 + 300 * .45 + 175 * .8 + 200 * (1.5 + 36),
    "outbox-relay": 400 * .5 + 200 * .25 + 161 * .5,
    "search-indexer": 800 * 2 + 8,
    "photo-worker": 200 * 200,
}
proxy_demand = {
    "gateway": 2 * 7535,
    "search-api": 46_800 * .2,
    "listing-api": 2 * (20_675 * .2 + 200 * 4),
    "outbox-relay": 1761 * .2,
    "search-indexer": 2400 * .2,
    "photo-worker": 200 * (4 + 3 * .2),
}
# One extra replica in the lost zone after rollout, at the baseline peak.
skew_proxy = {
    **proxy_demand,
    "gateway": 2 * 6935,
    "search-api": 36_000 * .2,
    "outbox-relay": 761 * .2,
}
for chart in ["board", "gateway", "istiod", "cloudnative-pg"]:
    for obj in objects(chart):
        if obj["kind"] != "Deployment":
            continue
        name, spec = obj["metadata"]["name"], obj["spec"]
        pod = spec["template"]
        container = pod["spec"]["containers"][0]
        cpu, mem = resources(container["resources"]["requests"])
        if chart == "board":
            rollout = spec["strategy"]["rollingUpdate"]
            assert rollout == {"maxSurge": int(prod), "maxUnavailable": int(not prod)}
            a = pod["metadata"]["annotations"]
            assert a["sidecar.istio.io/nativeSidecar"] == "true"
            assert all(key in container for key in ["startupProbe", "readinessProbe", "livenessProbe"])
            pause = container["lifecycle"]["preStop"]["sleep"]["seconds"]
            assert pause >= 10 and pause + 45 + 10 < pod["spec"]["terminationGracePeriodSeconds"]
            assert cpu <= resources(container["resources"]["limits"])[0]
            assert mem <= resources(container["resources"]["limits"])[1]
            proxy = int(a["sidecar.istio.io/proxyCPU"].removesuffix("m"))
            assert proxy <= int(a["sidecar.istio.io/proxyCPULimit"]) * 1000
            if prod:
                n = hpas[name]["minReplicas"] if name in hpas else spec["replicas"]
                remaining = n - math.ceil(n / zones)
                assert proxy * .7 * remaining >= proxy_demand[name], name
                assert cpu * .7 * (remaining - 1) >= demand[name], name
                assert proxy * .7 * (remaining - 1) >= skew_proxy[name], name
                if name == "gateway":
                    assert mem >= math.ceil(200 * 42 / (remaining - 1)) * 5 + 894
            if name in ("photo-worker", "listing-api"):
                slots = {e["name"]: int(e["value"]) for e in container["env"]}
                if name == "photo-worker":
                    assert slots["CPU_SLOTS"] == (3 if prod else 1)
                    assert slots["MAX_INFLIGHT"] == (96 if prod else 1)
                    if prod:
                        rate = min(.7 * cpu / 200, slots["MAX_INFLIGHT"] / 8)
                        assert rate * (remaining - 1) >= 200
                        assert math.ceil(60 / (remaining - 1)) * 200 / 60 <= rate
                else:
                    assert slots["DECODE_SLOTS"] == (2 if prod else 1)
                    assert slots["MAX_UPLOADS"] == (math.ceil(200 * 10 / (remaining - 1)) if prod else 1)
            cpu += proxy
            mem += int(a["sidecar.istio.io/proxyMemory"].removesuffix("Mi"))
        if prod:
            if name == "istio-ingressgateway":
                assert (spec["replicas"] - math.ceil(spec["replicas"] / zones) - 1) * cpu * .7 >= 6935
            spread = pod["spec"]["topologySpreadConstraints"][0]
            assert spread["topologyKey"] == "topology.kubernetes.io/zone" and spread["maxSkew"] == 1
        sizes[name] = cpu, mem
        counts[name] = hpas[name]["maxReplicas"] if name in hpas else spec["replicas"]

pg = [o["spec"] for o in board if o["kind"] == "Cluster"]
assert len(pg) == (8 if prod else 1)
for shard in pg:
    assert shard["instances"] == zones and shard["storage"]["size"] == ("192Gi" if prod else "10Gi")
    if prod:
        assert shard["postgresql"]["synchronous"]["dataDurability"] == "required"
        assert shard["backup"]["barmanObjectStore"]["endpointCA"] == {"name": "archive-b", "key": "ca.crt"}
        assert shard["replicationSlots"]["highAvailability"]["synchronizeLogicalDecoding"]
        assert shard["affinity"]["podAntiAffinityType"] == "required"
backups = {o["spec"]["cluster"]["name"]: o["spec"]["schedule"]
           for o in board if o["kind"] == "ScheduledBackup"}
assert backups == ({f"listings-{i}": f"0 {i} */4 * * *" for i in range(8)} if prod else {})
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
    assert (cpu, mem) == (5050, 7424) and cpu <= 5250 and mem <= 10240
    sys.exit()

# Reconcile the three NODES rows with the rendered requests, counting reserves once.
immediate = dict(counts)
for key in names + ["pg"]:
    n = hpas[key]["minReplicas"] if key in hpas else counts[key]
    immediate[key] = n - math.ceil(n / zones)
rescheduled = dict(counts, pg=immediate["pg"])
assert total(counts) == (520700, 1073536)
assert total(immediate) == (340300, 716288)
assert total(rescheduled) == (456700, 811392)
print("prod zone loss: immediate", total(immediate), "rescheduled", total(rescheduled))

# G, S, L, R, I, P, ingress, istiod, CNPG. For two zones round up on both sides.
normal = [(1,1,2,0,0,3,1,0,0), (1,1,2,0,0,3,1,0,0),
          (1,1,1,1,1,2,1,1,1), (1,1,1,0,1,3,0,0,0)]
recovery = [(2,1,2,0,1,4,1,0,0), (1,2,2,1,1,5,1,0,0),
            (1,2,2,1,1,5,1,1,1), (2,1,3,0,0,3,2,1,1)]
for active, rows in [(3, normal), (2, recovery)]:
    assert [sum(col) for col in zip(*rows)] == [math.ceil(counts[k] / active) for k in names]
    for i, row in enumerate(rows):
        items = dict(zip(names, row))
        if i == 3:
            items["monitoring"] = 1
        if i == 0:
            items["canary"] = 1
        cpu, mem = total(items)
        print(active, "zones, node", i + 1, cpu, mem)
        assert cpu <= 46000 and mem <= 90 * 1024
    cpu, mem = total({"pg": 2})
    assert cpu <= 22000 and mem <= 90 * 1024

# ContainerResource uses the application request, without the sidecar.
search = next(o["spec"] for o in board if o["kind"] == "Deployment"
              and o["metadata"]["name"] == "search-api")
hpa = hpas["search-api"]
metric = hpa["metrics"][0]["containerResource"]
assert "replicas" not in search and metric["container"] == "search-api" and metric["name"] == "cpu"
low, high = hpa["minReplicas"], hpa["maxReplicas"]
app_cpu, _ = resources(search["template"]["spec"]["containers"][0]["resources"]["requests"])
target = app_cpu * metric["target"]["averageUtilization"] / 100
assert (low, high) == (9, 12)
assert 10_000 * .7 <= (low - math.ceil(low / 3)) * app_cpu * .7
burst = 13_000 * .7
assert burst / (low * target) > 1.10 and math.ceil(burst / target) == high
assert burst <= (high - math.ceil(high / 3)) * app_cpu * .7

# Recovery envelope, decimal MB. Eight shards restore in parallel.
with open("infra/storage/vault.yaml") as stream:
    agent = yaml.safe_load(stream)["services"]["checkpoint"]["environment"]
assert int(agent["PG_SHARDS"]) == len(pg)
assert agent["MAX_BASE_AGE"] == "6h" and agent["MARKER_INTERVAL"] == "15m"
assert agent["WARN_CHECKPOINT_AGE"] == "45m" and agent["MAX_CHECKPOINT_AGE"] == "1h"
assert all(s["backup"]["retentionPolicy"] == "40d" for s in pg)
assert all(s["postgresql"]["parameters"]["archive_timeout"] == "300s" for s in pg)
base, wal_rate, skew = 660_000, 25, 1.5 / len(pg)
assert base * skew * 1e6 / 2**30 + 24 <= 192 * .8
assert base * skew / 25 + 7 * 60 <= 2 * 3600
restore = (base / 160 + wal_rate * 6 * 3600 / 80) * skew
assert restore + 16 * 60 <= 50 * 60
traffic = 439 + wal_rate + 25 * len(pg) + 36
assert traffic < 1000 and 5 + traffic * 5 / (1000 - traffic) <= 20
vault_tb = 681.8 * (1 + 42 / 90) + (base * (6 * 42 + 2) + wal_rate * 42 * 86400) / 1e6
assert vault_tb * 1e12 <= 24 * 4 * 48 * 2**40 / 3 * .8
print(f"DR model: restore {restore:.1f} s, vault {vault_tb:.2f} TB")
