#!/usr/bin/env bash
# No kubeconfig, real providers, remote state or docker daemon required.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

python3 -B scripts/test_zones.py
for root in terraform platform; do
  terraform -chdir="infra/$root" fmt -check -recursive
  terraform -chdir="infra/$root" init -backend=false -input=false -lockfile=readonly
  terraform -chdir="infra/$root" validate
done
helm dependency build deploy/board
for env in dev prod; do
  dir="$tmp/$env"
  mkdir "$dir"
  terraform -chdir=infra/terraform test -var-file="envs/$env.tfvars"
  terraform -chdir=infra/platform test -var-file="envs/$env.tfvars" -verbose -json > "$dir/plan" || {
    cat "$dir/plan"
    exit 1
  }
  python3 scripts/platform.py "$env" "$dir" < "$dir/plan"
  values="deploy/board/values-$env.yaml"
  helm lint deploy/board -f "$values"
  helm template board deploy/board -n board -f "$values" --kube-version 1.35.0 |
    tee "$dir/board.yaml" |
    kubeconform -strict -summary -kubernetes-version 1.35.0 -schema-location default \
      -schema-location "$dir/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json"
  python3 scripts/capacity.py "$env" "$dir"
done

for f in infra/storage/*.sh; do bash -n "$f"; done
bash infra/storage/data.sh dev 0 config
for n in 0 1 2; do bash infra/storage/data.sh prod "$n" config; done
docker compose -f infra/storage/vault.yaml config -q
python3 -m json.tool infra/storage/index.json >/dev/null
python3 - <<'PYTEST'
import json
with open("infra/storage/cdn-policy.json") as f:
    rule, = json.load(f)["Statement"]
assert rule["Effect"] == "Allow" and rule["Action"] == "s3:GetObject"
assert rule["Principal"] == {"AWS": "arn:aws:iam:::user/board-cdn"}
assert set(rule["Resource"]) == {
    f"arn:aws:s3:::listing-media-a/variants/webp-v1/*/{name}.webp" for name in ("thumb", "card")
}
PYTEST
for site in dev prod vault; do
  python3 infra/storage/ceph.py "$site" | python3 -c '
import sys, yaml
docs = list(yaml.safe_load_all(sys.stdin))
hosts = [o for o in docs if o["service_type"] == "host"]
osd = next(o for o in docs if o["service_type"] == "osd")
dev = sys.argv[1] == "dev"
assert len({h["addr"] for h in hosts}) == (1 if dev else 24)
assert len({h["location"]["rack"] for h in hosts if "mon" in h["labels"]}) == (1 if dev else 3)
assert len(osd["spec"]["data_devices"]["paths"]) == (2 if dev else 4)
print(sys.argv[1], "cephadm inventory OK")' "$site"
done
