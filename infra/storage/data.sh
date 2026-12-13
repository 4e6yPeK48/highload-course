#!/usr/bin/env bash
# Run on data-N after provisioning disks and TLS, or locally with "config".
set -eu
cd "$(dirname "$0")"
case "$1" in
  prod)
    export RF=3 ISR=2 SEARCH_MEMORY=96g KAFKA_MEMORY=16g CACHE_MEMORY=2g CACHE_SIZE=1gb
    export SEARCH_HEAP="-Xms30g -Xmx30g" KAFKA_HEAP="-Xms4g -Xmx4g"
    export SEEDS=10.40.0.10,10.40.1.10,10.40.2.10 MANAGERS=data-0,data-1,data-2
    export VOTERS=0@10.40.0.10:9094,1@10.40.1.10:9094,2@10.40.2.10:9094
    ;;
  dev)
    export RF=1 ISR=1 SEARCH_MEMORY=4g KAFKA_MEMORY=2g CACHE_MEMORY=256m CACHE_SIZE=128mb
    export SEARCH_HEAP="-Xms1g -Xmx1g" KAFKA_HEAP="-Xms512m -Xmx512m"
    export SEEDS=10.40.0.10 MANAGERS=data-0 VOTERS=0@10.40.0.10:9094
    ;;
  *) exit 2 ;;
esac
export NODE="$2" IP="10.40.$2.10"
case "$3" in
  config) KRAFT_ID=MkU3OEVBNTcwNTJENDM2Qk docker compose config --quiet ;;
  up)
    : "${KRAFT_ID:?set one random Kafka UUID for this cluster}"
    mountpoint -q /srv/events && mountpoint -q /srv/search || exit 1
    docker compose up -d ;;
  topics)
    : "${KRAFT_ID:?}"
    for topic in listing.changed.v1 photo.accepted.v1; do
      docker compose exec -T events /opt/kafka/bin/kafka-topics.sh \
        --bootstrap-server "$IP:9093" --command-config /etc/kafka/secrets/admin.properties \
        --create --if-not-exists --topic "$topic" --partitions "$(( RF * 20 ))" \
        --replication-factor "$RF" --config min.insync.replicas="$ISR" --config retention.ms=259200000
    done ;;
  *) exit 2 ;;
esac
