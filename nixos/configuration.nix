# NixOS VPS Configuration
# Contabo VPS with:
# - Podman (rootless) for yunirun apps
# - Incus (container runtime; personal VM は廃止済み)
# - cloudflared for tunnel access

{ config, pkgs, ... }:

{
  imports = [
    ./hardware-configuration.nix
    ./services/boot-selfcheck.nix
    ./services/cloudflared.nix
    ./services/github-runner-incus.nix
    ./services/grafana-security.nix
    ./services/incus.nix
    ./services/incus-backup.nix
    ./services/monitoring.nix
    ./services/opkssh.nix
    ./services/podman-secrets.nix
    ./services/postgresql-backup.nix
    ./services/swap.nix
    ./services/yunirun.nix
  ];

  # Boot configuration
  boot.loader.grub.enable = true;
  boot.loader.grub.device = "/dev/sda";  # Contabo typically uses /dev/sda

  # Networking
  networking = {
    hostName = "vps";
    useDHCP = true;

    # Required for Incus
    nftables.enable = true;

    firewall = {
      enable = true;
      # No ports open to internet - all access via Cloudflare Tunnel
      allowedTCPPorts = [ ];
      trustedInterfaces = [ "incusbr0" "incusbr1" ];  # Allow Incus container traffic

      # 拒否した接続を記録しない。
      #
      # 既定は true で、公開 IP に来るポートスキャンを 1 件ずつ kernel が
      # 記録する。実測で毎分 220 件以上、10 分間のログの 54% がこれだった
      # (2227 / 4161 行)。1 日あたり約 32 万行になる。
      #
      # 実害が 3 つある:
      #   - journald が 3.9GB を使い、メモリも 948MB 抱えていた
      #   - 同じ雑音が Loki にも流れ込み、保存領域と検索を圧迫する
      #   - 本物のログがこの中に埋もれる
      #
      # 開いているポートは無く (allowedTCPPorts = [])、到達は Cloudflare
      # Tunnel 経由に限っている。拒否そのものは変わらず、記録だけをやめる。
      logRefusedConnections = false;
    };
  };

  # ログの保存量に上限を置く。
  #
  # 上限が無く 3.9GB まで育っていた。ログは Loki 側にも入るので、こちらは
  # 直近を追えれば足りる。
  services.journald.extraConfig = ''
    SystemMaxUse=1G
    MaxRetentionSec=2week
  '';

  # Timezone
  time.timeZone = "Asia/Tokyo";

  # Locale
  i18n.defaultLocale = "en_US.UTF-8";

  # User configuration
  users.users.yuniruyuni = {
    isNormalUser = true;
    description = "yuniruyuni";
    extraGroups = [ "wheel" "podman" "incus-admin" ];
    # 常駐させる。ログインの有無で切り替わらないようにするため。
    #
    # switch-to-configuration は user@<uid>.service が動いていると、その
    # ユーザの unit を読み直そうとして logind に GID を尋ねる。ssh を抜けた
    # 直後はまだ user@1000 が生きている一方で logind 側の登録は消えており、
    #
    #   Error: Failed to get GID for yuniruyuni
    #   Unknown object '/org/freedesktop/login1/user/_1000'
    #
    # で反映そのものが失敗する。実際に 2 回落ちた。linger を入れると
    # user@1000 が常に居るので、この窓が無くなる。
    linger = true;
    # 個人端末からの手動操作・フル再セットアップ用。
    #
    # GitHub Actions からのデプロイはここではなく opkssh (services/opkssh.nix) が
    # 発行する短命証明書で行う。ここに残っている鍵は、opkssh や sshd を壊す変更を
    # 入れてしまったときの復旧経路でもあるため、両方を同時に失わないよう
    # 個人鍵は必ず残す。
    openssh.authorizedKeys.keys = [
      # RSA-4096 鍵 (2026-12-03 移行: Ed25519 → RSA-4096)
      # NSA CNSA 2.0 勧告 (PP-26-4956) を受け、256 ビット楕円曲線から RSA へ移行。
      "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAACAQC34z73Xa2rJc7iBNNLP3MS4JTYWMx4EIpZBQTO8O9Nf79evs0S7SSsWCg33p7ArO9toDDQQqMWbQdFGBcBdGYFR8BM0S0ZGa21PQMx5VfpvBj91KA8RSzU2GzM+wBrsLsqY0Mh4epUaU45SAOjAuoY67NNfi1n0oVFnokOjCjUrjoBmrBa9P+XqDzmBn243X7FzNDPI3UpE375o8uVytyVP8epUV+K8tva2tEOOvApRmUvFwPidWuPxPZdcnMPbo08gt0ZSFrEN1ApZEjQiKjgzipY1k0VZ7H0TDNSTCMjYyQBplGa4kitje8nQurzObo/lQS9kuDtA2egpcnniuuqGr7hrh/AmWAswE03zX3YsGOBPLGiArITLtxsGAwlnUQPUMxgL9abQjNvBFRSy+284X9WlW3iWOlp4hh9/uHWN5/BET2WFAg+BdwwlbBLW5UgOEPcv76gPQOkMTlD7Nm2ljW5FpLh3qCugotVENk2pviTdpaRwzNONHC6DA33b26u4mBagQ4Ova3d94SpymO2jG44GYMMtdnc97skW2Qy9bhqFkim45LdqTzQjX7NxpdJzf96PCjktsXmZeTHp1vuFwJQo5+m+0Jek8e7eGaLbjixBAWWEc5een6F14FK7voNkL0Y+/2PcPwS2TxVZL8Rv1qEZfUgNFx4bUYjjsXdnQ== yuniruyuni@MacBook-Pro"
      "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAACAQC5YXcoLgHpwsg+6iycQOwbLIoLDqXDvlCmTvEvFvQlZQ+FJuB0R8ZYDw8Y1ZjXFiC54wRCw1n4fd3yAr9ylNSCKTNXR1qlnada+yIkGGiQiuLZnLVRw/ul6VA8+MnGsiDcorNKR+8detE4f4t/j1kfvfHRLVXDyDFwkaUhwuO04sjUei018CnF0cWXTnLls0HTruGs9B0X6w1h3QTG64ei8SEye044I6SAcTEELOkQtsSQzJpQ5eFoo/fMU5p/yoY12gzIqU5uE+Ay9189CJuHzRieK7VVQqnLH8TQBWJ9XJbRRcw7WQB6YaggpWF9X8fjOfvWHWoGP5gHqqa7+MKm7J7NPdZfIsbpuc5IbRl5gpWa3K+Exk93ZPdQ3+w6vFxaQ6nOHo+BJUYQ4MxFYMdoQfYKwU54+wzuOi47s1OKzf1AwwiSghkq4joRAplQ2t3P6l6b+daWW1+66ll1T95jXj0S35WQ+tHdfk3HckIY0P/bD6bwr+VV7ZQJALu/iwTShCIB6DlI3WHJEoQAlcu8fM26esjsyrr4AjZUXGLh0IfRvIF/l27TpngEUO4Kuo5v9YnXXmWMowclumd5g7sjSKdPYIj/UBzx2i5tA1+Ew1AcR9eQ0Acp7P5n+nUklFek5SlNqUINecv5Gwg4ee57zKj/EMAJLmYO7Sk5OIgYbQ== yuniruyuni@WSL"
    ];
  };

  # Enable sudo without password for wheel group
  security.sudo.wheelNeedsPassword = false;

  # SSH brute-force protection
  #
  # 22 番をインターネットに開けるのをやめた (下の openFirewall = false) ので、
  # 公開 IP からの総当たりはもう届かない。cloudflared 経由の接続は localhost
  # から来るため、ここで遮断の対象にもならない。外す理由も特に無いので残す。
  services.fail2ban = {
    enable = true;
    maxretry = 5;
    bantime = "1h";
  };

  # SSH configuration
  services.openssh = {
    enable = true;

    # 22 番をインターネットに公開しない。
    #
    # 既定 (openFirewall = true) では allowedTCPPorts = [ ] とは別に 22 番が
    # 開いており、公開 IP に常時スキャンと総当たりが来ていた。
    #
    # SSH の入口は Cloudflare Tunnel だけにする。CI (apply-nixos.yml と各アプリの
    # deploy-yunirun.yml) も手元の端末も `cloudflared access ssh` で
    # ssh.yuniruyuni.net に入り、トンネルの ingress (cloudflare.tf) は
    # ssh://localhost:22 へ繋ぐ。loopback はファイアウォールを通らないので、
    # この経路は閉じない。sshd 自体は従来どおり全アドレスで listen している。
    #
    # 緊急時 (cloudflared やトンネルが壊れて入れないとき) の入口は
    # Contabo の VNC コンソール。そこから `nixos-rebuild switch --rollback`
    # などで戻す。トンネルが壊れると revert PR も apply-nixos で配れない点に注意。
    openFirewall = false;

    # Ed25519 ホスト鍵を退役させ、RSA-4096 のみ残す。
    #
    # CNSA 2.0 (PP-26-4956) は 2030 年までに楕円曲線を退役させるよう勧告している。
    # ユーザ鍵は既に RSA-4096 へ移行済み (上の authorizedKeys.keys)。
    # ホスト鍵も合わせる。KexAlgorithms は既に mlkem768x25519-sha256 を最優先に
    # しており、鍵交換の PQ 対応は済んでいる。
    #
    # クライアント側の known_hosts に Ed25519 フィンガープリントが残っている場合、
    # 接続時に警告が出る。ただし cloudflared 経由ではホスト鍵検証がスキップされる
    # ため、通常の運用に影響はない。
    hostKeys = [
      { type = "rsa"; bits = 4096; path = "/etc/ssh/ssh_host_rsa_key"; }
    ];

    settings = {
      PermitRootLogin = "no";
      PasswordAuthentication = false;
      X11Forwarding = false;

      # 対話での認証も閉じる。
      #
      # 既定で有効になっているが、入口は公開鍵と opkssh だけで足りている。
      # パスワード認証を切ってあるので実質的な入口にはなっていないが、
      # 使っていない認証経路を開けておく理由が無い。
      #
      # 22 番を公開していた頃は常時スキャンが来ており、認証失敗は 1 日 2000 件を
      # 超えていた (fail2ban が累計 6905 件を遮断済み)。刺さってはいないが、
      # 入口は少ないほうがよい。
      KbdInteractiveAuthentication = false;
    };
  };

  # System packages
  environment.systemPackages = with pkgs; [
    vim
    git
    htop
    tmux
    curl
    wget
    jq
    docker-compose
  ];

  # Enable Podman (rootless Docker alternative)
  virtualisation.podman = {
    enable = true;
    dockerCompat = true;  # Provides 'docker' command alias
    defaultNetwork.settings.dns_enabled = true;
  };

  # Podman socket for docker-compose compatibility
  virtualisation.containers.enable = true;

  # Sysctl security settings
  boot.kernel.sysctl = {
    "net.ipv4.conf.all.send_redirects" = 0;
    "net.ipv4.conf.default.send_redirects" = 0;

    # カーネル硬化: Incus コンテナからの攻撃面を縮小する。
    #
    # コンテナはホストカーネルを共有するため、カーネルの情報漏洩を減らし、
    # 非特権ユーザーが使える危険な機能を制限する。
    "kernel.kptr_restrict" = 2;              # カーネルシンボルアドレスを非公開
    "kernel.unprivileged_bpf_disabled" = 1;  # 非特権 BPF を禁止
    "kernel.perf_event_paranoid" = 3;        # perf イベントを非特権に禁止
    "kernel.dmesg_restrict" = 1;             # カーネルログの非特権アクセスを禁止
  };

  # D-Bus は従来の dbus-daemon のまま据え置く。
  #
  # NixOS 26.05 で既定が dbus-broker に変わった。実装の切り替えは稼働中には
  # 安全に行えず、reboot が要る (release notes: `nixos-rebuild boot` して再起動)。
  # apply-nixos は `nixos-rebuild switch` で反映するので、OS の更新と同時に
  # 切り替えると稼働中に D-Bus を入れ替えることになる。
  #
  # 26.05 からは switch inhibitor がこの値を記録するため、後で "broker" へ
  # 変えると switch が拒否される。移行するときは、この行を消した上で VPS 上で
  # `nixos-rebuild boot --flake .#vps` と再起動を計画して行うこと。
  services.dbus.implementation = "dbus";

  # Enable automatic garbage collection
  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 30d";
  };

  # Enable flakes (optional, for future use)
  nix.settings.experimental-features = [ "nix-command" "flakes" ];

  # System version
  system.stateVersion = "24.05";
}
