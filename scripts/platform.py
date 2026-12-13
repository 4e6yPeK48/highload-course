"""Render exactly the helm_release inputs Terraform planned with mock providers."""
import json
import subprocess
import sys
from pathlib import Path

import yaml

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
    command = [
        "helm", "template", release["name"], chart, "--repo", release["repository"],
        "--version", release["version"], "--namespace", release["namespace"],
        "--include-crds", "--kube-version", "1.35.0",
    ]
    for i, values in enumerate(release["values"] or []):
        path = out / f"{chart}-{i}.yaml"
        path.write_text(values)
        command += ["-f", str(path)]
    data = subprocess.check_output(command)
    (out / f"{chart}.yaml").write_bytes(data)
    docs = [o for o in yaml.load_all(data, Loader=Loader) if o]
    objects[chart] = docs
    print(env, chart, release["version"], len(docs), flush=True)
    for obj in docs:
        if obj["kind"] != "CustomResourceDefinition":
            continue
        spec = obj["spec"]
        for version in spec["versions"]:
            if version["served"] and "schema" in version:
                filename = f'{spec["names"]["kind"].lower()}_{version["name"]}.json'
                (out / filename).write_text(json.dumps(version["schema"]["openAPIV3Schema"]))

stack = objects["kube-prometheus-stack"]
names = {o["metadata"]["name"] for o in stack if o["kind"] == "CustomResourceDefinition"}
for kind in ["prometheuses", "servicemonitors", "podmonitors", "prometheusrules"]:
    assert kind + ".monitoring.coreos.com" in names
assert any(o["kind"] == "Deployment" and o["metadata"]["name"].endswith("-operator") for o in stack)
assert any(o["kind"] == "Prometheus" for o in stack)
