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

{
  services.github-runners.default = {
    enable = true;

    # リポジトリ単位で登録。個人アカウントではorg APIが使えないため。
    # 複数リポジトリに対応するには、github-runners.<name> を複数定義する。
    url = "https://github.com/yuniruyuni/alert-relay";

    # agenix で管理する fine-grained PAT。
    tokenFile = config.age.secrets.github-runner-token.path;

    # ジョブごとにクリーンな環境にする。
    ephemeral = true;

    # 同名の runner が残っていても置き換える。
    # エフェメラルモードでは前回の runner が de-register されずに残ることがある
    # (プロセスが kill された場合など)。replace を入れないと再登録が 409 で失敗する。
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
      # rootless podman のソケットを docker として使う。
      # runner のサービスユーザは動的に割り当てられるため、
      # XDG_RUNTIME_DIR を通じてソケットパスが決まる。
      DOCKER_HOST = "unix:///run/podman/podman.sock";
    };

    serviceOverrides = {
      # podman ソケットへのアクセスに必要。
      SupplementaryGroups = [ "podman" ];
    };
  };

  # podman のシステムソケットを有効にする。
  # rootless ではなく root の podman ソケットを使う。runner の動的ユーザが
  # rootless podman を使うのは難しい (XDG_RUNTIME_DIR が無い等) ため、
  # システムの podman ソケットに podman グループ経由で接続する。
  virtualisation.podman.dockerSocket.enable = true;
}
