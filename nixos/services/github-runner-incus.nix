# GitHub Actions self-hosted runner を Incus コンテナに隔離する。
#
# ホスト上で直接動かしていた runner を Incus の非特権コンテナへ移し、
# プロセス・ネットワーク・ファイルシステムをホストから分離する。
#
# ■ 構成
#
# コンテナ: Ubuntu 24.04。ホストの systemd サービスが incus exec で構築する
# ジョブ: runner ユーザー (非 root) で動く。コンテナビルドは rootless podman
# runner: エフェメラル (ジョブ 1 つごとに登録し直す)
# コンテナ自体: 永続
#
# ■ rootless にする理由
#
# root の Docker/Podman だと、ソケットに触れること自体がコンテナ内の root 権限と
# 同じになる (docker run -v /:/host --privileged でコンテナ内の全ファイルに届く)。
# rootless なら daemon 自体が runner ユーザーなので、そこまでしか届かない。
#
# ■ PAT をジョブから読めないようにする
#
# tokenFile は fine-grained PAT で、Administration: Read and Write を持つ。
# ジョブ (と、ジョブが入れる依存パッケージ) から読めると、リポジトリの設定ごと
# 書き換えられてしまう。
#
# そこで PAT は root:root 0400 のままマウントし、登録は root で行う
# (unit の ExecStartPre に + を付ける)。root が PAT を 1 時間で切れる登録トークンに
# 引き換え、runner ユーザーにはその登録トークンだけを渡す。
#
# ■ 構築の作り
#
# 各段階を毎回確かめて、足りないものだけを作る。以前は「コンテナがあれば何もしない」
# 作りで、構築の途中で失敗するとそのまま回復しなかった。

{ config, pkgs, lib, ... }:

let
  containerName = "github-runner";
  tokenHostPath = config.age.secrets.github-runner-token.path;
  tokenContainerPath = "/secrets/github-runner-token";

  # self-hosted runner を使うリポジトリ。
  # alert-relay の CI は ubuntu-latest で動くので登録しない。
  repos = {
    image-templater = "yuniruyuni/image-templater";
  };

  runnerLabels = "nixos,vps,incus";

  # runner のバージョン。GitHub は古すぎる runner にジョブを割り当てないので、
  # 更新するときはここと hash を変える。次の起動で入れ直される。
  runnerVersion = "2.338.2";
  runnerHash = "baebf204307bac6193480852732f0aba2ae97b6c5597c244f4d5558390147c40";

  # runner ユーザーの uid。unit の XDG_RUNTIME_DIR に書くので固定する。
  runnerUid = 1001;

  # unzip は oven-sh/setup-bun などの setup 系 action が、取ってきた zip を
  # 展開するのに使う。Ubuntu のコンテナ image には入っていない。
  packages = [
    "curl" "jq" "git" "build-essential" "ca-certificates" "unzip"
    "podman" "buildah" "skopeo" "uidmap" "slirp4netns" "fuse-overlayfs"
  ];
  # パッケージ一覧が変わったときだけ入れ直すための印。
  packagesStamp = builtins.hashString "sha256" (lib.concatStringsSep " " packages);

  # runner 1 つ分の登録。root で動く。
  #
  # 引数: リポジトリ (owner/name)、runner 名、作業ディレクトリ
  registerScript = pkgs.writeText "register-runner.sh" ''
    #!/bin/bash
    set -euo pipefail
    repo="$1"
    name="$2"
    dir="$3"

    # PAT は引数に載せない (/proc/*/cmdline はコンテナ内の誰でも読める)。
    # printf は bash の組み込みなので、ヘッダはプロセス置換の中だけを通る。
    reg=$(curl -fsS -X POST \
      -H @<(printf 'Authorization: Bearer %s\n' "$(cat ${tokenContainerPath})") \
      -H "Accept: application/vnd.github+json" \
      "https://api.github.com/repos/$repo/actions/runners/registration-token" \
      | jq -r .token)

    # エフェメラルの runner はジョブを終えると登録を消すが、途中で落ちると残る。
    # 残っていると config.sh が登録を断るので消しておく。
    rm -f "$dir/.runner" "$dir/.credentials" "$dir/.credentials_rsaparams"

    cd "$dir"
    runuser -u runner -- env HOME=/home/runner ./config.sh \
      --url "https://github.com/$repo" \
      --token "$reg" \
      --name "${containerName}-$name" \
      --labels ${runnerLabels} \
      --ephemeral \
      --replace \
      --unattended
  '';

  runnerUnit = name: repo: pkgs.writeText "github-runner-${name}.service" ''
    [Unit]
    Description=GitHub Actions Runner (${name})
    After=network-online.target user@${toString runnerUid}.service
    Wants=network-online.target user@${toString runnerUid}.service

    [Service]
    Type=simple
    User=runner
    WorkingDirectory=/home/runner/runners/${name}
    # rootless podman が使う。runner ユーザーの linger で作られる。
    Environment=XDG_RUNTIME_DIR=/run/user/${toString runnerUid}
    # + で root として動かす。PAT を読めるのは root だけ。
    ExecStartPre=+/opt/register-runner.sh ${repo} ${name} /home/runner/runners/${name}
    ExecStart=/home/runner/runners/${name}/run.sh
    Restart=always
    RestartSec=5

    [Install]
    WantedBy=multi-user.target
  '';

  # コンテナ内で root として実行する。何度実行しても同じ状態になる。
  setupRunnersScript = pkgs.writeText "setup-runners.sh" ''
    #!/bin/bash
    set -euo pipefail

    if ! id runner >/dev/null 2>&1; then
      useradd -m -u ${toString runnerUid} -s /bin/bash runner
    fi
    if [ "$(id -u runner)" != "${toString runnerUid}" ]; then
      echo "runner の uid が ${toString runnerUid} ではありません" >&2
      exit 1
    fi
    if ! grep -q '^runner:' /etc/subuid; then
      usermod --add-subuids 100000-165535 --add-subgids 100000-165535 runner
    fi
    loginctl enable-linger runner

    # 以前の手作業で置いた PAT のコピー。runner から読めてしまうので消す。
    rm -rf /home/runner/.secrets

    ${lib.concatStringsSep "\n" (lib.mapAttrsToList (name: _: ''
    dir=/home/runner/runners/${name}
    mkdir -p "$dir"
    if [ "$(cat "$dir/.yunirun-version" 2>/dev/null)" != "${runnerVersion}" ]; then
      tmp=$(mktemp)
      curl -fsSL "https://github.com/actions/runner/releases/download/v${runnerVersion}/actions-runner-linux-x64-${runnerVersion}.tar.gz" -o "$tmp"
      echo "${runnerHash}  $tmp" | sha256sum -c -
      tar xzf "$tmp" -C "$dir"
      rm -f "$tmp"
      echo "${runnerVersion}" > "$dir/.yunirun-version"
    fi
    chown -R runner:runner "$dir"
    '') repos)}

    # 宣言から外れた runner を止めて消す。
    declared="${lib.concatStringsSep " " (map (n: "github-runner-${n}.service") (lib.attrNames repos))}"
    for unit in /etc/systemd/system/github-runner-*.service; do
      [ -e "$unit" ] || continue
      base=$(basename "$unit")
      case " $declared " in
        *" $base "*) ;;
        *)
          systemctl disable --now "$base" || true
          rm -f "$unit"
          ;;
      esac
    done
    # 宣言から外した runner の作業ディレクトリ。unit を手で消した場合にも残らないようにする。
    for d in /home/runner/runners/*; do
      [ -d "$d" ] || continue
      case " $declared " in
        *" github-runner-$(basename "$d").service "*) ;;
        *) rm -rf "$d" ;;
      esac
    done

    systemctl daemon-reload
    ${lib.concatStringsSep "\n" (lib.mapAttrsToList (name: _: ''
    systemctl enable github-runner-${name}.service
    systemctl restart github-runner-${name}.service
    '') repos)}
  '';

  healthCheckScript = pkgs.writeText "health-check.sh" ''
    #!/bin/bash
    failed=0
    ${lib.concatStringsSep "\n" (lib.mapAttrsToList (name: _: ''
    if ! systemctl is-active --quiet github-runner-${name}.service; then
      echo "github-runner-${name} is not active"
      failed=1
    fi
    '') repos)}
    exit $failed
  '';

  setupScript = pkgs.writeShellScript "setup-github-runner-container" ''
    set -euo pipefail
    export PATH=${lib.makeBinPath [ pkgs.incus-lts pkgs.coreutils pkgs.gnugrep ]}
    c=${containerName}

    if ! incus profile show github-runner >/dev/null 2>&1; then
      incus profile create github-runner
    fi
    # nesting: コンテナ内の rootless podman が user namespace を作るのに要る。
    # 以前付けていた mknod / setxattr の横取りは rootless podman には要らない。
    incus profile unset github-runner security.syscalls.intercept.mknod || true
    incus profile unset github-runner security.syscalls.intercept.setxattr || true
    incus profile set github-runner \
      security.nesting=true \
      limits.cpu=4 \
      limits.memory=4GB

    if ! incus info "$c" >/dev/null 2>&1; then
      incus launch images:ubuntu/24.04 "$c" \
        --profile default \
        --profile github-runner \
        --network incusbr0
    elif ! incus info "$c" | grep -q 'Status: RUNNING'; then
      incus start "$c"
    fi

    # PAT を読み取り専用で渡す。shift で所有者をコンテナの root:root に合わせる
    # (付けないとホストの root がコンテナから nobody に見え、root でも読めない)。
    if incus config device get "$c" github-token source >/dev/null 2>&1; then
      incus config device set "$c" github-token readonly=true shift=true
    else
      incus config device add "$c" github-token disk \
        source=${tokenHostPath} \
        path=${tokenContainerPath} \
        readonly=true \
        shift=true
    fi

    # 起動直後は incus exec が "Failed to retrieve PID" で失敗することがある。
    for i in $(seq 1 30); do
      incus exec "$c" -- true 2>/dev/null && break
      sleep 2
    done
    for i in $(seq 1 30); do
      incus exec "$c" -- getent hosts archive.ubuntu.com >/dev/null 2>&1 && break
      sleep 2
    done

    stamp=/var/lib/yuniruyuni-runner/packages-${packagesStamp}
    if ! incus exec "$c" -- test -f "$stamp"; then
      # IPv6 は NAT していないので IPv4 に限る。
      incus exec "$c" -- bash -c 'echo "Acquire::ForceIPv4 \"true\";" > /etc/apt/apt.conf.d/99force-ipv4'
      incus exec "$c" -- env DEBIAN_FRONTEND=noninteractive apt-get update -qq
      incus exec "$c" -- env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ${lib.concatStringsSep " " packages}
      incus exec "$c" -- mkdir -p /var/lib/yuniruyuni-runner
      incus exec "$c" -- touch "$stamp"
    fi

    incus file push --mode 0755 ${registerScript} "$c/opt/register-runner.sh"
    incus file push --mode 0755 ${setupRunnersScript} "$c/opt/setup-runners.sh"
    incus file push --mode 0755 ${healthCheckScript} "$c/opt/health-check.sh"
    ${lib.concatStringsSep "\n" (lib.mapAttrsToList (name: repo: ''
    incus file push --mode 0644 ${runnerUnit name repo} "$c/etc/systemd/system/github-runner-${name}.service"
    '') repos)}

    incus exec "$c" -- /opt/setup-runners.sh
    echo "Container $c is ready."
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
