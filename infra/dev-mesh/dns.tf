# 🤖 The two dev-mesh wildcards, in the Eleven DNSimple account (176940, zone
# 11ch.at). Env-outermost: everything dev sits under dev.11ch.at (docs/dev-mesh.md
# § Naming). TTL 60 so a node move propagates fast — dev churns.

variable "fi_node_ip" {
  description = "The Helsinki (Hetzner) node's public IP"
  type        = string
  default     = "157.180.123.183"
}

resource "dnsimple_zone_record" "ie_wildcard" {
  zone_name = "11ch.at"
  name      = "*.ie.dev"
  type      = "A"
  value     = aws_eip.ie_node.public_ip
  ttl       = 60
}

resource "dnsimple_zone_record" "fi_wildcard" {
  zone_name = "11ch.at"
  name      = "*.fi.dev"
  type      = "A"
  value     = var.fi_node_ip
  ttl       = 60
}
