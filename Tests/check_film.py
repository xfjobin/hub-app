"""What the mock Hub got from the test video (make_film.sh): PASS or FAIL and why, on one line."""
import json
import os
import sys

out = os.path.join(os.path.dirname(os.path.abspath(__file__)), "out")
try:
    m = json.load(open(os.path.join(out, "film-meta.json")))
except (OSError, ValueError):
    print("FAIL nothing arrived")
    raise SystemExit
said = " ".join(ln["text"] for ln in m["lines"]).lower()
pics, bad = m["pics"], []
views = {int(p["t"] // 5) for p in pics}
if not {0, 1, 2} <= views:
    bad.append(f"views {sorted(views)}")
if any(p["t"] % 5 > 4.2 and p["t"] < 15 for p in pics):
    bad.append("a blurred picture")
if not all(os.path.exists(os.path.join(out, f"film-{p['n']:02d}.jpg")) for p in pics):
    bad.append("missing picture")
if sys.argv[1] in ("talk", "noisy"):
    if m["words"] != "ready":
        bad.append("words " + m["words"])
    real = os.environ.get("GITHUB_REF_NAME", "").startswith("test/only-film")      # the real Whisper hears "breaker" in French too
    for w in ("panneau", "loose", "changer") + (("breaker de",) if real and sys.argv[1] == "talk" else ()):      # French stays French, English stays English
        if w not in said:
            bad.append("no " + w)
    for ln in m["lines"]:
        p = next((p for p in pics if p["n"] == ln["pic"]), None)
        if not p or int(p["t"] // 5) != int(min(ln["t"], 14.9) // 5):
            bad.append(f"line at {ln['t']} has picture {ln['pic']}")
elif m["words"] != "none" or m["lines"]:
    bad.append(f"made-up words: {said[:60]}")
print(("FAIL " + "; ".join(bad)) if bad else f"PASS {len(m['lines'])} lines, {len(pics)} pictures")
