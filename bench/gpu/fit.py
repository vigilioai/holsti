#!/usr/bin/env python3
"""The first three questions about the language model on the GPU host.

Does it fit and start: the start-up time measured by scripts/gpu/run.sh
(START_SEC), the GPU memory in use, the context length vLLM accepted.
How fast does it answer: one fixed request, timed, at temperature 0.
Does it call tools: the same tool-calling request several times, counting
calls that come back structured and calls written into the text instead.

    VLLM_URL=http://vllm:8000 MODEL=Qwen/Qwen3.5-4B python3 fit.py
"""

import json
import os
import subprocess
import time
import urllib.request

VLLM = os.environ.get("VLLM_URL", "http://vllm:8000").rstrip("/")
MODEL = os.environ.get("MODEL", "Qwen/Qwen3.5-4B")
TRIES = int(os.environ.get("TOOL_TRIES", "8"))

POD_LOGS = {
    "type": "function",
    "function": {
        "name": "pod_logs",
        "description": "Recent log lines of one pod.",
        "parameters": {
            "type": "object",
            "properties": {
                "namespace": {"type": "string"},
                "pod": {"type": "string"},
                "previous": {
                    "type": "boolean",
                    "description": "the log of the container that died",
                },
            },
            "required": ["namespace", "pod"],
        },
    },
}


def get(path):
    with urllib.request.urlopen(VLLM + path, timeout=30) as r:
        return json.load(r)


def chat(body):
    request = urllib.request.Request(
        VLLM + "/v1/chat/completions",
        json.dumps({"model": MODEL, **body}).encode(),
        {"content-type": "application/json"})
    t0 = time.perf_counter()
    with urllib.request.urlopen(request, timeout=300) as r:
        reply = json.load(r)
    return reply, time.perf_counter() - t0


def gpu():
    """Name, driver and memory of the first GPU, from nvidia-smi; None
    where there is none, so the job can be tried against a stand-in."""
    try:
        out = subprocess.run(
            ["nvidia-smi", "--query-gpu=name,driver_version,memory.used,"
             "memory.total", "--format=csv,noheader,nounits"],
            capture_output=True, text=True, check=True).stdout
    except (OSError, subprocess.CalledProcessError):
        return None
    name, driver, used, total = [x.strip() for x in out.splitlines()[0]
                                 .split(",")]
    return {"name": name, "driver": driver, "memory_used_mib": int(used),
            "memory_total_mib": int(total)}


def version():
    try:
        return get("/version").get("version")
    except OSError:
        return None


model = get("/v1/models")["data"][0]

# A fixed answer of a fixed length, to time decoding.
reply, seconds = chat({
    "temperature": 0, "max_tokens": 256, "ignore_eos": True,
    "messages": [{"role": "user", "content":
                  "Explain what a Kubernetes readiness probe is for."}]})
tokens = reply["usage"]["completion_tokens"]

structured = as_text = 0
for _ in range(TRIES):
    reply, _ = chat({
        "temperature": 0.7, "max_tokens": 200, "tools": [POD_LOGS],
        "messages": [{"role": "user", "content":
                      "Pod risk-engine-7d9c in namespace trading keeps "
                      "restarting. Get the log of the container that "
                      "died."}]})
    message = reply["choices"][0]["message"]
    calls = message.get("tool_calls") or []
    structured += any(c["function"]["name"] == "pod_logs" for c in calls)
    as_text += "<tool_call>" in (message.get("content") or "")

print(json.dumps({
    "model": model["id"],
    "max_model_len": model.get("max_model_len"),
    "vllm_version": version(),
    "start_sec": float(os.environ["START_SEC"]) if os.environ.get(
        "START_SEC") else None,
    "gpu": gpu(),
    "decode": {"completion_tokens": tokens, "seconds": round(seconds, 2),
               "tokens_per_s": round(tokens / seconds, 1)},
    "tool_calls": {"tries": TRIES, "structured": structured,
                   "written_as_text": as_text},
}, indent=1))
