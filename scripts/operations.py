"""Cross-check Argo CD permissions, discovery and workload ports after rendering."""
from pathlib import Path
import sys

import yaml


def read(path):
    return [doc for doc in yaml.safe_load_all(path.read_text()) if doc]


env, directory = sys.argv[1:]
out = Path(directory)
board = read(out / "board.yaml")
argo = read(Path(f"deploy/argocd/{env}.yaml"))
projects = {p["metadata"]["name"]: p["spec"] for p in argo if p["kind"] == "AppProject"}
apps = [a["spec"] for a in argo if a["kind"] == "Application"]
assert len(apps) == len(projects) == 3
assert {a["source"]["path"] for a in apps} == {"deploy/board", "monitoring", "deploy/ingress"}
assert len({a["source"]["targetRevision"] for a in apps}) == 1

for app in apps:
    source, dest = app["source"], app["destination"]
    project = projects[app["project"]]
    assert project["sourceRepos"] == [source["repoURL"]]
    assert project["destinations"] == [dest] and not project["clusterResourceWhitelist"]
    assert dest["server"] == f"https://k8s.{env}.board.example.ru"
    assert dest["namespace"] == ("istio-ingress" if source["path"] == "deploy/ingress" else "board")
    if source["path"] == "deploy/board":
        docs = board
        assert source["helm"] == {"releaseName": "board", "valueFiles": [f"values-{env}.yaml"]}
        if env == "prod":
            assert app["ignoreDifferences"] == [{
                "group": "apps", "kind": "Deployment", "name": "search-api",
                "namespace": "board", "jsonPointers": ["/spec/replicas"],
            }]
            assert "RespectIgnoreDifferences=true" in app["syncPolicy"]["syncOptions"]
    else:
        pattern = "**/*.yaml" if source.get("directory", {}).get("recurse") else "*.yaml"
        docs = [o for path in Path(source["path"]).glob(pattern) for o in read(path)]
        assert all(o["metadata"]["namespace"] == dest["namespace"] for o in docs)
    allowed = {(r["group"], r["kind"]) for r in project["namespaceResourceWhitelist"]}
    assert allowed == {(o["apiVersion"].rpartition("/")[0], o["kind"]) for o in docs}

monitors = {o["metadata"]["name"]: o["spec"] for o in read(Path("monitoring/scrape/board.yaml"))}
workloads = monitors["board-workloads"]
ingress = monitors["board-ingress"]
assert ingress["namespaceSelector"] == {"matchNames": ["istio-ingress"]}
selector = ingress["selector"]
assert selector == read(Path("deploy/ingress/telemetry.yaml"))[0]["spec"]["selector"]
gateway, = [o["spec"] for o in board if o["kind"] == "Gateway"]
assert selector["matchLabels"] == gateway["selector"] == {"istio": "ingressgateway"}
assert gateway["servers"][0]["hosts"] == next(o["spec"]["hosts"] for o in board
    if o["kind"] == "VirtualService" and o["metadata"]["name"] == "public")

proxy = ("http-envoy-prom", "/stats/prometheus", "15s")
for monitor, expected in [(ingress, [proxy]), (workloads, [("metrics", "/metrics", "15s"), proxy])]:
    assert [(e["port"], e["path"], e["interval"]) for e in monitor["podMetricsEndpoints"]] == expected
assert ingress["podMetricsEndpoints"][0]["relabelings"] == [
    {"targetLabel": "scrape_source", "replacement": "board_ingress"}
]
policies = {o["metadata"]["name"]: o["spec"] for o in board if o["kind"] == "PeerAuthentication"}
assert policies["default"] == {"mtls": {"mode": "STRICT"}}
assert policies["board-metrics"] == {
    "selector": workloads["selector"], "mtls": {"mode": "STRICT"}, "portLevelMtls": {"9091": {"mode": "DISABLE"}}
}
pods = [o["spec"]["template"] for o in board if o["kind"] == "Deployment"]
assert len(pods) == 6
for pod in pods:
    assert workloads["selector"]["matchLabels"].items() <= pod["metadata"]["labels"].items()
    assert pod["metadata"]["labels"]["sidecar.istio.io/inject"] == "true"
    assert pod["metadata"]["annotations"]["prometheus.istio.io/merge-metrics"] == "false"
    assert {"name": "metrics", "containerPort": 9091} in pod["spec"]["containers"][0]["ports"]

for path in Path("monitoring").rglob("*.yaml"):
    for obj in read(path):
        assert obj["metadata"]["labels"]["release"] == "monitoring"
        if obj["kind"] == "PrometheusRule":
            (out / path.name).write_text(yaml.safe_dump(obj["spec"]))
print(env, "Argo CD permissions, selectors and metrics endpoints OK")
