# Agenix secrets configuration
# This file defines which age keys can decrypt which secrets
#
# To encrypt a secret:
#   cd nixos/secrets
#   nix run github:ryantm/agenix -- -e <secret-name>.age
#
# Or using EDITOR:
#   EDITOR=vim nix run github:ryantm/agenix -- -e <secret-name>.age
#
# To rekey all secrets (after changing keys):
#   nix run github:ryantm/agenix -- -r

let
  # VPS SSH RSA-4096 ホスト鍵 (2026-12-03 移行: age X25519 → SSH RSA)
  #
  # 以前は Ed25519 ホスト鍵を ssh-to-age で変換した age 公開鍵を使っていた。
  # NSA CNSA 2.0 勧告 (PP-26-4956) を受け、256 ビット楕円曲線への依存を排除
  # するため RSA-4096 ホスト鍵の SSH 公開鍵をそのまま使う。
  # age は ssh-rsa 公開鍵を recipient として直接扱える。
  vps = "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAACAQDSyCA2ntqJ3mq+flXhggtisWqeDsSdpBnNG7gkVnvishiW9J5uyrrmgB/gjS8QCiqE7vsm37H/RNZIa6bvWdybXdD+WzOeSEGUhvoC891D8EbooDuZ5mB5YVvL3RwBoj3FvHYSuf0YkWLXSMoloMvGYRLxMWxLUzZE1aLBGEJCCqxQXIpqN8kf9njoeqZs0Dv05PJ3MRLGw8hjgOmK01U2vGVpyFOBOsagDacXqpy8hv2zfyim3PQ+feYMx18NWK8jeo/Q/M4BaysoFSsQBYJ0TY5HuHU623kpSi3w3vOYnqTUBp5g5Egj3CrMC+GF1gHW7QyLj4kVVLEp56LDoS+PWQPTA8qD3PC7vvlr/qWr6bqzDhfcXlC80uivt3UjjNm+06vSa+Hi/vboH8J7RSVxt5Wd5OB4Pd2EeXpJV7bMKT7qFg0uf8JpI7xBvr1EiIGFRi6hlQlGF6d/+MdNfBPYuLv00CIDOl6nTNrs8EtUt13lECCekrHvieZJMnh6pVxr47ilRGV2ifVr/TUbs1AI/L0JmPbMkT1iS3/sl6+yuPWZrlMkOcdjQlqSkZXBp6rzB6HS/ln5noN0qpHl8J+oI9sbnCdpvCLACXhElutti49AuUr2QW3E0/syjD+6446tlIcVbKr+nMekG92uQ+NG8LECGY21bZh+sTzv6mdgxQ== root@vps";

  # 1Password infrastructure-admin key (disaster recovery, for rekeying when VPS changes)
  onepassword = "age1t5u8r467lwp2t5d0qjr38va4nmly3wyg5k9fwttaakmu66q4zyvqq58qav";

  # Systems that need to decrypt secrets at runtime
  systems = [ vps ];

  # Admins who can rekey secrets
  admins = [ onepassword ];
in
{
  # Cloudflared tunnel token
  "cloudflared-token.age".publicKeys = systems ++ admins;

  # n8n encryption key
  "n8n-encryption-key.age".publicKeys = systems ++ admins;

  # Mackerel API key
  "mackerel-api-key.age".publicKeys = systems ++ admins;

  # rclone config for Google Drive backup
  "rclone-config.age".publicKeys = systems ++ admins;

  # yunirun がアプリ側の秘密 (secrets/<ENV_NAME>.age) を復号するための age 秘密鍵。
  #
  # ホスト鍵 (vps) とは別に持つ。ホスト鍵は ssh のホスト鍵から導いているので
  # ホストを作り直すと変わるが、アプリのリポジトリにある暗号文は人が暗号化した
  # もので、鍵が変わると全アプリで暗号化し直しになる。
  #
  # 対応する公開鍵: age1uar0qhs2aev0s56rh6ckp6exrt76xk7revwpqfgtkwhgu9w4nu5q9eekgs
  "yunirun-secrets-key.age".publicKeys = systems ++ admins;

  # PostgreSQL DB passwords (per-app: owner + app user)
}
