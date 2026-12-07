# Google Drive へのバックアップに共通で使う土台。
#
# rclone の設定 (agenix の秘密から生成) と、暗号化前の一時置き場を用意する。
# 実際のバックアップは postgresql-backup.nix が行う。
#
# 以前は incus-backup.nix として Incus / n8n のバックアップも担っていたが、
# n8n・Incus ともに廃止したため共通土台として分離した。

{ config, pkgs, lib, ... }:

let
  # rclone config path (generated from agenix secret)
  rclone_config_path = "/var/lib/rclone/rclone.conf";

  # Script to generate rclone config from agenix secret
  rcloneConfigScript = pkgs.writeShellScript "rclone-config-setup" ''
    mkdir -p /var/lib/rclone
    chown root:wheel /var/lib/rclone
    chmod 770 /var/lib/rclone
    cp ${config.age.secrets.rclone-config.path} ${rclone_config_path}
    chown root:wheel ${rclone_config_path}
    chmod 660 ${rclone_config_path}
  '';

in
{
  # 暗号化前の一時置き場。平文が他のユーザーから読めないよう 0700 にする。
  systemd.tmpfiles.rules = [
    "d /var/lib/backups/staging 0700 yuniruyuni users -"
  ];

  # Install rclone and helper scripts
  environment.systemPackages = [
    pkgs.rclone
    pkgs.age
  ];

  # rclone config setup service (runs before backup)
  systemd.services.rclone-config-setup = {
    description = "Setup rclone configuration from agenix secret";
    wantedBy = [ "multi-user.target" ];
    # agenix の置き場のパスは変わらないので、秘密を入れ替えてもこのユニットは
    # 変わらず、デプロイで再実行されない。暗号文の指紋を持たせて、秘密が
    # 変わったらコピーし直させる。
    restartTriggers = [ (builtins.hashFile "sha256" ../secrets/rclone-config.age) ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = rcloneConfigScript;
      RemainAfterExit = true;
    };
  };
}
