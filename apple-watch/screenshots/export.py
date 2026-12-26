"""export.py <xcresult> <outdir>: save test attachments under their own names and check the pixel sizes."""
import json, pathlib, re, struct, subprocess, sys, tempfile
OK = {"iphone": {(1206, 2622), (1179, 2556)},
      "watch": {(422, 514), (410, 502), (416, 496), (396, 484), (368, 448), (312, 390)}}
result, out = sys.argv[1], pathlib.Path(sys.argv[2])
out.mkdir(parents=True, exist_ok=True)
tmp = pathlib.Path(tempfile.mkdtemp())
subprocess.check_call(["xcrun", "xcresulttool", "export", "attachments", "--path", result, "--output-path", str(tmp)])
bad = False
for test in json.loads((tmp / "manifest.json").read_text()):
    for a in test["attachments"]:
        m = re.match(r"((?:DO-NOT-USE-)?(iphone|watch|step)-[a-z0-9-]+?)_\d", a["suggestedHumanReadableName"])
        if not m:
            continue
        raw = (tmp / a["exportedFileName"]).read_bytes()
        size = struct.unpack(">II", raw[16:24]) if raw[:4] == b"\x89PNG" else None
        (out / (m[1] + ".png")).write_bytes(raw)
        good = m[2] == "step" or size in OK[m[2]]
        bad |= not good
        print("SHOT", m[1], size, "ok" if good else "WRONG SIZE OR NOT PNG")
sys.exit(bad)
