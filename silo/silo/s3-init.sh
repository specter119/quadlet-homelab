#!/bin/sh
# Create stack-specific buckets and a user scoped to only those buckets in Silo.
#
# Requires either S3_BUCKET (single bucket, legacy stacks) or S3_BUCKETS (space-separated);
# when both are set, use their union. Idempotent: safe to re-run (policy attach may error once
# already applied; the explicit fallback below handles it).
set -eu

BUCKETS="${S3_BUCKET:-}"
if [ -n "${S3_BUCKETS:-}" ]; then
  BUCKETS="${BUCKETS:+$BUCKETS }$S3_BUCKETS"
fi
if [ -z "$(echo "$BUCKETS" | tr -d ' ')" ]; then
  echo "需要 S3_BUCKET 或 S3_BUCKETS" >&2
  exit 1
fi

mcli alias set local http://silo:9000 "$MINIO_ROOT_USER" "$MINIO_ROOT_PASSWORD" >/dev/null

mcli admin user add local "$S3_ACCESS_KEY" "$S3_SECRET_KEY"

for bucket in $BUCKETS; do
  policy="${bucket}-rw"

  mcli mb --ignore-existing "local/$bucket"

  cat >/tmp/policy.json <<JSON
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": ["s3:GetBucketLocation", "s3:ListBucket", "s3:ListBucketMultipartUploads"],
      "Resource": ["arn:aws:s3:::$bucket"]
    },
    {
      "Effect": "Allow",
      "Action": [
        "s3:GetObject",
        "s3:PutObject",
        "s3:DeleteObject",
        "s3:AbortMultipartUpload",
        "s3:ListMultipartUploadParts"
      ],
      "Resource": ["arn:aws:s3:::$bucket/*"]
    }
  ]
}
JSON

  mcli admin policy create local "$policy" /tmp/policy.json
  mcli admin policy attach local "$policy" --user "$S3_ACCESS_KEY" \
    || mcli admin user info local "$S3_ACCESS_KEY" | grep -qw "$policy"
done

echo "silo: bucket(s) [$BUCKETS] 已就绪"
