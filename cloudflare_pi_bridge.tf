# TASK-171: the WSL connector is NOT the VPS tunnel in cloudflare.tf.
# Discover it from the read-only SSH record, then pin it to the connector
# observed on WSL. Neither the SSH DNS record nor the connector secret is managed here.
locals {
  wsl_host       = "wsl.${var.zone_name}"
  bridge_host    = "pi-bridge.${var.zone_name}"
  wsl_tunnel_id  = trimsuffix(trimsuffix(data.cloudflare_dns_record.wsl_ssh.content, "."), ".cfargotunnel.com")
  wsl_import_id  = "${var.cloudflare_account_id}/${local.wsl_tunnel_id}"
  bridge_service = "http://127.0.0.1:8765"
}

data "cloudflare_dns_record" "wsl_ssh" {
  zone_id = data.cloudflare_zone.main.zone_id
  filter = {
    name = { exact = local.wsl_host }
    type = "CNAME"
  }
  lifecycle {
    postcondition {
      condition = (
        self.proxied && self.name == local.wsl_host &&
        endswith(trimsuffix(self.content, "."), ".cfargotunnel.com") &&
        sha256(trimsuffix(trimsuffix(self.content, "."), ".cfargotunnel.com")) == "34a14b8a4c0dd01936bf368d78ad80f07dbb8198b512730c0f157876f8e05006"
      )
      error_message = "The WSL SSH record no longer points at the verified WSL connector. Do not import or change it."
    }
  }
}

data "cloudflare_zero_trust_tunnel_cloudflared" "wsl" {
  account_id = var.cloudflare_account_id
  tunnel_id  = local.wsl_tunnel_id
}

# Import only the configuration. Importing the connector itself would publish
# the origin IPs of its active connections in public plan comments and would
# give this module control over the lifetime of the existing SSH tunnel.

# Do not mint a credential in Terraform: the secret would enter state.
# Owner creates this dedicated token directly in Access and stores it in Muse's vault.
locals {
  muse_token_name = "Muse Pi Bridge"
  muse_tokens     = [for t in data.cloudflare_zero_trust_access_service_tokens.muse.result : t if t.name == local.muse_token_name && t.enabled == true]
}

data "cloudflare_zero_trust_access_service_tokens" "muse" {
  account_id = var.cloudflare_account_id
  name       = local.muse_token_name
  max_items  = 2
}

resource "cloudflare_zero_trust_access_policy" "muse" {
  account_id = var.cloudflare_account_id
  name       = "Muse Pi Bridge (service token only)"
  decision   = "non_identity"
  include    = [{ service_token = { token_id = one(local.muse_tokens).id } }]
  lifecycle {
    precondition {
      condition     = length(local.muse_tokens) == 1
      error_message = "Exactly one enabled dedicated service token named Muse Pi Bridge is required."
    }
  }
}

# No browser Owner policy, OAuth, wildcard path or bypass on this application.
resource "cloudflare_zero_trust_access_application" "muse" {
  zone_id          = data.cloudflare_zone.main.zone_id
  name             = "Muse Pi Bridge"
  domain           = local.bridge_host
  type             = "self_hosted"
  session_duration = "15m"
  policies         = [{ id = cloudflare_zero_trust_access_policy.muse.id, precedence = 1 }]
}

# Tunnel configuration is a full replacement in the Cloudflare API. Reject
# unrecognised changes at both plan and apply, rather than dropping a route.
data "cloudflare_zero_trust_tunnel_cloudflared_config" "wsl_before" {
  account_id = var.cloudflare_account_id
  tunnel_id  = local.wsl_tunnel_id
}

locals {
  wsl_before = data.cloudflare_zero_trust_tunnel_cloudflared_config.wsl_before.config
  wsl_routes = [for r in local.wsl_before.ingress : [r.hostname == null ? "" : r.hostname, r.service]]
  ssh_route  = [local.wsl_host, "ssh://localhost:22"]
  last_route = ["", "http_status:404"]
}

import {
  to = cloudflare_zero_trust_tunnel_cloudflared_config.wsl
  id = local.wsl_import_id
}

resource "cloudflare_zero_trust_tunnel_cloudflared_config" "wsl" {
  account_id = var.cloudflare_account_id
  tunnel_id  = data.cloudflare_zero_trust_tunnel_cloudflared.wsl.id
  config = {
    ingress = [
      { hostname = local.wsl_host, service = local.ssh_route[1] },
      {
        hostname = local.bridge_host
        service  = local.bridge_service
        origin_request = {
          access = {
            required  = true
            team_name = "yuniruyuni"
            aud_tag   = [cloudflare_zero_trust_access_application.muse.aud]
          }
        }
      },
      { service = local.last_route[1] }
    ]
  }
  lifecycle {
    prevent_destroy = true
    precondition {
      condition = (
        data.cloudflare_zero_trust_tunnel_cloudflared.wsl.config_src == "cloudflare" &&
        (local.wsl_routes == [local.ssh_route, local.last_route] ||
        local.wsl_routes == [local.ssh_route, [local.bridge_host, local.bridge_service], local.last_route]) &&
        local.wsl_before.origin_request == null &&
        alltrue([for r in local.wsl_before.ingress : (r.path == null || r.path == "") && (r.hostname == local.bridge_host || r.origin_request == null)])
      )
      error_message = "WSL ingress is not the reviewed SSH plus 404 configuration (with or without Pi Bridge). Refusing to replace it."
    }
  }
}

resource "cloudflare_dns_record" "muse" {
  zone_id    = data.cloudflare_zone.main.zone_id
  name       = local.bridge_host
  type       = "CNAME"
  content    = "${data.cloudflare_zero_trust_tunnel_cloudflared.wsl.id}.cfargotunnel.com"
  proxied    = true
  ttl        = 1
  depends_on = [cloudflare_zero_trust_tunnel_cloudflared_config.wsl]
}
