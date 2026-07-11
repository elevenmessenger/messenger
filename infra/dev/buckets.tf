# 🤖 The two state buckets. Same posture for both: versioned, keep the last
# 5 noncurrent versions (1-day linger is a lifecycle floor, not a cap), and
# Block Public Access — the plan's "design as if public, configure as private"
# line. Contents are client-side ciphertext either way.

locals {
  buckets = {
    # Litestream replication targets, one prefix per instance host.
    instances = "eleven-dev-instances-${local.account_id}"
    # home's vault store (the s3Store backend, #550 Part 1).
    home = "eleven-dev-home-${local.account_id}"
  }
}

resource "aws_s3_bucket" "state" {
  for_each = local.buckets
  bucket   = each.value
}

resource "aws_s3_bucket_versioning" "state" {
  for_each = local.buckets
  bucket   = aws_s3_bucket.state[each.key].id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "state" {
  for_each = local.buckets
  bucket   = aws_s3_bucket.state[each.key].id

  rule {
    id     = "keep-last-5-noncurrent"
    status = "Enabled"

    filter {}

    noncurrent_version_expiration {
      noncurrent_days           = 1
      newer_noncurrent_versions = 5
    }
  }
}

resource "aws_s3_bucket_public_access_block" "state" {
  for_each = local.buckets
  bucket   = aws_s3_bucket.state[each.key].id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}
