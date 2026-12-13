#!/usr/bin/env bash
# After bootstrap and host placement, before the first S3 write.
set -eu
case "$1" in
  prod|vault)
    ceph osd crush rule create-replicated board default rack
    ceph config set global osd_pool_default_crush_rule \
      "$(ceph osd crush rule dump board -f json | python3 -c 'import json,sys; print(json.load(sys.stdin)["rule_id"])')"
    ceph config set global osd_pool_default_size 3
    ceph config set global osd_pool_default_min_size 2
    for pool in $(ceph osd pool ls); do
      ceph osd pool set "$pool" crush_rule board
      ceph osd pool set "$pool" size 3
      ceph osd pool set "$pool" min_size 2
    done ;;
  dev) : ;; # cephadm bootstrap --single-host-defaults
  *) exit 2 ;;
esac
