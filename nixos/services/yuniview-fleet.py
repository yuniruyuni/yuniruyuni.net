"""Reconcile the local yuniview installation with yunirun's published inventory."""

import fcntl
import hashlib
import json
import os
import pwd
import re
import secrets
import subprocess
import sys
import tempfile
from pathlib import Path

BASE = Path("/var/lib/yuniview-sidecars")
CONFIG = Path("/etc/yuniview/fleet.json")
JOB = "/etc/yuniview/job"


def name(value):
    if not re.fullmatch("[a-z][a-z0-9-]*", value):
        raise ValueError("invalid app/workload name")
    return value


def targets(info):
    slots = []
    if info["server"]:
        slots = ["blue"] if info.get("singleton") else ["blue", "green"]
    return {("credentials", s) for s in slots} | {
        ("jobs", name(j)) for j in info["scheduled"]
    }


def replace(path, data, mode, gid=None):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as f:
        f.write(data)
        if gid is not None:
            os.fchown(f.fileno(), 0, gid)
        os.fchmod(f.fileno(), mode)
    os.replace(f.name, path)


def unit_files(home, app, kind, key, usage):
    instance = app + "-" + key
    if kind == "jobs":
        path = home / ".config/systemd/user" / (instance + ".service.d/yuniview.conf")
        return {path: f"[Service]\nExecStopPost=-{JOB} capture {app} {key}\n"}
    unit = "yuniview-agent-" + instance
    quad = (
        home
        / ".config/containers/systemd"
        / (instance + ".container.d/yuniview-agent.conf")
    )
    state = home / ".local/state/yuniview" / key
    return {
        quad: f"""[Unit]
Wants={unit}.service
[Container]
Volume={state}/otlp:/run/yuniview-otlp:ro
Environment=OTEL_EXPORTER_OTLP_ENDPOINT=unix:///run/yuniview-otlp/http.sock
Environment=OTEL_EXPORTER_OTLP_INSECURE=true
Environment=OTEL_SERVICE_NAME={app}
""",
        home / ".local/share/systemd/user" / (unit + ".service"): f"""[Unit]
Description=yuniview agent for {instance}
ConditionUser=yunirun-{app}
After={instance}.service
BindsTo={instance}.service
PartOf={instance}.service
[Service]
Environment=PATH=/run/current-system/sw/bin:/usr/bin
ExecStart={BASE}/bin/start-agent {app} {key} {usage}
Restart=on-failure
RestartSec=3
""",
    }


def ctl(*args, check=True):
    return subprocess.run(
        ["systemctl", "--user", *args], check=check, timeout=15
    ).returncode


def as_user(mode, app, usage, wanted, stale):
    # Never let root follow paths or symlinks in a workload's writable home.
    if os.getuid() == 0 or pwd.getpwuid(os.getuid()).pw_name != "yunirun-" + app:
        raise PermissionError(app)
    home = Path.home()
    changed = set()
    for kind, key in stale:
        if kind == "credentials":
            ctl("stop", f"yuniview-agent-{app}-{key}.service", check=False)
        for path in unit_files(home, app, kind, key, usage):
            path.unlink(missing_ok=True)
    for kind, key in wanted:
        if kind == "credentials" and mode != "check":
            state = home / ".local/state/yuniview" / key
            state.mkdir(mode=0o700, parents=True, exist_ok=True)
            (state / "otlp").mkdir(mode=0o755, exist_ok=True)
            (state / "otlp").chmod(0o755)
        for path, data in unit_files(home, app, kind, key, usage).items():
            if path.exists() and path.read_bytes() == data.encode():
                continue
            if mode == "check":
                raise RuntimeError(f"unit drift: {path}")
            path.parent.mkdir(parents=True, exist_ok=True)
            replace(path, data.encode(), 0o644)
            changed.add((kind, key))
    if changed or stale:
        ctl("daemon-reload")
    for kind, key in wanted:
        if kind == "jobs":
            ctl("is-active", "--quiet", f"{app}-{key}.timer")
            if mode != "check":
                subprocess.run([JOB, "deliver", app, key], check=True, timeout=45)
            continue
        unit = f"yuniview-agent-{app}-{key}.service"
        # Never start an app via BindsTo. The active container can be observed
        # without the OTLP mount until the next normal deployment.
        ctl("is-active", "--quiet", f"{app}-{key}.service")
        if mode == "check":
            ctl("is-active", "--quiet", unit)
        elif (kind, key) in changed:
            ctl("restart", unit)
        elif ctl("is-active", "--quiet", unit, check=False):
            ctl("start", unit)


def db(sql):
    return subprocess.check_output(
        [
            "podman",
            "exec",
            "-i",
            "--user",
            "postgres",
            "systemd-yuniview-db",
            "psql",
            "-X",
            "-qAt",
            "-v",
            "ON_ERROR_STOP=1",
            "-U",
            "yuniview",
            "-d",
            "yuniview",
        ],
        input=sql,
        text=True,
        timeout=20,
    ).splitlines()


def credential(path, gid, check):
    if not path.exists():
        if check:
            raise RuntimeError(f"missing credential: {path}")
        path.parent.mkdir(mode=0o750, exist_ok=True)
        os.chown(path.parent, 0, gid)
        replace(path, secrets.token_hex(32).encode(), 0o440, gid)
    if path.stat().st_gid != gid or path.parent.stat().st_gid != gid:
        raise RuntimeError(f"credential owner mismatch: {path}")
    return hashlib.sha256(path.read_bytes()).hexdigest()


def reconcile(mode, only):
    check = mode == "check"
    config = json.loads(CONFIG.read_text())
    apps = set(json.loads(Path("/etc/yunirun/config.json").read_text())["apps"])
    ledger = json.loads(Path("/var/lib/yunirun/allocations.json").read_text())[
        "entries"
    ]
    existing = {}
    for kind in ["credentials", "jobs"]:
        directory = BASE / kind
        if not check:
            directory.mkdir(exist_ok=True)
        for path in directory.glob("*/*"):
            if (
                path.is_file()
                and not path.name.startswith(".")
                and not path.name.endswith(".new")
            ):
                existing.setdefault(name(path.parent.name), set()).add(
                    (kind, name(path.name))
                )
    registered = set(
        db("SELECT token_sha256,source_id,workload,slot FROM agent_credentials;")
    )
    fresh = (
        set(
            db(
                "SELECT source_id,slot FROM agent_credentials c WHERE workload='app' AND EXISTS "
                "(SELECT 1 FROM telemetry_batches b WHERE b.source_id=c.source_id AND b.slot=c.slot "
                "AND b.signal='resources' AND observed_at > now()-interval '5 minutes');"
            )
        )
        if check
        else set()
    )
    errors = []
    if only and only not in apps:
        raise SystemExit(f"unknown app: {only}")
    for app in sorted(apps | existing.keys()):
        if only and only != app:
            continue
        try:
            name(app)
            enabled = app in apps and app not in config["exclude"]
            wanted = (
                targets(
                    json.loads((Path("/run/yunirun") / app / "app.json").read_text())
                )
                if enabled
                else set()
            )
            stale = existing.get(app, set()) - wanted
            if stale and check:
                raise RuntimeError(f"unused credentials: {stale}")
            user = "yunirun-" + app
            try:
                account = pwd.getpwnam(user)
            except KeyError:
                if enabled:
                    raise
                account = None
            if enabled and (
                not account.pw_uid
                or account.pw_uid != ledger[app]["UID"]
                or account.pw_gid != ledger[app]["GID"]
            ):
                raise RuntimeError("allocation mismatch")
            changes = []
            for kind, key in wanted:
                digest = credential(BASE / kind / app / key, account.pw_gid, check)
                work, slot = ("app", key) if kind == "credentials" else (key, "")
                if f"{digest}|{app}|{work}|{slot}" not in registered:
                    if check:
                        raise RuntimeError(f"unregistered: {key}")
                    changes.append(
                        f"INSERT INTO sources(id) VALUES ('{app}') ON CONFLICT DO NOTHING; "
                        f"INSERT INTO agent_credentials(token_sha256,source_id,workload,slot) VALUES ('{digest}','{app}','{work}','{slot}');"
                    )
                if check and slot and f"{app}|{slot}" not in fresh:
                    raise RuntimeError(f"no recent resource samples: {slot}")
            for kind, key in stale:
                digest = hashlib.sha256(
                    (BASE / kind / app / key).read_bytes()
                ).hexdigest()
                changes.append(
                    f"DELETE FROM agent_credentials WHERE source_id='{app}' AND token_sha256='{digest}';"
                )
            if changes:
                db("BEGIN;\n" + "\n".join(changes) + "\nCOMMIT;")
            if account and account.pw_uid and (wanted or stale):
                usage = config["usage"].get(app, "")
                if usage not in ("", "account", "browser"):
                    raise ValueError("usage")
                subprocess.run(
                    [
                        "sudo",
                        "-n",
                        "-H",
                        "-u",
                        user,
                        "env",
                        "XDG_RUNTIME_DIR=/run/user/" + str(account.pw_uid),
                        "PATH=/run/current-system/sw/bin",
                        sys.executable,
                        "-I",
                        __file__,
                        "user",
                        json.dumps([mode, app, usage, sorted(wanted), sorted(stale)]),
                    ],
                    check=True,
                    timeout=80,
                )
            for kind, key in stale:
                (BASE / kind / app / key).unlink()
                folder = BASE / kind / app
                if not any(folder.iterdir()):
                    folder.rmdir()
        except (
            OSError,
            ValueError,
            KeyError,
            RuntimeError,
            subprocess.SubprocessError,
        ) as exc:
            errors.append(app)
            print(f"{app}: {exc}", file=sys.stderr)
    if errors:
        raise SystemExit("monitoring: " + ", ".join(errors))


if __name__ == "__main__":
    if sys.argv[1] == "user":
        as_user(*json.loads(sys.argv[2]))
    else:
        with (BASE / "install.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            reconcile(sys.argv[1], sys.argv[2] if len(sys.argv) > 2 else "")
