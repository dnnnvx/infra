data "cloudflare_zone" "main" {
  filter = {
    name = var.zone_name
  }
}

# Apex A record — placeholder, DDNS deployment keeps it updated
# Subdomains are static CNAMEs pointing here; DDNS propagates the real public IP transitively
# 192.0.2.1 (TEST-NET-1): Cloudflare rejects 0.0.0.0 on a proxied record
resource "cloudflare_dns_record" "apex" {
  zone_id = data.cloudflare_zone.main.zone_id
  name    = var.zone_name
  content = "192.0.2.1"
  type    = "A"
  ttl     = 1
  proxied = true

  lifecycle {
    ignore_changes = [content]
  }
}

resource "cloudflare_dns_record" "atproto" {
  count = var.atproto_did != null ? 1 : 0

  zone_id = data.cloudflare_zone.main.zone_id
  name    = "_atproto.${var.zone_name}"
  content = "did=${var.atproto_did}"
  type    = "TXT"
  ttl     = 300
  proxied = false
}

resource "cloudflare_dns_record" "cname_subdomains" {
  for_each = toset(var.cname_subdomains)

  zone_id = data.cloudflare_zone.main.zone_id
  name    = "${each.key}.${var.zone_name}"
  content = var.zone_name
  type    = "CNAME"
  ttl     = 1 # 1 = auto (TTL is ignored when proxied)
  proxied = true
}

# LAN-only services: public wildcard pointing at the private homelab-local Gateway IP,
# so browsers using DoH resolve them too. Unreachable from the internet (private IP, not proxied).
resource "cloudflare_dns_record" "local_wildcard" {
  count = var.local_gateway_ip != null ? 1 : 0

  zone_id = data.cloudflare_zone.main.zone_id
  name    = "*.local.${var.zone_name}"
  content = var.local_gateway_ip
  type    = "A"
  ttl     = 300
  proxied = false
}

# LAN devices reached directly rather than through the Gateway; a specific record wins over the wildcard
resource "cloudflare_dns_record" "local_hosts" {
  for_each = var.local_hosts

  zone_id = data.cloudflare_zone.main.zone_id
  name    = "${each.key}.local.${var.zone_name}"
  content = each.value
  type    = "A"
  ttl     = 300
  proxied = false
}
