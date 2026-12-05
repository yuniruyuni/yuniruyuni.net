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
# パッケージと runner 本体を入れた土台の image を作り (incus publish)、
# runner のコンテナはそこから起動する。パッケージの取得に数分から 30 分かかるのは
# 土台を作るときだけで、コンテナは btrfs の保存先で土台の複製として作るので、
# 作り直しは起動時間で済む。
#
# 土台の構築は独立したサービス (github-runner-base-build) が裏で行い、
# デプロイを待たせない。毎週作り直して Ubuntu の更新と最新の runner を取り込み、
# 古い土台から作ったコンテナは作り直される。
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

  # コンテナ内の runner ユーザーの uid。unit の XDG_RUNTIME_DIR に書くので固定する。
  runnerUid = 1001;

  # runner のコンテナを置く保存先。btrfs にして、土台の image を一度だけ展開し、
  # コンテナはその複製として作る。Incus の既定の保存先 (dir) では、作るたびに
  # image を丸ごと書き出し、消すたびに丸ごと消すので、1 台に数分かかっていた。
  # 実体はホストの /var/lib/incus/disks/ に置かれる 1 つのファイル。
  storagePool = "github-runner";
  storagePoolSize = "50GiB";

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

    # 名前に毎回違う後ろ半分を付ける。コンテナを作り直した直後は、作り直す前の
    # 同じ名前の runner のセッションが GitHub 側に数分残り、
    # "A session for this runner already exists" で受付が始まらないため。
    suffix=$(head -c 4 /dev/urandom | od -An -tx1 | tr -d ' \n')

    cd "$dir"
    runuser -u runner -- env HOME=/home/runner ./config.sh \
      --url "https://github.com/$repo" \
      --token "$reg" \
      --name "$name-$suffix" \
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

  # 土台の image の中身を作る。テンプレート用のコンテナの中で root として実行する。
  #
  # リポジトリに依らない部分 (runner ユーザー、runner 本体) だけを入れる。
  # 登録はコンテナごとに起動時に行うので、ここでは登録しない。
  setupBaseScript = pkgs.writeText "setup-base.sh" ''
    #!/bin/bash
    set -euo pipefail

    useradd -m -u ${toString runnerUid} -s /bin/bash runner
    usermod --add-subuids 100000-165535 --add-subgids 100000-165535 runner
    loginctl enable-linger runner

    # runner 本体は、土台を作り直すたびに最新のリリースを取る。
    # GitHub は古すぎる runner にジョブを割り当てないので、版を固定しない。
    # 改ざんはリリースに付いている sha256 で確かめる。
    rel=$(curl -fsSL https://api.github.com/repos/actions/runner/releases/latest)
    ver=$(jq -r .tag_name <<<"$rel" | sed 's/^v//')
    asset="actions-runner-linux-x64-$ver.tar.gz"
    digest=$(jq -r --arg n "$asset" '.assets[] | select(.name == $n) | .digest' <<<"$rel" | sed 's/^sha256://')
    if [ -z "$digest" ] || [ "$digest" = null ]; then
      echo "runner $ver の sha256 を取れませんでした" >&2
      exit 1
    fi
    dir=/home/runner/runner
    mkdir -p "$dir"
    tmp=$(mktemp)
    curl -fsSL "https://github.com/actions/runner/releases/download/v$ver/$asset" -o "$tmp"
    echo "$digest  $tmp" | sha256sum -c -
    tar xzf "$tmp" -C "$dir"
    rm -f "$tmp"
    chown -R runner:runner "$dir"

    # image から作る全コンテナが同じ machine-id を持つと、DHCP のクライアント ID が
    # 揃って同じ IP を取り合う。空にしておくと、各コンテナの初回起動で作り直される。
    truncate -s 0 /etc/machine-id
    rm -f /var/lib/dbus/machine-id
    apt-get clean
    rm -rf /var/lib/apt/lists/*
  '';

  # 土台の image の名前。構築の中身 (パッケージ一覧、構築の手順) が変わると
  # 名前が変わり、作り直される。それとは別に、毎週同じ名前のまま作り直す。
  # スクリプトはストアのパスで比べる (パスに中身のハッシュが入っている)。
  baseImage = "github-runner-base-" + builtins.substring 0 12 (builtins.hashString "sha256"
    (builtins.unsafeDiscardStringContext (lib.concatStringsSep "\n"
      [ packagesStamp "${setupBaseScript}" "${registerScript}" ])));

  incusPath = lib.makeBinPath [ pkgs.incus-lts pkgs.coreutils pkgs.gnugrep pkgs.gawk pkgs.systemd ];

  # 起動直後は incus exec が "Failed to retrieve PID" で失敗することがあり、
  # DNS もすぐには引けない。
  waitReady = ''
    wait_ready() {
      local c="$1"
      for i in $(seq 1 30); do
        incus exec "$c" -- true 2>/dev/null && break
        sleep 2
      done
      for i in $(seq 1 30); do
        incus exec "$c" -- getent hosts github.com >/dev/null 2>&1 && break
        sleep 2
      done
    }
  '';

  # 土台の image を作る。
  #
  # パッケージの取得で数分から 30 分かかるので、デプロイを待たせないよう独立した
  # サービスとして裏で動かす。新しい image は別名で作り、できあがってから名前を
  # 付け替えるので、土台が無い時間はできない。作り終えたら runner のコンテナの
  # 構築を動かし直し、新しい土台から作り直させる。
  buildBaseScript = pkgs.writeShellScript "build-github-runner-base" ''
    set -euo pipefail
    export PATH=${incusPath}
    base=${baseImage}
    template=github-runner-template
    ${waitReady}

    incus delete --force "$template" 2>/dev/null || true
    incus launch images:ubuntu/24.04 "$template" --profile default --network incusbr0
    trap 'incus delete --force "$template" 2>/dev/null || true' EXIT
    wait_ready "$template"
    # IPv6 は NAT していないので IPv4 に限る。
    incus exec "$template" -- bash -c 'echo "Acquire::ForceIPv4 \"true\";" > /etc/apt/apt.conf.d/99force-ipv4'
    incus exec "$template" -- env DEBIAN_FRONTEND=noninteractive apt-get update -qq
    # 元の image が古くても、その時点の更新をすべて入れる。
    incus exec "$template" -- env DEBIAN_FRONTEND=noninteractive apt-get dist-upgrade -y -qq
    incus exec "$template" -- env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ${lib.concatStringsSep " " packages}
    incus file push --mode 0755 ${registerScript} "$template/opt/register-runner.sh"
    incus file push --mode 0755 ${setupBaseScript} "$template/opt/setup-base.sh"
    incus exec "$template" -- /opt/setup-base.sh
    incus stop "$template"

    old=$(incus image info "$base" 2>/dev/null | awk '/^Fingerprint:/ { print $2 }' || true)
    incus image alias delete "$base-new" 2>/dev/null || true
    # 圧縮しない。dir の保存先では、作るときも展開するときも圧縮が一番時間を食う。
    incus publish "$template" --alias "$base-new" --compression none
    incus image alias delete "$base" 2>/dev/null || true
    incus image alias rename "$base-new" "$base"
    if [ -n "$old" ]; then
      incus image delete "$old" || true
    fi
    # 構築の中身が変わって名前が変わる前の土台を消す。
    for img in $(incus image list --format csv --columns l | grep -E '^github-runner-base-' || true); do
      [ "$img" = "$base" ] || incus image delete "$img"
    done
    echo "Base image $base is ready."

    systemctl restart --no-block github-runner-container.service
  '';

  # runner のコンテナを揃える。土台から起動し、リポジトリごとの unit を置くだけ。
  setupScript = pkgs.writeShellScript "setup-github-runner-containers" ''
    set -euo pipefail
    export PATH=${incusPath}
    base=${baseImage}
    ${waitReady}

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

    if ! incus storage show ${storagePool} >/dev/null 2>&1; then
      incus storage create ${storagePool} btrfs size=${storagePoolSize}
    fi
    # root の置き場をこの保存先にする。default プロファイルの root より後に
    # 適用されるので、こちらが勝つ。
    #
    # 別の保存先に置いたコンテナがこのプロファイルを使っていると、Incus は
    # そのコンテナを更新できないと言って失敗を返す (プロファイルの変更自体は
    # 保存される)。そうしたコンテナは下で作り直されるので、ここでは止まらない。
    if incus profile device get github-runner root pool >/dev/null 2>&1; then
      incus profile device set github-runner root pool=${storagePool} || true
    else
      incus profile device add github-runner root disk path=/ pool=${storagePool} || true
    fi

    # 宣言から外れた runner のコンテナを消す (以前の構成のもの)。
    # 土台を作っている途中のテンプレートは消さない。
    keep="${lib.concatMapStringsSep " " (x: x.container) instances} github-runner-template"
    for c in $(incus list --format csv --columns n | grep -E '^github-runner' || true); do
      case " $keep " in
        *" $c "*) ;;
        *) echo "Removing undeclared container $c"; incus delete --force "$c" ;;
      esac
    done

    # 土台がまだ無ければ裏で作らせて終わる。既存のコンテナはそのまま動かしておき、
    # 土台ができたら構築サービスがここを動かし直す。
    if ! incus image info "$base" >/dev/null 2>&1; then
      echo "Base image $base is not built yet; building it in the background."
      systemctl start --no-block github-runner-base-build.service
      exit 0
    fi
    # コンテナがどの土台から作られたかは、image の名前ではなく指紋で見る。
    # 毎週の作り直しでは、同じ名前のまま中身が変わるため。
    fingerprint=$(incus image info "$base" | awk '/^Fingerprint:/ { print $2 }')
    # 保存先も含めて印にする。保存先を変えたときにも作り直されるように。
    mark="$fingerprint@${storagePool}"

    setup() {
      local c="$1" unit="$2"

      # 古い土台から作ったものは作り直す。
      if incus info "$c" >/dev/null 2>&1 \
          && [ "$(incus config get "$c" user.runner-base)" != "$mark" ]; then
        echo "Recreating $c from $base ($fingerprint)"
        incus delete --force "$c"
      fi
      # 起動できないものも作り直す。作成の途中で止められると、中身の無い
      # コンテナが残ることがある。
      if incus info "$c" >/dev/null 2>&1 && ! incus info "$c" | grep -q 'Status: RUNNING'; then
        if ! incus start "$c"; then
          echo "Recreating broken $c"
          incus delete --force "$c"
        fi
      fi
      if ! incus info "$c" >/dev/null 2>&1; then
        incus launch "$base" "$c" \
          --profile default \
          --profile github-runner \
          --storage ${storagePool} \
          --network incusbr0 \
          --config user.runner-base="$mark"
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

      wait_ready "$c"
      incus file push --mode 0644 "$unit" "$c/etc/systemd/system/github-runner.service"
      incus exec "$c" -- systemctl daemon-reload
      incus exec "$c" -- systemctl enable github-runner.service
      incus exec "$c" -- systemctl restart github-runner.service
      echo "Container $c is ready."
    }

    ${forInstances (x: ''setup ${x.container} ${runnerUnit x}'')}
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
      TimeoutStartSec = "20min";
    };
  };

  # 土台の image を作る。github-runner-container が土台の無いときに裏で起動し、
  # 加えて毎週の timer で作り直して Ubuntu の更新と最新の runner を取り込む。
  #
  # 作り終えるとコンテナが新しい土台から作り直され、そのとき走っているジョブは
  # 止まるので、毎週の作り直しは夜中に行う。構築に失敗しても、既存のコンテナは
  # 古い中身のまま動き続ける。
  systemd.services.github-runner-base-build = {
    description = "Build the GitHub Actions runner base image";
    after = [ "incus.service" "network-online.target" ];
    wants = [ "network-online.target" ];
    requires = [ "incus.service" ];
    # デプロイ (switch) で動かし直さない。何十分もかかるので、デプロイを待たせない。
    restartIfChanged = false;
    serviceConfig = {
      Type = "oneshot";
      ExecStart = buildBaseScript;
      TimeoutStartSec = "2h";
    };
  };

  systemd.timers.github-runner-base-build = {
    description = "Weekly rebuild of the GitHub Actions runner base image";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "Mon *-*-* 04:00:00";
      RandomizedDelaySec = "30min";
      Persistent = true;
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
}
