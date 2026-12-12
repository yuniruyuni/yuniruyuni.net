# yunirun — VPS 上でコンテナ化したアプリを動かすデプロイシステム。
#
# ここに書くのは「どのリポジトリを取り込むか」という取り込みの意思決定だけ。
# アプリの中身に関する設定 (ポート、環境変数、ワークロード) は各リポジトリの
# yunirun.jsonc にあり、デプロイ時に運ばれてくる。
#
# かつて services/apps.nix が同じ役目を担っていたが、こちらへ全て移し終えて
# 撤去した。ポート帯と uid 帯は並行運用のためにずらしたものをそのまま使う。

{ config, ... }:

{
  imports = [ ./yuniview-ingest.nix ];

  services.yunirun = {
    enable = true;
    domain = "yuniruyuni.net";

    # DB パスワード等を暗号化するホスト側の age 秘密鍵。
    # 旧デフォルト (/var/lib/agenix/age-key.txt) は Ed25519 由来の X25519 鍵で
    # 廃止済み。PQ 鍵に切り替える。
    hostKeyPath = "/etc/ssh/age-pq.key";

    # 生成した秘密を復号できる管理者の鍵。ホストを失ったときの復旧経路になる。
    # secrets/secrets.nix の onepassword と同じもの (PQ ハイブリッド)。
    adminRecipient = "age1pq1dungnpkmzhqlvsnaskj63ck0k332ty7pxc3gy8s627f5qjcp8etjejm9d9m6xqh000x6saj4v2sh6w33wychzmrlwkkctgjwjxvh7uhu9z589schhpnuxkv6s0u97vcvhqnjqttsg086kpupfjgy2fq4dm23d97e2ypx3kn4udqh6x788j5ekfwkj6f20sja9rxff24mkdvmfj805zwucqe734kz8elvprc25jpt3qk8kyefgtv6xtcx44aw9jcqt9hunqtcjwju4mdr9dekegq4hpvp3dj6gxftrq8yxn38ndmkl889sp6fys62xtqqzzudcx4ygzv2vxujc4wqs76cc2psctkryzq4dvdzgcc65866f864ky2w2zn2ttprtgt67m8mcpez93ujgfpe8k72rhynx7m9h5v4k9lfuqa3qx3j423z084un5dce8j9vyqfk2flwnw277qmgz605enlwps43rxpfsf8k44vhxvkkwgkk4nhff5ywqxz30s3t0asdd4fx2g9sgdvj5t5l5gznsu4frn3ay2f9cgzlk3ftex5qkshjs7ujyytd26v4lzzj9mt4n05p2qg7eumh3sqjet82q5hs5ypw3yczlqepsjm0qvfcnn5k0st3nmjgkks0wpxyhzgfj3rcv62y88qejkxy230h4rrda9j9mluggs4fvtcwwsdngg3hr3yzsrgyx05zuj9ds7zvdd3fcevxqsz9tyedqxlhwu205k9pt7jgsedpy7lxujpk2dhvgyykt8sgnqkv3vqv9hhzycjzetrmz0hnuujwfw4ryw5we6snpq9qaetrx7pd2y9jr8tprz072tngqv8vlcf0w9lm3sfhnrhjxq3vh82xxerx5ply6kdgkngnnvpnrhxycyjvx5j3xrhr93t8pj4wxkc57g75rf7k5wpcyv2nujv33n297fdf95e5vknvkanp2xfu9esfmm2sqxhdwnrnr9yyd5f5hs9drg4p9d6nfzl23xtwss9qewqd37rzmquvjj98fndgzqvkkhqn4c7yfudtgnyt65kycr3uxuhy90c55s2ky92ge5yxjs9v99jg8sy93nl5dhx3wwxqlfxzctzjr7gycj6ksmrl6unvket0vjs9jlrx2t7uzcvcapp28cyae4cwza04plww7utscgffgf5mhj2hlwlwaazkwvm28pvjcugs0hyy6e2j0fs5cgfdqv00zfm58w6e8jk0xc7m32akv39m7dc953upwq9gsn8zerhpqc2uwzu4kef4qqlck9yscrum3npej3n7mujw0c95s3ydtr7gxt24f4k6rfp4cezg5etm9yclwwvcupgalferkxvz2524fj2p7y730df6zysy69xzjupkypprd70zmkg4qqykj0ztftkwk8ruqy2n2tc54gpn0wv9ync75cluysm64re3za8h0paq8hqdpqv8qth6cr4fkpq5wxexhg8zcf528y9frpe568fhxpq3pwx69237jdal5dm6ms4c0ungge9hd8xgxghll39m3qcd7h9kgj7hym23pdrr3mhwvpc3j4mfn2phzq2vtrmz9jylx8988zxerwczyvtcc6esun44w9nt54f9vnaq7vyd2au3me3wgl20x90tyhm3vn496fw40ce30luv29js3q8lyumxq3aqtr26mfpqps3rfrn2ye68zw2733q8cmucx6pxmw8x9wwl7ckews399fn5gckhdguwuaf2xvem334ckx6qwhhc9pmvwgzrsc68quc7z5ust72ze4fwj5kcugq6paxmdutw9588dmnhfd79eqr2xes7pyqwxlmfd3ymw2dmatjhu9xxudt9ld62azwr2e9qymmvfugdtsw7nq0xxqga9eau8cj5jyck3yan9fpm2q25ugj9gcgt6sq6ftm090hr979u4qta3hmxvdxzt7a";

    # 計測基盤 (メトリクス・ログ・可視化)。
    #
    # 外から HTTP を叩いても健全性の確認にはならない。Cloudflare の
    # stale-while-revalidate により、オリジンが完全に止まっていても 200 が
    # 返る (実測で確認済み)。オリジンの生死はここで見る。
    #
    # すべて 127.0.0.1 にだけ bind する。見るときは ssh のポート転送を使う:
    #   ssh -N -L 8090:127.0.0.1:8090 yuniruyuni.net
    observability.enable = true;
    observability.grafanaImage = "docker.io/grafana/grafana:13.2.5@sha256:9f7aa1e1e3246aade5792d35a738049f7f32f89cd51d1956cf426a4e86268a84";

    # アラートの送り先。alert-relay の webhook に寄せる。
    #
    # その先 (Discord) は alert-relay 側で組む。通知先を変えるのに
    # yunirun も NixOS の宣言も触らずに済む。
    #
    # 8290 は yunirun が alertrelay に割り当てた frontend (HAProxy) のポート。
    # 割り当ては名前から導出されるので変わらない。以前書いていた 5679 は
    # 何も listen しておらず、アラートが届いていなかった。
    observability.alertWebhook = "http://127.0.0.1:8290/webhook/yunirun-alert";

    # アプリ側の秘密 (secrets/<ENV_NAME>.age) を復号する鍵。
    # 公開鍵は age1uar0qhs2aev0s56rh6ckp6exrt76xk7revwpqfgtkwhgu9w4nu5q9eekgs で、
    # yunirun recipient でも表示できる。
    secretsKeyPath = config.age.secrets.yunirun-secrets-key.path;

    # 割り当ての帯。旧 apps.nix と並行して動かすためにずらしたもの。
    # apps.nix は撤去したが、既定値に戻すと稼働中のアプリの uid とポートが
    # 動き、Cloudflare の ingress が指す先を失うのでこのまま使う。
    basePort = 8200;
    baseUID = 6000;

    # 取り込むアプリ。この一覧がそのまま opkssh の認可になるので、
    # アプリ側が自分を勝手に取り込ませることはできない。
    #
    # 名前の末尾に付けていた 2 は、旧 apps.nix と並行して動かす間だけの措置
    # だった。apps.nix を撤去したので外す。
    #
    # 名前は Linux ユーザ・unit 名・HAProxy の backend・opkssh の認可先に
    # そのまま出る。converge は宣言に無いものを片付けないため、ここを
    # 書き換えるだけでは旧名の資源が残り、しかも旧ユーザが uid とポートを
    # 握ったままで新しいユーザを作れない。この変更を入れる前に、ホスト上で
    # yunirun rename を 6 件走らせて割り当てを引き継がせてある。
    # principal は必須。yunirun 側に導出は無い。
    #
    # GitHub は 2026-07-15 以降に作られたリポジトリの sub を、名前ではなく
    # 数値 id を含む形にした。旧形式は名前空間の再利用に弱く、リポジトリを
    # 消して同じ名前で作り直せば同じ sub が再現する。OIDC の仕様は sub を
    # 二度と再割り当てされないものとしているので、旧形式はそれを満たさない。
    # 8 つとも opt-in して新形式へ揃えた。
    #
    # id は不変なので、リポジトリ名を変えてもここを直す必要はない。実測方法:
    #   gh api repos/<owner>/<repo>/actions/oidc/customization/sub
    apps = {
      yuniview = {
        repo = "yuniruyuni/yuniview";
        principal = "repo:yuniruyuni@85034901/yuniview@1466857937:ref:refs/heads/main";
      };
      template = {
        repo = "yuniruyuni/template";
        principal = "repo:yuniruyuni@85034901/template@1203258260:ref:refs/heads/main";
      };
      costume = {
        repo = "yuniruyuni/costume";
        principal = "repo:yuniruyuni@85034901/costume@1181870108:ref:refs/heads/main";
      };
      lom = {
        repo = "yuniruyuni/LegendOfManaWeapon";
        principal = "repo:yuniruyuni@85034901/LegendOfManaWeapon@1181342776:ref:refs/heads/main";
      };
      web = {
        repo = "yuniruyuni/web";
        principal = "repo:yuniruyuni@85034901/web@830180787:ref:refs/heads/main";
      };
      tags = {
        repo = "yuniruyuni/StreamTagInventory";
        principal = "repo:yuniruyuni@85034901/StreamTagInventory@836372101:ref:refs/heads/main";
      };
      post = {
        repo = "yuniruyuni/StreamerPost";
        principal = "repo:yuniruyuni@85034901/StreamerPost@1020573506:ref:refs/heads/main";
      };

      # fighter は 2026-07-27 作成で、最初から新形式だった。他の 6 つは
      # 後から opt-in して揃えたもの。
      #
      # 後半が :ref:refs/heads/main なのは、deploy job に environment: を
      # 付けていないため。付けると :environment:<name> に変わる。
      fighter = {
        repo = "yuniruyuni/FighterNotes";
        principal = "repo:yuniruyuni@85034901/FighterNotes@1313852776:ref:refs/heads/main";
      };
      # shelf。Claude が作ったページを置く、本人だけが見る棚。
      # 保存は app.data の永続領域 (/var/lib/yunirun-data/shelf)。
      shelf = {
        repo = "yuniruyuni/shelf";
        principal = "repo:yuniruyuni@85034901/shelf@1481731723:ref:refs/heads/main";
      };
      # alertrelay。Grafana のアラートを Discord に中継する。
      # アプリ名にハイフンは使えない (Linux ユーザ名・systemd unit 名に出る) ので
      # リポジトリ名 alert-relay とは異なる。
      alertrelay = {
        repo = "yuniruyuni/alert-relay";
        principal = "repo:yuniruyuni@85034901/alert-relay@1482113053:ref:refs/heads/main";
      };
      # hnsummary。Hacker News の要約を定期的に生成する。
      hnsummary = {
        repo = "yuniruyuni/hn-summary";
        principal = "repo:yuniruyuni@85034901/hn-summary@1483364195:ref:refs/heads/main";
      };
      # calendarupdater。Google Calendar を自動更新する。
      calendarupdater = {
        repo = "yuniruyuni/calendar-updater";
        principal = "repo:yuniruyuni@85034901/calendar-updater@1483368120:ref:refs/heads/main";
      };
      # autoshoutout。Twitch raid 検知でシャウトアウトする。
      # リポジトリ名 auto-shoutout とは異なる。
      autoshoutout = {
        repo = "yuniruyuni/auto-shoutout";
        principal = "repo:yuniruyuni@85034901/auto-shoutout@1483348328:ref:refs/heads/main";
      };
      # discordtranslator。Discord メッセージを翻訳する。
      discordtranslator = {
        repo = "yuniruyuni/discord-translator";
        principal = "repo:yuniruyuni@85034901/discord-translator@1483369538:ref:refs/heads/main";
      };
      # StreamerSchedule。本人用の配信予約画面と、直近7日分を照合する定期処理。
      schedule = {
        repo = "yuniruyuni/StreamerSchedule";
        principal = "repo:yuniruyuni@85034901/StreamerSchedule@1493902858:ref:refs/heads/main";
      };
      # stencil。テンプレートに値を差し込んで画像を生成する。
      # 旧名 image-templater (アプリ名にハイフンは使えないので改名した)。
      stencil = {
        repo = "yuniruyuni/stencil";
        principal = "repo:yuniruyuni@85034901/stencil@1484109656:ref:refs/heads/main";
      };
    };
  };
}
