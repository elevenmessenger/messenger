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

# The dev home server lives on elevenmessenger.com (mirroring prod's
# home.elevenmessenger.com), not 11ch.at — the WebAuthn RP identity, and where
# native dev alts point HomeClient. No wildcard on this zone, so it needs its
# own record. It runs on the Dublin (ie) box, the dev "primary" that also hosts
# the global home + the ie cloud provisioner. Same DNSimple account (176940).
resource "dnsimple_zone_record" "home_dev" {
  zone_name = "elevenmessenger.com"
  name      = "home.dev"
  type      = "A"
  value     = aws_eip.ie_node.public_ip
  ttl       = 60
}
