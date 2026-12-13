#!/usr/bin/env bash
# AWS CLI is just the S3 client. Both endpoints are private Ceph RGW.
set -eu
cd "$(dirname "$0")"
case "$1" in
  dev|prod) buckets="listing-media-a" ;;
  vault) buckets="listing-media-b catalog-backup-b" ;;
  *) exit 2 ;;
esac
for bucket in $buckets; do
  s3api() { aws --endpoint-url "${RGW_ENDPOINT:?}" s3api "$@" --bucket "$bucket"; }
  if [ "$1" = vault ]; then
    s3api create-bucket --object-lock-enabled-for-bucket
    s3api put-object-lock-configuration --object-lock-configuration \
      '{"ObjectLockEnabled":"Enabled","Rule":{"DefaultRetention":{"Mode":"COMPLIANCE","Days":40}}}'
  else
    s3api create-bucket
  fi
  s3api put-bucket-versioning --versioning-configuration Status=Enabled
  if [ "$1" != dev ] && [ "$bucket" != catalog-backup-b ]; then
    policy=$(sed "s/listing-media-a/$bucket/g" cdn-policy.json)
    s3api put-bucket-policy --policy "$policy"
  fi
done
