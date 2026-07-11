# 🤖

output "instances_bucket" {
  value = aws_s3_bucket.state["instances"].bucket
}

output "home_bucket" {
  value = aws_s3_bucket.state["home"].bucket
}
