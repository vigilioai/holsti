#!/usr/bin/env python3
"""Talk to slurmrestd through a Unix socket, with Python's standard library
only, so that the machine that starts the GPU jobs needs nothing installed.

scripts/gpu/slurm.sh starts slurmrestd on the GPU host for the length of a
run, as the user who logged in, listening on a Unix socket in that user's
directory, and forwards the socket to this machine over the same SSH login.
slurmrestd's rest_auth/local accepts a connection only from a process of
its own user: the forwarded connection is made by that user's SSH session,
so the SSH key is the whole of the authentication, and no port is open.

    rest.py SOCKET ping
    rest.py SOCKET submit NAME CWD SCRIPT [--gpus N] [--minutes M]
                          [--after JOBID] [--env KEY=VALUE ...]
    rest.py SOCKET wait JOBID
"""

import argparse
import http.client
import json
import re
import socket
import sys
import time


class UnixHTTP(http.client.HTTPConnection):
    def __init__(self, path, timeout=60):
        super().__init__("localhost", timeout=timeout)
        self.path = path

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(self.timeout)
        self.sock.connect(self.path)


def call(sock, method, path, body=None):
    conn = UnixHTTP(sock)
    data = json.dumps(body).encode() if body is not None else None
    conn.request(method, path, data,
                 {"content-type": "application/json", "accept": "application/json"})
    reply = conn.getresponse()
    text = reply.read().decode() or "{}"
    conn.close()
    try:
        doc = json.loads(text)
    except ValueError:
        doc = {"raw": text}
    return reply.status, doc


def problems(doc):
    """slurmrestd reports errors inside a 200 as often as outside one."""
    return [e.get("description") or e.get("error") or str(e)
            for e in doc.get("errors") or []]


def version(sock):
    """The newest data parser this slurmrestd offers, from its own
    OpenAPI document: v0.0.44 on Slurm 26.05."""
    status, doc = call(sock, "GET", "/openapi/v3")
    found = sorted({m for p in doc.get("paths", {})
                    for m in re.findall(r"^/slurm/(v\d+\.\d+\.\d+)/", p)},
                   key=lambda v: tuple(int(x) for x in v[1:].split(".")))
    if status != 200 or not found:
        sys.exit(f"slurmrestd answered {status} without a /slurm/ API")
    return found[-1]


def ping(sock, limit=60):
    end = time.time() + limit
    while True:
        try:
            v = version(sock)
            status, doc = call(sock, "GET", f"/slurm/{v}/ping/")
            if status == 200 and not problems(doc):
                meta = doc.get("meta", {})
                release = meta.get("slurm", {}).get("release") or "unknown"
                print(f"slurmrestd {release}, API {v}")
                return v
            raise RuntimeError(problems(doc) or status)
        except (OSError, RuntimeError) as e:
            if time.time() > end:
                sys.exit(f"slurmrestd did not answer: {e}")
            time.sleep(1)


def submit(sock, a):
    v = version(sock)
    job = {
        "name": a.name,
        "current_working_directory": a.cwd,
        "standard_output": f"{a.cwd}/job.log",
        "standard_error": f"{a.cwd}/job.log",
        # The whole machine: nothing else runs beside a benchmark.
        "shared": ["none"],
        "time_limit": {"set": True, "number": a.minutes},
        "environment": a.env or ["PATH=/usr/bin:/bin"],
    }
    if a.gpus:
        job["tres_per_job"] = f"gres/gpu:{a.gpus}"
    if a.after:
        job["dependency"] = f"afterany:{a.after}"
    status, doc = call(sock, "POST", f"/slurm/{v}/job/submit",
                       {"script": open(a.script).read(), "job": job})
    if status != 200 or problems(doc) or "job_id" not in doc:
        sys.exit(f"submit refused ({status}): {problems(doc) or doc}")
    print(doc["job_id"])


def wait(sock, job_id, poll=5):
    v = version(sock)
    last = None
    while True:
        status, doc = call(sock, "GET", f"/slurm/{v}/job/{job_id}")
        jobs = doc.get("jobs") or []
        if status != 200 or not jobs:
            sys.exit(f"job {job_id}: {problems(doc) or status}")
        j = jobs[0]
        state = ",".join(j.get("job_state") or ["UNKNOWN"])
        if state != last:
            print(f"job {job_id}: {state}", file=sys.stderr, flush=True)
            last = state
        if not set(j.get("job_state") or []) & {"PENDING", "RUNNING", "CONFIGURING", "COMPLETING", "SUSPENDED"}:
            code = (j.get("exit_code") or {}).get("return_code", {})
            code = code.get("number") if isinstance(code, dict) else code
            print(json.dumps({"job": job_id, "state": state, "exit": code,
                              "node": j.get("nodes"),
                              "start": (j.get("start_time") or {}).get("number"),
                              "end": (j.get("end_time") or {}).get("number")}))
            sys.exit(0 if state == "COMPLETED" else 1)
        time.sleep(poll)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("socket")
    sub = p.add_subparsers(dest="cmd", required=True)
    sub.add_parser("ping")
    s = sub.add_parser("submit")
    s.add_argument("name")
    s.add_argument("cwd")
    s.add_argument("script")
    s.add_argument("--gpus", type=int, default=0)
    s.add_argument("--minutes", type=int, default=120)
    s.add_argument("--after")
    s.add_argument("--env", nargs="*", default=[])
    w = sub.add_parser("wait")
    w.add_argument("job")
    a = p.parse_args()
    if a.cmd == "ping":
        ping(a.socket)
    elif a.cmd == "submit":
        submit(a.socket, a)
    else:
        wait(a.socket, a.job)


if __name__ == "__main__":
    main()
