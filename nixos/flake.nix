{
  description = "NixOS configuration for Contabo VPS";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";

    # Secret management
    agenix = {
      url = "github:ryantm/agenix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # デプロイシステム。NixOS には依存しない独立したツールで、ここでは
    # 設置と設定を行うモジュールだけを取り込む。
    yunirun = {
      url = "github:yuniruyuni/yunirun";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { self, nixpkgs, agenix, yunirun, ... }: {
    nixosConfigurations.vps = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        # Hardware configuration (generated on VPS)
        ./hardware-configuration.nix

        # Main configuration
        ./configuration.nix

        # Agenix module for secrets
        agenix.nixosModules.default

        # yunirun
        yunirun.nixosModules.default
        ({ pkgs, ... }: {
          # Agenix configuration
          # RSA ホスト鍵を直接 age の identity として使う。
          #
          # 以前は Ed25519 ホスト鍵を ssh-to-age で age 鍵に変換していたが、
          # NSA CNSA 2.0 勧告 (PP-26-4956, 2026-12-02) を受け、256 ビット
          # 楕円曲線への依存を排除するため RSA-4096 ホスト鍵に切り替えた。
          # age は SSH RSA 鍵を直接 identity として扱えるので、変換は不要。
          #
          # フル再構築時は RSA ホスト鍵を復元するか 1Password の鍵で rekey
          # する必要がある点は以前と同じ。
          age.identityPaths = [ "/etc/ssh/ssh_host_rsa_key" ];
        })

        # Secrets configuration
        ./secrets.nix
      ];
    };

    # For deploy-rs or manual deployment
    # Usage: nixos-rebuild switch --flake .#vps --target-host yuniruyuni@ssh.yuniruyuni.net
  };
}
