# /// script
# requires-python = ">=3.11,<3.14"
# dependencies = ["mlx-vlm==0.8.5"]
# ///
"""Runs the small local decision model (LiquidAI d1-2B, 1.35 GB) and answers questions over stdin/stdout, one JSON object per line.

  {"id": 1, "op": "yesno", "state": "...", "question": "..."}   ->  {"id": 1, "p": 0.97}
  {"id": 2, "op": "locate", "image": "/path.png", "what": "..."} ->  {"id": 2, "box": [left, top, right, bottom] or null}

Run with --download to fetch the model; otherwise it works offline and never touches the network.
"""
import json
import os
import sys

MODEL, REVISION = "LiquidAI/d1-2B-MLX-4bit", "afeb4a3141bf4040cbc312d0ccc14eac719024c5"

if "--download" not in sys.argv:
    os.environ["HF_HUB_OFFLINE"] = "1"

from huggingface_hub import snapshot_download  # noqa: E402

skip = ["*.py"]  # Weights and configuration only; never code from the model repository.
try:
    path = snapshot_download(MODEL, revision=REVISION, ignore_patterns=skip)
except Exception as e:
    sys.exit(f"model not downloaded: {type(e).__name__}")
if "--download" in sys.argv:
    print(path)
    sys.exit(0)

out = os.fdopen(os.dup(1), "w", buffering=1)
os.dup2(2, 1)  # Libraries that print must not corrupt the protocol.

from mlx_vlm import load  # noqa: E402
from PIL import Image  # noqa: E402

model, _ = load(path)


def yesno(state, question):
    r = model.system_one(state, {"q": {"type": "noul", "instructions": question}})
    return {"p": float(r["answers"]["q"]["noul"])}


def locate(image, what):
    with Image.open(image) as im:
        r = model.system_one(None, {"q": {"type": "box", "instructions": what}}, media=[im.convert("RGB")])
    b = r["answers"]["q"].get("box")
    return {"box": [b["left"], b["top"], b["right"], b["bottom"]] if b else None}


yesno("ready", "Is this ready?")  # The first call compiles; do it before anyone is waiting.
out.write('{"ready": true}\n')
for line in sys.stdin:
    q = json.loads(line)
    try:
        a = yesno(q["state"], q["question"]) if q["op"] == "yesno" else locate(q["image"], q["what"])
    except Exception as e:
        a = {"error": f"{type(e).__name__}: {e}"[:200]}
    out.write(json.dumps({"id": q["id"], **a}) + "\n")
