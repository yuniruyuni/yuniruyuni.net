# GitHub Actions self-hosted runner を Incus コンテナに隔離する。
#
# ホスト上で直接動かしていた runner を Incus の非特権コンテナへ移し、
# プロセス・ネットワーク・ファイルシステムをホストから分離する。
#
# ■ 構成
#
# runner 1 つにつき Incus コンテナ 1 つ (Ubuntu 24.04)。ホストの systemd
# サービスが incus exec で構築する。
# ジョブ: コンテナ内の runner ユーザー (非 root) で動く。コンテナビルドは rootless podman
# runner: エフェメラル (ジョブ 1 つごとに登録し直す)
# コンテナ自体: 永続
#
# ■ runner ごとにコンテナを分ける理由
#
# runner は 1 プロセスで 1 ジョブしか受けないので、並行させたい数だけ置く。
# 同じコンテナに Unix ユーザーを分けて置くだけだと、同時に走るジョブ同士が
# /proc のプロセス引数、共有の /tmp、同じ netns のポートを通じて互いを覗ける。
# コンテナを分ければ、ジョブ同士はホストからと同じだけ離れる。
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
  tokenHostPath = config.age.secrets.github-runner-token.path;
  tokenContainerPath = "/secrets/github-runner-token";

  # self-hosted runner を使うリポジトリと、同時に動かすジョブの数。
  # alert-relay の CI は ubuntu-latest で動くので登録しない。
  repos = {
    # 旧名 image-templater。2026-12-05 に stencil へ改名した。
    stencil = { repo = "yuniruyuni/stencil"; count = 3; };
  };

  # runner 1 つごとの情報。container はそのまま runner の名前にもなる。
  instances = lib.concatLists (lib.mapAttrsToList (name: r:
    map (n: rec {
      inherit (r) repo;
      id = "${name}-${toString n}";
      container = "github-runner-${id}";
    }) (lib.range 1 r.count)) repos);

  forInstances = f: lib.concatStringsSep "\n" (map f instances);

  runnerLabels = "nixos,vps,incus";

  # runner のバージョン。GitHub は古すぎる runner にジョブを割り当てないので、
  # 更新するときはここと hash を変える。次の起動で入れ直される。
  runnerVersion = "2.338.2";
  runnerHash = "baebf204307bac6193480852732f0aba2ae97b6c5597c244f4d5558390147c40";

  # コンテナ内の runner ユーザーの uid。unit の XDG_RUNTIME_DIR に書くので固定する。
  runnerUid = 1001;

  # コンテナ 1 つあたりの上限。全 runner が同時に重いビルドをしても、
  # ホストのアプリが押し出されないように合計で収める (VPS は 6 コア / 15GB)。
  cpuLimit = "2";
  memoryLimit = "3GB";

  # unzip は oven-sh/setup-bun などの setup 系 action が、取ってきた zip を
  # 展開するのに使う。Ubuntu のコンテナ image には入っていない。
  packages = [
    "curl" "jq" "git" "build-essential" "ca-certificates" "unzip"
    "podman" "buildah" "skopeo" "uidmap" "slirp4netns" "fuse-overlayfs"
  ];
  # パッケージ一覧が変わったときだけ入れ直すための印。
  packagesStamp = builtins.hashString "sha256" (lib.concatStringsSep " " packages);

  # runner の登録。root で動く。
  #
  # 引数: リポジトリ (owner/name)、runner 名
  registerScript = pkgs.writeText "register-runner.sh" ''
    #!/bin/bash
    set -euo pipefail
    repo="$1"
    name="$2"
    dir=/home/runner/runner

    # PAT は引数に載せない (/proc/*/cmdline はコンテナ内の誰でも読める)。
    # printf は bash の組み込みなので、ヘッダはプロセス置換の中だけを通る。
    reg=$(curl -fsS -X POST \
      -H @<(printf 'Authorization: Bearer %s\n' "$(cat ${tokenContainerPath})") \
      -H "Accept: application/vnd.github+json" \
      "https://api.github.com/repos/$repo/actions/runners/registration-token" \
      | jq -r .token)

    # 取れなかったときに null のまま config.sh へ渡すと、原因の分からない 404 になる。
    # curl -f は 3xx を失敗にしないので、リポジトリを改名したときもここで止まる。
    if [ -z "$reg" ] || [ "$reg" = null ]; then
      echo "$repo の登録トークンを取れませんでした (リポジトリ名が変わっていないか確認)" >&2
      exit 1
    fi

    # エフェメラルの runner はジョブを終えると登録を消すが、途中で落ちると残る。
    # 残っていると config.sh が登録を断るので消しておく。
    rm -f "$dir/.runner" "$dir/.credentials" "$dir/.credentials_rsaparams"

    cd "$dir"
    runuser -u runner -- env HOME=/home/runner ./config.sh \
      --url "https://github.com/$repo" \
      --token "$reg" \
      --name "$name" \
      --labels ${runnerLabels} \
      --ephemeral \
      --replace \
      --unattended
  '';

  runnerUnit = x: pkgs.writeText "github-runner.service" ''
    [Unit]
    Description=GitHub Actions Runner (${x.id})
    After=network-online.target user@${toString runnerUid}.service
    Wants=network-online.target user@${toString runnerUid}.service

    [Service]
    Type=simple
    User=runner
    WorkingDirectory=/home/runner/runner
    # rootless podman が使う。runner ユーザーの linger で作られる。
    Environment=XDG_RUNTIME_DIR=/run/user/${toString runnerUid}
    # + で root として動かす。PAT を読めるのは root だけ。
    ExecStartPre=+/opt/register-runner.sh ${x.repo} ${x.container}
    ExecStart=/home/runner/runner/run.sh
    Restart=always
    RestartSec=5

    [Install]
    WantedBy=multi-user.target
  '';

  # コンテナ内で root として実行する。何度実行しても同じ状態になる。
  setupRunnerScript = pkgs.writeText "setup-runner.sh" ''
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

    dir=/home/runner/runner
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

    systemctl daemon-reload
    systemctl enable github-runner.service
    systemctl restart github-runner.service
  '';

  setupScript = pkgs.writeShellScript "setup-github-runner-containers" ''
    set -euo pipefail
    export PATH=${lib.makeBinPath [ pkgs.incus-lts pkgs.coreutils pkgs.gnugrep pkgs.gawk ]}

    if ! incus profile show github-runner >/dev/null 2>&1; then
      incus profile create github-runner
    fi
    # nesting: コンテナ内の rootless podman が user namespace を作るのに要る。
    # 以前付けていた mknod / setxattr の横取りは rootless podman には要らない。
    incus profile unset github-runner security.syscalls.intercept.mknod || true
    incus profile unset github-runner security.syscalls.intercept.setxattr || true
    incus profile set github-runner \
      security.nesting=true \
      limits.cpu=${cpuLimit} \
      limits.memory=${memoryLimit}

    # 宣言から外れた runner のコンテナを消す (以前の 1 台構成の github-runner を含む)。
    declared="${lib.concatMapStringsSep " " (x: x.container) instances}"
    for c in $(incus list --format csv --columns n | grep -E '^github-runner' || true); do
      case " $declared " in
        *" $c "*) ;;
        *) echo "Removing undeclared container $c"; incus delete --force "$c" ;;
      esac
    done

    setup() {
      local c="$1" unit="$2"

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

      local stamp=/var/lib/yuniruyuni-runner/packages-${packagesStamp}
      if ! incus exec "$c" -- test -f "$stamp"; then
        # IPv6 は NAT していないので IPv4 に限る。
        incus exec "$c" -- bash -c 'echo "Acquire::ForceIPv4 \"true\";" > /etc/apt/apt.conf.d/99force-ipv4'
        incus exec "$c" -- env DEBIAN_FRONTEND=noninteractive apt-get update -qq
        incus exec "$c" -- env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ${lib.concatStringsSep " " packages}
        incus exec "$c" -- mkdir -p /var/lib/yuniruyuni-runner
        incus exec "$c" -- touch "$stamp"
      fi

      incus file push --mode 0755 ${registerScript} "$c/opt/register-runner.sh"
      incus file push --mode 0755 ${setupRunnerScript} "$c/opt/setup-runner.sh"
      incus file push --mode 0644 "$unit" "$c/etc/systemd/system/github-runner.service"
      incus exec "$c" -- /opt/setup-runner.sh
      echo "Container $c is ready."
    }

    # 1 台の構築にパッケージの取得で数分から 10 分かかることがあるので、並行して作る。
    pids=()
    ${forInstances (x: ''setup ${x.container} ${runnerUnit x} & pids+=("$!")'')}
    failed=0
    for p in "''${pids[@]}"; do
      wait "$p" || failed=1
    done
    exit "$failed"
  '';

in
{
  systemd.services.github-runner-container = {
    description = "GitHub Actions Runner Incus Containers";
    after = [ "incus.service" "network-online.target" ];
    wants = [ "network-online.target" ];
    requires = [ "incus.service" ];
    wantedBy = [ "multi-user.target" ];

    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = setupScript;
      TimeoutStartSec = "30min";
    };
  };

  systemd.services.github-runner-healthcheck = {
    description = "GitHub Actions Runner Health Check";
    after = [ "github-runner-container.service" ];
    requires = [ "github-runner-container.service" ];

    serviceConfig = {
      Type = "oneshot";
      ExecStart = pkgs.writeShellScript "github-runner-healthcheck" ''
        set -uo pipefail
        export PATH=${lib.makeBinPath [ pkgs.incus-lts pkgs.coreutils ]}
        failed=0
        ${forInstances (x: ''
        if ! incus exec ${x.container} -- systemctl is-active --quiet github-runner.service; then
          echo "${x.container}: runner is not active"
          failed=1
        fi
        '')}
        exit $failed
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
