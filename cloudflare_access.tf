# =============================================================================
# Zero Trust Access - Identity Providers
# =============================================================================

# Google OAuth (primary authentication)
resource "cloudflare_zero_trust_access_identity_provider" "google" {
  account_id = var.cloudflare_account_id
  name       = "Google"
  type       = "google"

  config = {
    client_id     = var.google_oauth_client_id
    client_secret = var.google_oauth_client_secret
  }
}

# =============================================================================
# Zero Trust Access - Reusable Policy
# =============================================================================

resource "cloudflare_zero_trust_access_policy" "owner" {
  account_id = var.cloudflare_account_id
  name       = "Owner"
  decision   = "allow"

  include = [{
    email = {
      email = var.owner_email
    }
  }]
}

# =============================================================================
# Zero Trust Access - Service Tokens
# =============================================================================

# calendar-updater が stencil のレンダリングを呼ぶためのトークン。
#
# 期限を付けない。calendar-updater は人の見ていない所で毎時動くので、期限で
# 切れると YouTube のサムネイルが黙って止まる。漏れても出来るのは stencil の
# レンダリングだけで、止めるにはこの resource を作り直す (taint) か、stencil の
# CF_ACCESS_SERVICE_TOKENS から Client ID を外す。
resource "cloudflare_zero_trust_access_service_token" "stencil_calendar_updater" {
  account_id = var.cloudflare_account_id
  name       = "stencil: calendar-updater"
  duration   = "forever"
}

# サービストークンは人ではないので、decision は non_identity (Service Auth)。
resource "cloudflare_zero_trust_access_policy" "stencil_calendar_updater" {
  account_id = var.cloudflare_account_id
  name       = "stencil: calendar-updater (service token)"
  decision   = "non_identity"

  include = [{
    service_token = {
      token_id = cloudflare_zero_trust_access_service_token.stencil_calendar_updater.id
    }
  }]
}

# StackChan (自宅 LAN の MCP ゲートウェイ経由) が shelf と pi-bridge の /mcp を
# 呼ぶための専用サービストークン。
#
# 期限を付けない。漏れても止めるにはこの resource を作り直す (taint) か、
# shelf の CF_ACCESS_SERVICE_TOKENS と pi-bridge の service_token_sha256s から
# Client ID を外す。
resource "cloudflare_zero_trust_access_service_token" "stackchan" {
  account_id = var.cloudflare_account_id
  name       = "stackchan: shelf & pi-bridge"
  duration   = "forever"
}

resource "cloudflare_zero_trust_access_policy" "stackchan" {
  account_id = var.cloudflare_account_id
  name       = "stackchan: shelf & pi-bridge (service token)"
  decision   = "non_identity"

  include = [{
    service_token = {
      token_id = cloudflare_zero_trust_access_service_token.stackchan.id
    }
  }]
}

# TASK-222: pi-bridge が shelf のタスクイベントを取得するための既存サービストークン。
# トークン本体は Cloudflare 側で作成済みのため読み取り専用で参照し、
# Client ID の SHA-256 で対象を固定する。
data "cloudflare_zero_trust_access_service_token" "pi_bridge_task_events" {
  account_id = var.cloudflare_account_id
  filter = {
    name = "pi-bridge-task-events"
  }
  lifecycle {
    postcondition {
      condition = (
        self.name == "pi-bridge-task-events" &&
        sha256(self.client_id) == "d26f4771c59e3c2dcd4c1193f9dbc9e93dae075daa63e24de94795cefd43957a"
      )
      error_message = "Expected existing Cloudflare Access service token pi-bridge-task-events."
    }
  }
}

resource "cloudflare_zero_trust_access_policy" "pi_bridge_task_events" {
  account_id = var.cloudflare_account_id
  name       = "pi-bridge-task-events (service token)"
  decision   = "non_identity"

  include = [{
    service_token = {
      token_id = data.cloudflare_zero_trust_access_service_token.pi_bridge_task_events.id
    }
  }]
}

# =============================================================================
# Zero Trust Access - Applications
# =============================================================================

locals {
  # Managed OAuth。アプリの /mcp (リモートの MCP サーバー) に、claude.ai などの
  # MCP クライアントが OAuth で入れるようにする。Access が OAuth の認可サーバーに
  # なり、アプリには今までと同じ Cf-Access-Jwt-Assertion が届く (aud も同じ)。
  # ポリシー (Owner) はブラウザーのログインと同じ物が掛かる。
  #
  # 有効にすると、未認証のブラウザーでない要求への応答が 302 から 401 に変わる。
  # CLI が使う `cloudflared access login` / `access token` に響かないかは、
  # 適用の後で確かめる (響くなら CLI はサービストークンで使う)。
  mcp_oauth_configuration = {
    enabled = true
    dynamic_client_registration = {
      enabled = true
      # Claude Code などの手元のクライアントは、loopback の空きポートに戻る。
      allow_any_on_localhost = true
      allow_any_on_loopback  = true
      # ホスト型のクライアントの戻り先。ここに無い先には登録させない。
      allowed_uris = [
        "https://claude.ai/api/mcp/auth_callback",
        "https://claude.com/api/mcp/auth_callback",
        "https://chatgpt.com/connector_platform_oauth_redirect",
        "https://chatgpt.com/connector/oauth/*",
        # Meta AI (agent.meta.ai) のコネクタ。
        "https://agent.meta.ai/api/hatch/oauth/callback",
        # Gemini (Web) のカスタムコネクタ。戻り先は利用者ごとに決まる。
        # Gemini は登録の時に複数の戻り先 (3 つのホスト × /r/ と /a/) をまとめて送り、
        # Access は 1 つでも許可に無ければ登録ごと拒む。ホストを /* で開けると、ほかの
        # 利用者のコネクタも登録できてしまうので、この利用者の物だけを並べる。
        "https://oauth-redirect.googleusercontent.com/r/user_bound_custom-mcp-5ca96b367d9a7398f2abc592",
        "https://oauth-redirect.googleusercontent.com/a/user_bound_custom-mcp-5ca96b367d9a7398f2abc592",
        "https://oauth-redirect-sandbox.googleusercontent.com/r/user_bound_custom-mcp-5ca96b367d9a7398f2abc592",
        "https://oauth-redirect-sandbox.googleusercontent.com/a/user_bound_custom-mcp-5ca96b367d9a7398f2abc592",
        "https://oauth-redirect-test.googleusercontent.com/r/user_bound_custom-mcp-5ca96b367d9a7398f2abc592",
        "https://oauth-redirect-test.googleusercontent.com/a/user_bound_custom-mcp-5ca96b367d9a7398f2abc592",
        # Google Antigravity (CLI / App / IDE と Remote Agents)。
        "https://antigravity.google/oauth-callback",
        "https://antigravity.google.com/oauth/callback",
      ]
    }
    grant = {
      # トークンは短く、更新のたびに Access がポリシーを見直す。
      access_token_lifetime = "15m"
      session_duration      = "168h"
    }
  }

  access_applications = {
    # WSL Pi Bridge: Google Owner login + StackChan service token (allowed only
    # when its Client ID SHA256 is registered in pi-bridge's service_token_sha256s).
    pi-bridge = {
      name                = "Muse Pi Bridge"
      domain              = local.bridge_host
      service_policies    = ["stackchan"]
      oauth_configuration = local.mcp_oauth_configuration
    }
    yuniview = {
      name   = "yuniview"
      domain = "yuniview.${var.zone_name}"

      oauth_configuration = local.mcp_oauth_configuration
    }
    shelf = {
      name   = "shelf"
      domain = "shelf.${var.zone_name}"

      # StackChan が shelf の tasks/db を /mcp 経由で扱うためのサービストークンと、
      # pi-bridge がタスクイベントを取得するためのサービストークン。
      # shelf 側は CF_ACCESS_SERVICE_TOKENS に Client ID を載せた物だけを通す。
      service_policies = ["stackchan", "pi_bridge_task_events"]

      oauth_configuration = local.mcp_oauth_configuration
    }
    # 配信予約は本人の Google ログインのみ。同期処理は HTTP を経由しない。
    schedule = {
      name   = "schedule"
      domain = "schedule.${var.zone_name}"

      oauth_configuration = local.mcp_oauth_configuration
    }
    stencil = {
      name   = "stencil"
      domain = "stencil.${var.zone_name}"

      # 人のいないコード (calendar-updater) が Access のサービストークンで入る。
      # stencil の側は、トークンの Client ID を CF_ACCESS_SERVICE_TOKENS に載せた物だけ
      # 通し、通した物にもレンダリングの入口 (POST /api/templates/:id/render) しか
      # 呼ばせない。
      service_policies = ["stencil_calendar_updater"]

      # /mcp (リモートの MCP)。shelf と同じ。
      oauth_configuration = local.mcp_oauth_configuration
    }
  }
}

resource "cloudflare_zero_trust_access_application" "apps" {
  for_each = local.access_applications

  zone_id          = data.cloudflare_zone.main.zone_id
  name             = each.value.name
  domain           = each.value.domain
  type             = "self_hosted"
  session_duration = "24h"

  allowed_idps              = [cloudflare_zero_trust_access_identity_provider.google.id]
  auto_redirect_to_identity = true

  # Owner (人のログイン) の後ろに、アプリのサービストークンのポリシーを並べる。
  #
  # ポリシーの id (適用するまで分からない値) を locals の中に入れて try() で
  # 取り出すと、policies 全体が「分からない値」になり、provider が plan で
  # 落ちる (Value Conversion Error)。locals には名前だけを置き、並べるかどうかを
  # 分かっている値で決める。
  policies = concat(
    [{
      id         = cloudflare_zero_trust_access_policy.owner.id
      precedence = 1
    }],
    contains(try(each.value.service_policies, []), "stencil_calendar_updater") ? [{
      id         = cloudflare_zero_trust_access_policy.stencil_calendar_updater.id
      precedence = 2
    }] : [],
    contains(try(each.value.service_policies, []), "stackchan") ? [{
      id         = cloudflare_zero_trust_access_policy.stackchan.id
      precedence = 2
    }] : [],
    contains(try(each.value.service_policies, []), "pi_bridge_task_events") ? [{
      id         = cloudflare_zero_trust_access_policy.pi_bridge_task_events.id
      precedence = 3
    }] : [],
  )

  # 指定したアプリだけ。無ければ Access は OAuth を受けない。
  oauth_configuration = try(each.value.oauth_configuration, null)
}

