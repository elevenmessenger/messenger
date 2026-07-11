# 🤖

output "fleet_backup_bucket" {
  value = aws_s3_bucket.fleet_backup.bucket
}

output "cloudtrail_bucket" {
  value = aws_s3_bucket.trail_logs.bucket
}
