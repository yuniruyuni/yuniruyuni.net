# GitHub Actions self-hosted runner を Incus コンテナに隔離する。
#
# ホスト上で直接動かしていた runner を Incus の非特権コンテナへ移し、
# プロセス・ネットワーク・ファイルシステムをホストから分離する。
#
# ■ 構成
#
# コンテナ: Ubuntu 24.04 (cloud-init で構築)
# ランタイム: rootless Podman (非 root daemon、ソケット経由の特権昇格を防止)
# runner: エフェメラルモード (ジョブごとに再登録)
# コンテナ自体: 永続 (runner プロセスがエフェメラル)
#
# ■ rootless にする理由
#
# root Docker/Podman だと、ソケットアクセスがコンテナ内 root 権限と同等になる。
# docker run -v /:/host --privileged でコンテナ内全ファイルシステムにアクセスできる。
# rootless なら daemon 自体が非 root なので、ソケット経由の操作も runner ユーザー
# 権限に制限される。podman build / push は rootless でも動作する。
#
# ■ トークン
#
# fine-grained PAT を agenix で管理し、Incus disk device で
# 読み取り専用マウントする。コンテナ内から書き換え不可。

{ config, pkgs, lib, ... }:

let
  containerName = "github-runner";
  tokenHostPath = config.age.secrets.github-runner-token.path;
  tokenContainerPath = "/secrets/github-runner-token";

  repos = {
    alert-relay = "https://github.com/yuniruyuni/alert-relay";
    image-templater = "https://github.com/yuniruyuni/image-templater";
  };

  runnerLabels = "nixos,vps,incus";

  # runner のバージョン。更新時はここを変えてコンテナを作り直す。
  runnerVersion = "2.321.0";
  runnerHash = "ba46ba7ce3a4d3f5d10bd56e3ab1f833e2f0af5c8d2d64cafc17a82a967e41bb";

  # cloud-init: コンテナ初回起動時に runner + rootless Podman をセットアップ。
  cloudInitUserData = pkgs.writeText "github-runner-cloud-init.yaml" ''
    #cloud-config
    package_update: true
    packages:
      - curl
      - jq
      - git
      - build-essential
      - podman
      - buildah
      - skopeo
      - uidmap
      - slirp4netns
      - fuse-overlayfs
      - ca-certificates
      - gnupg

    users:
      - name: runner
        shell: /bin/bash
        system: false

    write_files:
      - path: /opt/setup-runners.sh
        permissions: "0755"
        content: |
          #!/bin/bash
          set -euo pipefail

          RUNNER_VERSION="${runnerVersion}"
          RUNNER_HASH="${runnerHash}"
          RUNNER_USER="runner"
          RUNNER_HOME="/home/$RUNNER_USER"
          TOKEN_FILE="${tokenContainerPath}"

          # subordinate UID/GID を設定 (rootless podman に必要)
          if ! grep -q "^$RUNNER_USER:" /etc/subuid; then
            usermod --add-subuids 100000-165535 --add-subgids 100000-165535 "$RUNNER_USER"
          fi

          # runner ユーザーの linger を有効にする (rootless podman ソケット用)
          loginctl enable-linger "$RUNNER_USER"

          RUNNER_UID=$(id -u "$RUNNER_USER")

          ${lib.concatStringsSep "\n" (lib.mapAttrsToList (name: url: ''
          # --- ${name} ---
          WORK_DIR="$RUNNER_HOME/runners/${name}"
          mkdir -p "$WORK_DIR"

          cd "$WORK_DIR"
          if [ ! -f "./config.sh" ]; then
            curl -sL "https://github.com/actions/runner/releases/download/v$RUNNER_VERSION/actions-runner-linux-x64-$RUNNER_VERSION.tar.gz" -o runner.tar.gz
            echo "$RUNNER_HASH  runner.tar.gz" | sha256sum -c -
            tar xzf runner.tar.gz
            rm runner.tar.gz
          fi

          chown -R "$RUNNER_USER:$RUNNER_USER" "$WORK_DIR"

          cat > "/etc/systemd/system/github-runner-${name}.service" << UNIT
          [Unit]
          Description=GitHub Actions Runner (${name})
          After=network-online.target
          Wants=network-online.target

          [Service]
          Type=simple
          User=$RUNNER_USER
          Environment=DOCKER_HOST=unix:///run/user/$RUNNER_UID/podman/podman.sock
          Environment=XDG_RUNTIME_DIR=/run/user/$RUNNER_UID
          WorkingDirectory=$WORK_DIR
          ExecStartPre=/bin/bash -c '\
            TOKEN=$$(cat ${tokenContainerPath}); \
            ./config.sh \
              --url ${url} \
              --pat "$$TOKEN" \
              --name "${containerName}-${name}" \
              --labels ${runnerLabels} \
              --ephemeral \
              --replace \
              --unattended'
          ExecStart=$WORK_DIR/run.sh
          Restart=always
          RestartSec=5

          [Install]
          WantedBy=multi-user.target
          UNIT

          systemctl daemon-reload
          systemctl enable --now "github-runner-${name}.service"
          '') repos)}

      - path: /opt/health-check.sh
        permissions: "0755"
        content: |
          #!/bin/bash
          failed=0
          ${lib.concatStringsSep "\n" (lib.mapAttrsToList (name: _: ''
          if ! systemctl is-active --quiet "github-runner-${name}.service"; then
            echo "github-runner-${name} is not active"
            failed=1
          fi
          '') repos)}
          exit $failed

    runcmd:
      - /opt/setup-runners.sh
  '';

  # コンテナ作成スクリプト。冪等: 既にあればスキップ。
  setupScript = pkgs.writeShellScript "setup-github-runner-container" ''
    set -euo pipefail
    export PATH=${lib.makeBinPath [ pkgs.incus-lts pkgs.coreutils pkgs.gnugrep ]}

    CONTAINER="${containerName}"

    # 既に存在すれば起動だけ確認して終了
    if incus info "$CONTAINER" &>/dev/null; then
      if ! incus info "$CONTAINER" | grep -q 'Status: RUNNING'; then
        incus start "$CONTAINER"
      fi
      echo "Container $CONTAINER already exists and is running."
      exit 0
    fi

    echo "Creating container $CONTAINER..."

    # プロファイル作成 (冪等)
    if ! incus profile show github-runner &>/dev/null; then
      incus profile create github-runner
    fi

    # security.nesting: rootless podman に必要 (ネストした namespace 作成)
    # syscalls.intercept.mknod: コンテナビルドのデバイスノード作成
    # syscalls.intercept.setxattr: コンテナビルドの拡張属性操作
    incus profile set github-runner \
      security.nesting=true \
      security.syscalls.intercept.mknod=true \
      security.syscalls.intercept.setxattr=true \
      limits.cpu=4 \
      limits.memory=4GB

    # cloud-init 付きで起動
    incus launch images:ubuntu/24.04 "$CONTAINER" \
      --profile default \
      --profile github-runner \
      --config user.user-data="$(cat ${cloudInitUserData})" \
      --network incusbr0

    # トークンファイルを読み取り専用マウント
    incus config device add "$CONTAINER" github-token disk \
      source=${tokenHostPath} \
      path=${tokenContainerPath} \
      readonly=true

    echo "Waiting for cloud-init to complete..."
    for i in $(seq 1 60); do
      if incus exec "$CONTAINER" -- cloud-init status 2>/dev/null | grep -q "done"; then
        echo "cloud-init completed."
        exit 0
      fi
      echo "  waiting... ($i/60)"
      sleep 10
    done

    echo "WARNING: cloud-init did not complete within timeout."
    exit 1
  '';

in
{
  # コンテナのセットアップサービス
  systemd.services.github-runner-container = {
    description = "GitHub Actions Runner Incus Container";
    after = [ "incus.service" "network-online.target" ];
    wants = [ "network-online.target" ];
    requires = [ "incus.service" ];
    wantedBy = [ "multi-user.target" ];

    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = setupScript;
      TimeoutStartSec = "15min";
    };
  };

  # 定期ヘルスチェック
  systemd.services.github-runner-healthcheck = {
    description = "GitHub Actions Runner Health Check";
    after = [ "github-runner-container.service" ];
    requires = [ "github-runner-container.service" ];

    serviceConfig = {
      Type = "oneshot";
      ExecStart = pkgs.writeShellScript "github-runner-healthcheck" ''
        set -euo pipefail
        export PATH=${lib.makeBinPath [ pkgs.incus-lts pkgs.coreutils ]}
        incus exec ${containerName} -- /opt/health-check.sh
      '';
    };
  };

  systemd.timers.github-runner-healthcheck = {
    description = "Periodic health check for GitHub Actions runners";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*:0/15";
      Persistent = true;
    };
  };
}
