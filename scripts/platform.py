"""Render exactly the helm_release inputs Terraform planned with mock providers."""
import json
import os
import subprocess
import sys
from pathlib import Path

import yaml

from schemas import write_crd

# The Prometheus CRD uses an unquoted '=' in an enum (a string in YAML 1.2).
Loader = getattr(yaml, 'CSafeLoader', yaml.SafeLoader)
Loader.add_constructor("tag:yaml.org,2002:value", Loader.construct_scalar)

env, directory = sys.argv[1:]
out = Path(directory)
plan = next(row["test_plan"] for row in map(json.loads, sys.stdin) if "test_plan" in row)
objects = {}
for item in plan["resource_changes"]:
    release = item["change"]["after"]
    chart = release["chart"]
    cache = Path(os.environ.get("BOARD_CHARTS", out.parent))
    archive = cache / f"{chart}-{release['version']}.tgz"
    if not archive.exists():
        subprocess.run(["helm", "pull", chart, "--repo", release["repository"],
                        "--version", release["version"], "-d", str(cache)], check=True)
    metadata = yaml.safe_load(subprocess.check_output(["helm", "show", "chart", archive]))
    assert (metadata["name"], metadata["version"]) == (chart, release["version"])
    options = ["--namespace", release["namespace"], "--kube-version", "1.35.0"]
    for i, values in enumerate(release["values"] or []):
        path = out / f"{chart}-{i}.yaml"
        path.write_text(values)
        options += ["-f", str(path)]
    subprocess.run(["helm", "lint", archive, *options], check=True)
    data = subprocess.check_output(["helm", "template", release["name"], archive, "--include-crds", *options])
    (out / f"{chart}.yaml").write_bytes(data)
    docs = [o for o in yaml.load_all(data, Loader=Loader) if o]
    objects[chart] = docs
    print(env, chart, release["version"], len(docs), flush=True)
    for obj in docs:
        if obj["kind"] == "CustomResourceDefinition":
            write_crd(obj["spec"], out)

stack = objects["kube-prometheus-stack"]
names = {o["metadata"]["name"] for o in stack if o["kind"] == "CustomResourceDefinition"}
for kind in ["prometheuses", "servicemonitors", "podmonitors", "prometheusrules"]:
    assert kind + ".monitoring.coreos.com" in names
assert any(o["kind"] == "Deployment" and o["metadata"]["name"].endswith("-operator") for o in stack)
assert any(o["kind"] == "Prometheus" for o in stack)

prom = next(o["spec"] for o in stack if o["kind"] == "Prometheus")
operator = next(o["spec"]["template"]["spec"]["containers"][0] for o in stack if o["kind"] == "Deployment")
prod = env == "prod"
assert prom["replicas"] == (2 if prod else 1)
assert prom["storage"]["volumeClaimTemplate"]["spec"]["resources"]["requests"]["storage"] == ("320Gi" if prod else "10Gi")
assert prom["resources"]["requests"] == ({"cpu": "800m", "memory": "3584Mi"} if prod else {"cpu": "350m", "memory": "768Mi"})
assert operator["resources"]["requests"] == ({"cpu": "200m", "memory": "384Mi"} if prod else {"cpu": "100m", "memory": "192Mi"})
assert "--config-reloader-cpu-request=50m" in operator["args"]
assert "--config-reloader-memory-request=64Mi" in operator["args"]
assert prom["retention"] == ("35d" if prod else "1d")
assert prom["retentionSize"] == ("260GB" if prod else "8GB")
assert prom["alerting"]["alertmanagers"] == [
    {"name": "alertmanager", "namespace": "monitoring", "port": "web", "apiVersion": "v2"}
]
for resource in ["podMonitor", "rule"]:
    assert prom[resource + "Selector"] == {"matchLabels": {"release": "monitoring"}}
    assert prom[resource + "NamespaceSelector"] == {}

mesh, = [yaml.safe_load(o["data"]["mesh"]) for o in objects["istiod"]
         if o["kind"] == "ConfigMap" and "mesh" in o["data"]]
assert mesh.get("defaultInboundHttpRetryPolicy") == {"attempts": 0}

gateway = next(o for o in objects["gateway"] if o["kind"] == "Deployment")["spec"]["template"]
assert gateway["metadata"]["labels"]["istio"] == "ingressgateway"
assert any(port["name"] == "http-envoy-prom" and port["containerPort"] == 15090
           for port in gateway["spec"]["containers"][0]["ports"])
annotations = gateway["metadata"]["annotations"]
assert 600 in json.loads(annotations["sidecar.istio.io/statsHistogramBuckets"])["istio"]
assert annotations["prometheus.io/scrape"] == "false"
