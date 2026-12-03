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
          # age ネイティブ PQ (ML-KEM-768 + X25519) 鍵を identity として使う。
          #
          # 以前は Ed25519 ホスト鍵を ssh-to-age で age X25519 鍵に変換していた。
          # NSA CNSA 2.0 勧告 (PP-26-4956, 2026-12-02) を受け、256 ビット楕円
          # 曲線への依存を排除。age v1.3.0+ のハイブリッド PQ 鍵は古典攻撃と
          # 量子攻撃の両方に耐性がある。
          #
          # SSH ホスト鍵とは独立した age 固有鍵。フル再構築時はこの鍵を復元
          # するか 1Password の鍵で rekey する必要がある。
          age.identityPaths = [ "/etc/ssh/age-pq.key" ];
        })

        # Secrets configuration
        ./secrets.nix
      ];
    };

    # For deploy-rs or manual deployment
    # Usage: nixos-rebuild switch --flake .#vps --target-host yuniruyuni@ssh.yuniruyuni.net
  };
}
