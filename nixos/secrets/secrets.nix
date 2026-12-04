# Agenix secrets configuration
# This file defines which age keys can decrypt which secrets
#
# To encrypt a secret:
#   cd nixos/secrets
#   nix run github:ryantm/agenix -- -e <secret-name>.age
#
# Or using EDITOR:
#   EDITOR=vim nix run github:ryantm/agenix -- -e <secret-name>.age
#
# To rekey all secrets (after changing keys):
#   nix run github:ryantm/agenix -- -r

let
  # VPS age ポスト量子ハイブリッド鍵 (ML-KEM-768 + X25519)
  #
  # 2026-12-03 移行: Ed25519 (ssh-to-age) → age ネイティブ PQ 鍵。
  # NSA CNSA 2.0 勧告 (PP-26-4956) を受け、256 ビット楕円曲線への依存を排除。
  # age v1.3.0+ のハイブリッド PQ 鍵は ML-KEM-768 と X25519 の両方で保護
  # されるため、どちらか一方が破られても安全性が維持される。
  # 秘密鍵は /etc/ssh/age-pq.key に保管。
  vps = "age1pq1423u5tuyr57ckd20x4kwxc92ssjymylsjgxl52rvr9d0s5aumwjndgzmv3dvg398cqs7k2tc56mryx3q4z7lpnny7wqswznuxczkv633vrnnkz63fjd6xxmgyttjcs8uc0xltduxzv4zpg3htffkljkj4d9ps28cmfz5dzqd6frv0eles0039gmatjvt579n22usewnqt58fp0yzl964a8qr73d2zm4s33mjc0f5sjttt762cuamhxtsyx2ptwhq7emv89nq5adf3q5xdgkwwnwjfx6q62zuggcsczqh9rx4hs3vgvmka3pe4wm5qher899y5rrwujd2k33wg6tcad9kwkdssuw6xw83zsxxrqvkgkz28kdms49xgkhchqt9xgsjqdyz2pyss399w5f6rk9mc6ch6yar2pl55wnkadvssppramtey7a5vxejyr8krxla725k7n4sc7egwxgwkdquxjy2x92qrqdp7vjcp0laf9tvusqlumzllfugg8jsrqp32gmpsx4lx3gheyu9yx3me0ck8yrnpwlexxagwetx4zy985mn800fv6sqpffgt029nfpuwwu0tg8nf9y5rpkr6pnuggrgnjp5hfw8ajxkpg4mx92rkjjq4gsyqu2tx7889dsccekt72943982wthxv5kjrjv6kuun4u5e2mjpndka2ahmqvdksw5h9jstsey3vask2935txu05694xa0mwqpqdrcy7zuydqsjdrnxj76mjatm4jt0vjw5kj9lq2pn7laspc9ue9sgexjpef6taksr68xtsd7kstgusel0x56rj54x036fe8z05qkaucsfscyzxdpsfukh2djvvkjc75l3saj6g9xq9suqqvvfzn37wgkhg72q9hre0ecjqg0tw3hh3vz8h9rp8l6fhsncj5ggxk5zz69gsqph59fqdpe2cd8k5nys5j5nrhrvl62r7wsnnm6gzwfy4qv4fkuc5pcz5ya8wp0hxn3jqy2nyvgs02jyafgv3uutx56hspn5vrzajffc6xg90g0xj3rlsvmf5d4f07teawyvrvunzc0wyqfk7rpq47a566c4s6p9qz4vapkr75fpgus2fyyspg66qh4my20uc55f90mx4wjg3t2pj6hexwcjgk9a3jwgkq4t89wqj7u9vax78s2qtmaqr6tsvx3nx7dgqvehqvvdc5d4hu5gn2rtqeqlew0dycykrkd57vgjfkfsyadx999p9k32gg95d2gpvv96xdgjkvl4uzcfpxp58lgx9r0s0qshzka50z6c5d2xzxxme0ag9x8saswuvkz3ryt4jfykru8mvvnraz3dqddk4xve8h9e306yzs78av459w3hqkq4dunqgyfjqd0wqax8mwgs3wdunsvy8pzfjp5c4rqvt8rek3vh03te3xplcgd8fwvnhzrltqm93au5vgpw2c0fa36rn2y7mv7ykd0gd9nazqrw7kdjrejk2mjyg3ycylmrjjart2derdfz56d6ec5gytrz4n365ky0a9qghtkgp05fc2uxqmhznfun97pxa0xtdv5rhtkxrrcysaxp6pkvt47qlvcn3gjjgqly52a9qzg3xvmjmn3zwegp49nx9vgm9q2jmefter5xehsdt2lf5za4lkzwl3p3gwnjj7sgkdccgf68qnzd343c6a7hnk0d25lu2u6syyn8yurnd42fxwe42sg6w9lz4zqevrfg4um6dax75zm2lpn6kzaaxnu4mwue0fenzqgag2prlnzvrhruy7kxp8f0pjjl67w5ceyg0cw29mm3fdc9487pjpw7xvu396ftn73s8pthx3pp0pacdt532nw3zd0d3t86y44y9sldr2r32n6cthymmkd6furyxn02f7hw55ltxzkpcws4k2l727zyn0lk943c69v0k868nguhy22d237ugs8ex6h3";

  # 1Password infrastructure-admin PQ 鍵 (disaster recovery, for rekeying when VPS changes)
  #
  # 2026-12-03 移行: X25519 → PQ ハイブリッド。
  # VPS 鍵と同様に PQ 化。age は PQ 鍵と古典鍵の混在を拒否するため、
  # 全 recipient を PQ に揃える必要がある。
  # 秘密鍵は 1Password の infrastructure-admin vault に保管。
  onepassword = "age1pq1dungnpkmzhqlvsnaskj63ck0k332ty7pxc3gy8s627f5qjcp8etjejm9d9m6xqh000x6saj4v2sh6w33wychzmrlwkkctgjwjxvh7uhu9z589schhpnuxkv6s0u97vcvhqnjqttsg086kpupfjgy2fq4dm23d97e2ypx3kn4udqh6x788j5ekfwkj6f20sja9rxff24mkdvmfj805zwucqe734kz8elvprc25jpt3qk8kyefgtv6xtcx44aw9jcqt9hunqtcjwju4mdr9dekegq4hpvp3dj6gxftrq8yxn38ndmkl889sp6fys62xtqqzzudcx4ygzv2vxujc4wqs76cc2psctkryzq4dvdzgcc65866f864ky2w2zn2ttprtgt67m8mcpez93ujgfpe8k72rhynx7m9h5v4k9lfuqa3qx3j423z084un5dce8j9vyqfk2flwnw277qmgz605enlwps43rxpfsf8k44vhxvkkwgkk4nhff5ywqxz30s3t0asdd4fx2g9sgdvj5t5l5gznsu4frn3ay2f9cgzlk3ftex5qkshjs7ujyytd26v4lzzj9mt4n05p2qg7eumh3sqjet82q5hs5ypw3yczlqepsjm0qvfcnn5k0st3nmjgkks0wpxyhzgfj3rcv62y88qejkxy230h4rrda9j9mluggs4fvtcwwsdngg3hr3yzsrgyx05zuj9ds7zvdd3fcevxqsz9tyedqxlhwu205k9pt7jgsedpy7lxujpk2dhvgyykt8sgnqkv3vqv9hhzycjzetrmz0hnuujwfw4ryw5we6snpq9qaetrx7pd2y9jr8tprz072tngqv8vlcf0w9lm3sfhnrhjxq3vh82xxerx5ply6kdgkngnnvpnrhxycyjvx5j3xrhr93t8pj4wxkc57g75rf7k5wpcyv2nujv33n297fdf95e5vknvkanp2xfu9esfmm2sqxhdwnrnr9yyd5f5hs9drg4p9d6nfzl23xtwss9qewqd37rzmquvjj98fndgzqvkkhqn4c7yfudtgnyt65kycr3uxuhy90c55s2ky92ge5yxjs9v99jg8sy93nl5dhx3wwxqlfxzctzjr7gycj6ksmrl6unvket0vjs9jlrx2t7uzcvcapp28cyae4cwza04plww7utscgffgf5mhj2hlwlwaazkwvm28pvjcugs0hyy6e2j0fs5cgfdqv00zfm58w6e8jk0xc7m32akv39m7dc953upwq9gsn8zerhpqc2uwzu4kef4qqlck9yscrum3npej3n7mujw0c95s3ydtr7gxt24f4k6rfp4cezg5etm9yclwwvcupgalferkxvz2524fj2p7y730df6zysy69xzjupkypprd70zmkg4qqykj0ztftkwk8ruqy2n2tc54gpn0wv9ync75cluysm64re3za8h0paq8hqdpqv8qth6cr4fkpq5wxexhg8zcf528y9frpe568fhxpq3pwx69237jdal5dm6ms4c0ungge9hd8xgxghll39m3qcd7h9kgj7hym23pdrr3mhwvpc3j4mfn2phzq2vtrmz9jylx8988zxerwczyvtcc6esun44w9nt54f9vnaq7vyd2au3me3wgl20x90tyhm3vn496fw40ce30luv29js3q8lyumxq3aqtr26mfpqps3rfrn2ye68zw2733q8cmucx6pxmw8x9wwl7ckews399fn5gckhdguwuaf2xvem334ckx6qwhhc9pmvwgzrsc68quc7z5ust72ze4fwj5kcugq6paxmdutw9588dmnhfd79eqr2xes7pyqwxlmfd3ymw2dmatjhu9xxudt9ld62azwr2e9qymmvfugdtsw7nq0xxqga9eau8cj5jyck3yan9fpm2q25ugj9gcgt6sq6ftm090hr979u4qta3hmxvdxzt7a";

  # Systems that need to decrypt secrets at runtime
  systems = [ vps ];

  # Admins who can rekey secrets
  admins = [ onepassword ];
in
{
  # Cloudflared tunnel token
  "cloudflared-token.age".publicKeys = systems ++ admins;

  # n8n encryption key
  "n8n-encryption-key.age".publicKeys = systems ++ admins;

  # Mackerel API key
  "mackerel-api-key.age".publicKeys = systems ++ admins;

  # rclone config for Google Drive backup
  "rclone-config.age".publicKeys = systems ++ admins;

  # yunirun がアプリ側の秘密 (secrets/<ENV_NAME>.age) を復号するための age 秘密鍵。
  #
  # ホスト鍵 (vps) とは別に持つ。ホスト鍵は ssh のホスト鍵から導いているので
  # ホストを作り直すと変わるが、アプリのリポジトリにある暗号文は人が暗号化した
  # もので、鍵が変わると全アプリで暗号化し直しになる。
  #
  # 対応する公開鍵: age1pq1uhautp3t5jwghn0szpcx2x93ftuyy3z4hxfg3vfts5ftnck9w...
  # (PQ ハイブリッド ML-KEM-768 + X25519、2026-12-03 ローテーション)
  "yunirun-secrets-key.age".publicKeys = systems ++ admins;

  # GitHub Actions self-hosted runner PAT (org scope)
  "github-runner-token.age".publicKeys = systems ++ admins;

  # PostgreSQL DB passwords (per-app: owner + app user)
}
