# 🤖

output "ie_node_ip" {
  description = "The Dublin node's stable public IP (the *.ie.dev.11ch.at target)"
  value       = aws_eip.ie_node.public_ip
}

output "mesh_bucket" {
  value = aws_s3_bucket.mesh.bucket
}

# The Helsinki node's scoped S3 credential. Secret is sensitive — read it with
# `tofu output -raw fi_node_secret_key` and seal it straight into the vault
# (never commit, never echo into a shared transcript).
output "fi_node_access_key_id" {
  value = aws_iam_access_key.fi_node.id
}

output "fi_node_secret_key" {
  value     = aws_iam_access_key.fi_node.secret
  sensitive = true
}
