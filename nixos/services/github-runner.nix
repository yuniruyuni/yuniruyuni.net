# GitHub Actions self-hosted runner (エフェメラル、個人アカウント単位)
#
# privateリポジトリのCIコスト削減のため、VPS上にself-hosted runnerを設置する。
# エフェメラルモードを使い、ジョブごとにクリーンな環境を保証する。
#
# ■ トークンについて
#
# tokenFile には fine-grained PAT を置く。PAT は Repository permissions の
# Administration: Read and Write が必要。エフェメラルモードでは runner が毎回
# 再登録されるため、1時間で切れる registration token は使えない。
#
# ■ podman/docker について
#
# VPS には podman が dockerCompat で入っている (configuration.nix)。
# runner から docker コマンドが使えるよう podman を extraPackages に入れる。
# rootless podman のソケットに繋ぐため DOCKER_HOST を設定する。

{ config, pkgs, ... }:

let
  # 全 runner 共通の設定。リポジトリごとに url だけ変える。
  commonRunner = {
    enable = true;
    tokenFile = config.age.secrets.github-runner-token.path;
    ephemeral = true;
    replace = true;
    extraLabels = [ "nixos" "vps" ];

    extraPackages = with pkgs; [
      # コンテナビルド (podman が docker コマンドとして使える)
      podman
      buildah
      skopeo

      # ビルドツール
      git
      go
      nodejs

      # Nix (flake ビルド等)
      nix

      # よく使うユーティリティ
      curl
      jq
      gnumake
      gcc
    ];

    extraEnvironment = {
      DOCKER_HOST = "unix:///run/podman/podman.sock";
    };

    serviceOverrides = {
      SupplementaryGroups = [ "podman" ];
    };
  };
in
{
  # リポジトリ単位で登録。個人アカウントではorg APIが使えないため。
  services.github-runners.alert-relay = commonRunner // {
    url = "https://github.com/yuniruyuni/alert-relay";
  };

  services.github-runners.image-templater = commonRunner // {
    url = "https://github.com/yuniruyuni/image-templater";
  };

  # podman のシステムソケットを有効にする。
  # rootless ではなく root の podman ソケットを使う。runner の動的ユーザが
  # rootless podman を使うのは難しい (XDG_RUNTIME_DIR が無い等) ため、
  # システムの podman ソケットに podman グループ経由で接続する。
  virtualisation.podman.dockerSocket.enable = true;
}
