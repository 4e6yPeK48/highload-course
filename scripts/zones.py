"""Read-only post-rollout check for the three-zone production cluster."""
from collections import Counter
import json
import subprocess
import sys

import yaml


def verify(name, desired, ready):
    if sum(ready) != desired or max(ready) - min(ready) > 1:
        raise ValueError(f"{name}: expected {desired} Ready with maxSkew <= 1, got {ready}")


def get(kind, *args):
    cmd = ["kubectl", "--context", "board-prod", "get", kind, *args, "-o", "json"]
    return json.loads(subprocess.check_output(cmd))["items"]


def main():
    with open("deploy/board/values-prod.yaml") as stream:
        values = yaml.safe_load(stream)
    apps = {name: v["replicas"] for name, v in values.items() if "replicas" in v}
    zones = ["ru-central1-a", "ru-central1-b", "ru-central1-d"]
    nodes = {n["metadata"]["name"]: n["metadata"]["labels"]["topology.kubernetes.io/zone"]
             for n in get("nodes")}
    errors = []
    for ns, targets in [("board", apps), ("istio-ingress", {"istio-ingressgateway": 9})]:
        deployments = {d["metadata"]["name"]: d for d in get("deployments", "-n", ns)}
        pods = get("pods", "-n", ns)
        for name, minimum in targets.items():
            dep = deployments[name]
            desired = dep["spec"]["replicas"]
            maximum = values.get(name, {}).get("hpa", {}).get("max", minimum)
            selector = dep["spec"]["selector"]["matchLabels"]
            ready = Counter()
            for pod in pods:
                meta = pod["metadata"]
                if meta.get("deletionTimestamp") or not selector.items() <= meta["labels"].items():
                    continue
                if any(c["type"] == "Ready" and c["status"] == "True"
                       for c in pod["status"].get("conditions", [])):
                    ready[nodes[pod["spec"]["nodeName"]]] += 1
            counts = [ready[z] for z in zones]
            print(name, dict(zip(zones, counts)))
            if not minimum <= desired <= maximum or dep["status"].get("updatedReplicas") != desired:
                errors.append(f"{name}: check replica target or unfinished rollout")
            try:
                verify(name, desired, counts)
            except ValueError as err:
                errors.append(str(err))
    if errors:
        sys.exit("\n".join(errors))


if __name__ == "__main__":
    main()
