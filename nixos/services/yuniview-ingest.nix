# Management traffic uses the yunirun frontend. Agents mount only the directory
# containing this socket; the two backends expose the ingestion-only listener.
{ pkgs, ... }:
let
  fleet = pkgs.writeShellScript "yuniview-fleet" ''
    export PATH=/run/wrappers/bin:/run/current-system/sw/bin
    exec ${pkgs.python3}/bin/python3 -I ${./yuniview-fleet.py} "$@"
  '';
  configFile = pkgs.writeText "yuniview-ingest.cfg" ''
    defaults
      mode http
      timeout connect 2s
      timeout client 30s
      timeout server 30s
    frontend ingest
      bind /run/yuniview-ingest/http.sock mode 666
      http-request deny deny_status 404 unless METH_POST { path /api/agent/v1/batches }
      default_backend collectors
    backend collectors
      server blue 127.0.0.1:18271 check
      server green 127.0.0.1:18272 check
  '';
  dropin = port: {
    text = ''
      [Container]
      PublishPort=127.0.0.1:${toString port}:3001
      # Forward host loopback alert-relay (8290) into the container loopback for monitor webhooks.
      Network=pasta:-T,8290
      Environment=MONITOR_WEBHOOK_URL=http://127.0.0.1:8290/webhook/yuniview
    '';
  };
in {
  environment.etc."containers/systemd/users/6007/yuniview-blue.container.d/ingest.conf" = dropin 18271;
  environment.etc."containers/systemd/users/6007/yuniview-green.container.d/ingest.conf" = dropin 18272;

  # Keep host-specific integration here; neither yunirun nor app deployments
  # need to know the collector schema or wait for its database.
  environment.etc."yuniview/fleet.json".text = builtins.toJSON {
    exclude = [ ];
    # Only apps already emitting daily usage marks need a usage socket.
    usage = {
      costume = "browser";
      fighter = "browser";
      lom = "browser";
      template = "browser";
      web = "browser";
      post = "account";
      tags = "account";
      yuniview = "account";
    };
  };
  environment.etc."yuniview/job".source = pkgs.writeShellScript "yuniview-job" ''
    export PATH=/run/current-system/sw/bin
    exec ${pkgs.python3}/bin/python3 -I ${./yuniview-job.py} "$@"
  '';
  environment.etc."yunirun/check-monitoring".source = pkgs.writeShellScript "check-monitoring" ''
    exec ${fleet} check "$@"
  '';
  systemd.services.yunirun-converge.serviceConfig.ExecStartPost =
    "-${pkgs.systemd}/bin/systemctl --no-block start yuniview-fleet.service";
  systemd.services.yuniview-fleet = {
    description = "Reconcile yuniview sources and collect scheduled runs";
    after = [ "yunirun-converge.service" "yuniview-ingest.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${fleet} sync";
      TimeoutStartSec = "4min";
    };
  };
  systemd.timers.yuniview-fleet = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "2min";
      OnUnitInactiveSec = "2min";
      AccuracySec = "10s";
    };
  };

  systemd.services.yuniview-ingest = {
    description = "yuniview agent ingestion socket";
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      DynamicUser = true;
      RuntimeDirectory = "yuniview-ingest";
      RuntimeDirectoryMode = "0755";
      ExecStart = "${pkgs.haproxy}/bin/haproxy -W -db -f ${configFile}";
      Restart = "on-failure";
      NoNewPrivileges = true;
    };
  };

  # The yunirun router logs every app's requests, including apps that keep no
  # request records of their own. This agent follows that log and delivers
  # each line as an access of its app and slot, with the slot's credential.
  # The binary and credentials are the ones yuniview's attach script installs;
  # it restarts this unit when it replaces the binary. Root only to read
  # those root-owned files and the system journal: it holds no capabilities.
  systemd.services.yuniview-router = {
    description = "yuniview agent for the yunirun router's request log";
    wantedBy = [ "multi-user.target" ];
    after = [ "yunirun-haproxy.service" "yuniview-ingest.service" ];
    unitConfig.ConditionPathExists = "/var/lib/yuniview-sidecars/bin/agent";
    path = [ pkgs.systemd ];
    serviceConfig = {
      ExecStart = builtins.concatStringsSep " " [
        "/var/lib/yuniview-sidecars/bin/agent"
        "-router-container yunirun-haproxy"
        "-router-credentials /var/lib/yuniview-sidecars/credentials"
        "-state /var/lib/yuniview-router"
        "-socket /run/yuniview-ingest/http.sock"
        "-endpoint http://localhost/api/agent/v1/batches"
      ];
      StateDirectory = "yuniview-router";
      StateDirectoryMode = "0700";
      Restart = "always";
      RestartSec = 5;
      CapabilityBoundingSet = "";
      AmbientCapabilities = "";
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      RestrictAddressFamilies = [ "AF_UNIX" ];
    };
  };
}
