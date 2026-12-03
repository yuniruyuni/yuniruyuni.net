# Backup/restore configuration for VPS services
# Uses rclone to backup to Google Drive
#
# Scripts provided:
# - n8n-backup: Backup n8n data to Google Drive
# - n8n-restore: Restore n8n data from Google Drive
#
# Automated daily backup via systemd timer

{ config, pkgs, lib, ... }:

let

  # バックアップが成功した事実を計測基盤へ残す道具。ExecStartPost から呼ぶ。
  backupMetric = import ../pkgs/backup-metric.nix { inherit pkgs; };
  # 置き場は yunirun の計測基盤が作る。中身が何かは yunirun 側は知らない。
  textfileDir = "${config.services.yunirun.observability.dir}/textfile";
  # Backup destination on Google Drive
  gdrive_remote = "gdrive";
  gdrive_path_n8n = "n8n";

  # Backup staging directory (restricted permissions, avoids world-readable /tmp)
  staging_dir = "/var/lib/backups/staging";

  # Age public key for backup encryption (1Password infrastructure-admin)
  # Decrypt with: age -d -i <infrastructure-admin-age-key> <file>.age
  age_recipient = "age1t5u8r467lwp2t5d0qjr38va4nmly3wyg5k9fwttaakmu66q4zyvqq58qav";

  # rclone config path (generated from agenix secret)
  rclone_config_path = "/var/lib/rclone/rclone.conf";

  # Script to generate rclone config from agenix secret
  rcloneConfigScript = pkgs.writeShellScript "rclone-config-setup" ''
    mkdir -p /var/lib/rclone
    chown root:incus-admin /var/lib/rclone
    chmod 770 /var/lib/rclone
    cp ${config.age.secrets.rclone-config.path} ${rclone_config_path}
    chown root:incus-admin ${rclone_config_path}
    chmod 660 ${rclone_config_path}
  '';

  # n8n data directory
  n8n_data_dir = "/var/lib/n8n/data";

  # Backup n8n to Google Drive
  n8nBackup = pkgs.writeShellScriptBin "n8n-backup" ''
    set -euo pipefail

    TIMESTAMP=$(date +%Y%m%d_%H%M%S)
    BACKUP_FILE="${staging_dir}/n8n-backup-$TIMESTAMP.tar.gz"
    ENCRYPTED_FILE="$BACKUP_FILE.age"
    RCLONE_CONFIG="${rclone_config_path}"

    # Remove staging files on every exit path, and make sure n8n is brought
    # back up. With `set -e` a failure after the stop below (e.g. tar running
    # out of disk) used to abort the script and leave n8n down indefinitely,
    # as well as leaving the *plaintext* archive on disk.
    N8N_STOPPED=0
    cleanup() {
      rm -f "$BACKUP_FILE" "$ENCRYPTED_FILE"
      if [ "$N8N_STOPPED" -eq 1 ]; then
        systemctl start podman-n8n || true
      fi
    }
    trap cleanup EXIT

    echo "Starting backup of n8n data..."

    # Stop n8n for consistent backup
    echo "Stopping n8n..."
    systemctl stop podman-n8n || true
    N8N_STOPPED=1
    sleep 2

    # Create backup
    echo "Creating archive..."
    tar -czf "$BACKUP_FILE" -C "$(dirname ${n8n_data_dir})" "$(basename ${n8n_data_dir})"

    # Restart n8n
    echo "Restarting n8n..."
    systemctl start podman-n8n
    N8N_STOPPED=0

    # Encrypt backup before upload
    echo "Encrypting backup..."
    ${pkgs.age}/bin/age -r "${age_recipient}" -o "$ENCRYPTED_FILE" "$BACKUP_FILE"
    rm -f "$BACKUP_FILE"

    echo "Uploading to Google Drive..."
    ${pkgs.rclone}/bin/rclone --config "$RCLONE_CONFIG" \
      copy "$ENCRYPTED_FILE" ${gdrive_remote}:${gdrive_path_n8n}/ \
      --progress

    # Keep only last 7 backups on Google Drive
    echo "Cleaning up old backups..."
    ${pkgs.rclone}/bin/rclone --config "$RCLONE_CONFIG" \
      delete ${gdrive_remote}:${gdrive_path_n8n}/ \
      --min-age 7d \
      --drive-use-trash=false

    echo "Backup completed successfully!"
    echo "Uploaded: ${gdrive_remote}:${gdrive_path_n8n}/$(basename $ENCRYPTED_FILE)"
  '';

  # Restore n8n from Google Drive
  n8nRestore = pkgs.writeShellScriptBin "n8n-restore" ''
    set -euo pipefail

    RCLONE_CONFIG="${rclone_config_path}"
    RESTORE_DIR="${staging_dir}/n8n-restore"

    echo "Listing available backups..."
    ${pkgs.rclone}/bin/rclone --config "$RCLONE_CONFIG" \
      ls ${gdrive_remote}:${gdrive_path_n8n}/ | grep "n8n-backup" | sort -r | head -10

    echo ""
    read -p "Enter backup filename to restore (or 'latest' for most recent): " BACKUP_NAME

    if [ "$BACKUP_NAME" = "latest" ]; then
      BACKUP_NAME=$(${pkgs.rclone}/bin/rclone --config "$RCLONE_CONFIG" \
        ls ${gdrive_remote}:${gdrive_path_n8n}/ | grep "n8n-backup" | sort -r | head -1 | awk '{print $2}')
      echo "Using latest backup: $BACKUP_NAME"
    fi

    if [ -z "$BACKUP_NAME" ]; then
      echo "Error: No backup specified"
      exit 1
    fi

    echo ""
    read -p "Enter path to age identity file for decryption: " AGE_KEY

    if [ ! -f "$AGE_KEY" ]; then
      echo "Error: Identity file not found: $AGE_KEY"
      exit 1
    fi

    # Download backup
    mkdir -p "$RESTORE_DIR"
    echo "Downloading backup from Google Drive..."
    ${pkgs.rclone}/bin/rclone --config "$RCLONE_CONFIG" \
      copy ${gdrive_remote}:${gdrive_path_n8n}/"$BACKUP_NAME" "$RESTORE_DIR/" \
      --progress

    # Decrypt backup
    echo "Decrypting backup..."
    DECRYPTED_FILE="$RESTORE_DIR/$(basename "$BACKUP_NAME" .age)"
    ${pkgs.age}/bin/age -d -i "$AGE_KEY" -o "$DECRYPTED_FILE" "$RESTORE_DIR/$BACKUP_NAME"
    rm -f "$RESTORE_DIR/$BACKUP_NAME"

    # Stop n8n
    echo "Stopping n8n..."
    sudo systemctl stop podman-n8n || true
    sleep 2

    # Backup current data (just in case)
    if [ -d "${n8n_data_dir}" ]; then
      echo "Backing up current data..."
      sudo mv "${n8n_data_dir}" "${n8n_data_dir}.bak.$(date +%Y%m%d_%H%M%S)"
    fi

    # Restore data
    echo "Restoring data..."
    sudo mkdir -p "$(dirname ${n8n_data_dir})"
    sudo tar -xzf "$DECRYPTED_FILE" -C "$(dirname ${n8n_data_dir})"
    sudo chown -R 1000:1000 "${n8n_data_dir}"

    # Restart n8n
    echo "Restarting n8n..."
    sudo systemctl start podman-n8n

    # Cleanup
    rm -rf "$RESTORE_DIR"

    echo "Restore completed successfully!"
  '';

in
{
  # Backup staging directory with restricted permissions
  systemd.tmpfiles.rules = [
    "d /var/lib/backups/staging 0700 yuniruyuni users -"
  ];

  # Install rclone and helper scripts
  environment.systemPackages = [
    pkgs.rclone
    pkgs.age
    n8nBackup
    n8nRestore
  ];

  # rclone config setup service (runs before backup)
  systemd.services.rclone-config-setup = {
    description = "Setup rclone configuration from agenix secret";
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = rcloneConfigScript;
      RemainAfterExit = true;
    };
  };

  # Daily n8n backup timer
  systemd.timers.n8n-backup = {
    description = "Daily backup of n8n data";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      Persistent = true;
      RandomizedDelaySec = "1h";
    };
  };

  # n8n backup service
  systemd.services.n8n-backup = {
    description = "Backup n8n data to Google Drive";
    after = [ "network-online.target" "rclone-config-setup.service" ];
    wants = [ "network-online.target" ];
    requires = [ "rclone-config-setup.service" ];
    path = [ pkgs.rclone pkgs.age pkgs.coreutils pkgs.gnugrep pkgs.gnutar pkgs.gzip pkgs.systemd ];
    serviceConfig = {
        # ExecStart が 0 で終わったときにしか動かない。成功の判定を自前で書かずに済む。
        ExecStartPost = "${backupMetric}/bin/backup-metric ${textfileDir} n8n";
      Type = "oneshot";
      ExecStart = "${n8nBackup}/bin/n8n-backup";
      TimeoutStartSec = "30min";
    };
  };
}
