"""Run as the app user. Capture each timer invocation locally, deliver outside its unit."""

import datetime as dt
import hashlib
import http.client
import json
import os
import socket
import subprocess
import sys
import tempfile
from pathlib import Path


def atomic(path, data):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as f:
        f.write(data)
    os.replace(f.name, path)


def capture(folder, unit):
    fields = (
        "InvocationID,Result,ExecMainStatus,ExecMainCode,ExecMainExitTimestamp,"
        "ExecMainStartTimestampMonotonic,ExecMainExitTimestampMonotonic,MemoryPeak"
    )
    raw = subprocess.check_output(
        ["systemctl", "--user", "show", unit, "--timestamp=us", "-p", fields],
        text=True,
        timeout=4,
        env=dict(os.environ, TZ="UTC", LC_ALL="C"),
    )
    status = dict(line.split("=", 1) for line in raw.splitlines())
    run = status["InvocationID"]
    if not run or not status["ExecMainExitTimestamp"]:
        return
    if (folder / "sent").exists() and (folder / "sent").read_text() == run:
        return
    if (folder / (run + ".json")).exists():
        return
    end = dt.datetime.strptime(
        status["ExecMainExitTimestamp"].split(" UTC")[0], "%a %Y-%m-%d %H:%M:%S.%f"
    ).replace(tzinfo=dt.UTC)
    status["at"] = end.isoformat()
    # During ExecStopPost, Result may not yet have been published.
    status["Result"] = os.getenv("SERVICE_RESULT", status["Result"])
    atomic(folder / (run + ".json"), json.dumps(status).encode())


def measurements(row, previous):
    elapsed = (
        int(row["ExecMainExitTimestampMonotonic"])
        - int(row["ExecMainStartTimestampMonotonic"])
    ) / 1e6
    end = dt.datetime.fromisoformat(row["at"]).timestamp()
    success = row["Result"] == "success"
    values = {
        "job.duration": (elapsed, "s"),
        "job.exit_status": (int(row["ExecMainStatus"]), "1"),
        "job.success": (int(success), "1"),
        "job.last_run": (end, "s"),
    }
    if success or previous:
        values["job.last_success"] = (end if success else previous, "s")
    if row["MemoryPeak"].isdigit() and int(row["MemoryPeak"]) < 2**64 - 1:
        values["job.memory_peak"] = (int(row["MemoryPeak"]), "By")
    return {
        "resourceMetrics": [
            {
                "scopeMetrics": [
                    {
                        "metrics": [
                            {
                                "name": k,
                                "unit": unit,
                                "gauge": {
                                    "dataPoints": [
                                        {
                                            "asDouble": v,
                                            "timeUnixNano": str(int(end * 1e9)),
                                        }
                                    ]
                                },
                            }
                            for k, (v, unit) in values.items()
                        ]
                    }
                ]
            }
        ]
    }


def logs(row, unit):
    raw = subprocess.check_output(
        [
            "journalctl",
            "--no-pager",
            "-o",
            "json",
            "-n",
            "256",
            "--output-fields=MESSAGE",
            "_SYSTEMD_INVOCATION_ID=" + row["InvocationID"],
            "CONTAINER_NAME=systemd-" + unit,
        ],
        timeout=8,
    )
    lines = [
        {
            "at": row["at"],
            "line": "systemd: {} (code={} status={})".format(
                row["Result"], row["ExecMainCode"], row["ExecMainStatus"]
            ),
        }
    ]
    for item in raw.splitlines():
        entry = json.loads(item)
        message = entry.get("MESSAGE")
        if isinstance(message, str):
            at = dt.datetime.fromtimestamp(
                int(entry["__REALTIME_TIMESTAMP"]) / 1e6, dt.UTC
            )
            lines.append(
                {"at": at.isoformat(), "line": message.replace("\0", "")[:4096]}
            )
    return lines


def send(source, token, at, signal, payload, part=0):
    key = f"{source['instance']}:{signal}:{part}"
    batch = {
        "id": hashlib.sha256(key.encode()).hexdigest()[:32],
        "source": source,
        "signal": signal,
        "time": at,
        "payload": payload,
    }
    with socket.socket(socket.AF_UNIX) as sock:
        sock.settimeout(10)
        sock.connect("/run/yuniview-ingest/http.sock")
        conn = http.client.HTTPConnection("localhost")
        conn.sock = sock
        conn.request(
            "POST",
            "/api/agent/v1/batches",
            json.dumps(batch, ensure_ascii=False).encode(),
            {"Authorization": "Bearer " + token, "Content-Type": "application/json"},
        )
        with conn.getresponse() as response:
            if response.status != 204:
                raise RuntimeError(f"{signal}: HTTP {response.status}")


def main(mode, app, job):
    unit = app + "-" + job
    folder = Path.home() / ".local/state/yuniview/jobs" / job
    folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    capture(folder, unit + ".service")
    if mode == "capture":
        return
    token = (Path("/var/lib/yuniview-sidecars/jobs") / app / job).read_text().strip()
    last = folder / "success"
    for path in sorted(folder.glob("*.json"), key=lambda p: p.stat().st_mtime):
        row = json.loads(path.read_bytes())
        source = {"service": app, "workload": job, "instance": row["InvocationID"]}
        previous = float(last.read_text()) if last.exists() else None
        send(source, token, row["at"], "metrics", measurements(row, previous))
        lines = logs(row, unit)
        for i in range(0, len(lines), 16):
            send(source, token, row["at"], "stdout", lines[i : i + 16], i)
        if row["Result"] == "success":
            atomic(last, str(dt.datetime.fromisoformat(row["at"]).timestamp()).encode())
        atomic(folder / "sent", path.stem.encode())
        path.unlink()


if __name__ == "__main__":
    main(*sys.argv[1:])
