# 🤖 A temporary diagnostic: S3 request metrics on the buckets that take
# Eleven's writes, to find what makes the ~3 million billable requests a
# month (about $15 of a ~$27 AWS bill since at least September). The
# suspect is Litestream (replication, snapshots, retention LISTs) plus the
# hibernation leases; these metrics say which bucket, and which kind of
# request, before anything is tuned.
#
# Its own root, with only the AWS provider, so applying or destroying it can
# never touch infra/prod's DNS records or bucket settings. Each bucket's
# request metrics publish about 16 CloudWatch metrics (~$4.80 a month per
# bucket, billed hourly), so this is meant to live for a few days:
#
#   cd infra/s3-request-metrics
#   AWS_PROFILE=eleven-dev tofu init && AWS_PROFILE=eleven-dev tofu apply
#   ... read CloudWatch: namespace AWS/S3, FilterId EntireBucket ...
#   AWS_PROFILE=eleven-dev tofu destroy
#
# Then delete this directory in the PR that acts on the findings.

terraform {
  required_version = ">= 1.10"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  backend "s3" {
    bucket       = "eleven-tofu-state-427880590669"
    key          = "s3-request-metrics/terraform.tfstate"
    region       = "eu-west-1"
    use_lockfile = true
  }
}

provider "aws" {
  region = "eu-west-1"
}

locals {
  account_id = "427880590669"
  buckets = [
    "eleven-prod-fleet-backup-${local.account_id}", # elevenbox's Litestream
    "eleven-prod-instances-${local.account_id}",    # Carloku fleet eleven's replication + hibernation leases
    "eleven-dev-instances-${local.account_id}",     # dev instances
    "eleven-dev-mesh-${local.account_id}",          # the dev mesh boxes
    "eleven-status-${local.account_id}",            # the old status site's publisher
  ]
}

resource "aws_s3_bucket_metric" "entire_bucket" {
  for_each = toset(local.buckets)
  bucket   = each.value
  name     = "EntireBucket"
}
