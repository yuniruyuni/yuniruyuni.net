# GitHub Actions self-hosted runner を Incus コンテナに隔離する。
#
# ホスト上で直接動かしていた runner を Incus の非特権コンテナへ移し、
# プロセス・ネットワーク・ファイルシステムをホストから分離する。
#
# ■ 構成
#
# コンテナ: Ubuntu 24.04 (incus exec でセットアップ)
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

  runnerVersion = "2.321.0";
  runnerHash = "ba46ba7ce3a4d3f5d10bd56e3ab1f833e2f0af5c8d2d64cafc17a82a967e41bb";

  # セットアップスクリプト: コンテナ内で実行される。
  setupRunnersScript = pkgs.writeText "setup-runners.sh" ''
    #!/bin/bash
    set -euo pipefail

    RUNNER_VERSION="${runnerVersion}"
    RUNNER_HASH="${runnerHash}"
    RUNNER_USER="runner"
    RUNNER_HOME="/home/$RUNNER_USER"

    # runner ユーザーを作成
    if ! id "$RUNNER_USER" &>/dev/null; then
      useradd -m -s /bin/bash "$RUNNER_USER"
    fi

    # subordinate UID/GID を設定 (rootless podman に必要)
    if ! grep -q "^$RUNNER_USER:" /etc/subuid 2>/dev/null; then
      usermod --add-subuids 100000-165535 --add-subgids 100000-165535 "$RUNNER_USER"
    fi

    # linger を有効にする (rootless podman ソケット用)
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
  '';

  healthCheckScript = pkgs.writeText "health-check.sh" ''
    #!/bin/bash
    failed=0
    ${lib.concatStringsSep "\n" (lib.mapAttrsToList (name: _: ''
    if ! systemctl is-active --quiet "github-runner-${name}.service"; then
      echo "github-runner-${name} is not active"
      failed=1
    fi
    '') repos)}
    exit $failed
  '';

  # コンテナ作成・セットアップスクリプト。冪等。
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

    incus profile set github-runner \
      security.nesting=true \
      security.syscalls.intercept.mknod=true \
      security.syscalls.intercept.setxattr=true \
      limits.cpu=4 \
      limits.memory=4GB

    # コンテナを起動
    incus launch images:ubuntu/24.04 "$CONTAINER" \
      --profile default \
      --profile github-runner \
      --network incusbr0

    # トークンファイルを読み取り専用マウント
    incus config device add "$CONTAINER" github-token disk \
      source=${tokenHostPath} \
      path=${tokenContainerPath} \
      readonly=true

    echo "Waiting for container network..."
    for i in $(seq 1 30); do
      if incus exec "$CONTAINER" -- ping -c1 -W2 8.8.8.8 &>/dev/null; then
        break
      fi
      sleep 2
    done

    echo "Installing packages..."
    # IPv6 が NAT されていないので IPv4 を強制する
    incus exec "$CONTAINER" -- bash -c 'echo "Acquire::ForceIPv4 \"true\";" > /etc/apt/apt.conf.d/99force-ipv4'
    incus exec "$CONTAINER" -- apt-get update -qq
    incus exec "$CONTAINER" -- apt-get install -y -qq \
      curl jq git build-essential \
      podman buildah skopeo \
      uidmap slirp4netns fuse-overlayfs \
      ca-certificates gnupg

    echo "Setting up runners..."
    incus file push ${setupRunnersScript} "$CONTAINER/opt/setup-runners.sh"
    incus exec "$CONTAINER" -- chmod +x /opt/setup-runners.sh
    incus exec "$CONTAINER" -- /opt/setup-runners.sh

    incus file push ${healthCheckScript} "$CONTAINER/opt/health-check.sh"
    incus exec "$CONTAINER" -- chmod +x /opt/health-check.sh

    echo "Container $CONTAINER is ready."
  '';

in
{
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
