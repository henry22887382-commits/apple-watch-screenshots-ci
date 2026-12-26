"""Print SHOT_WATCH: an Apple Watch simulator whose screen has an App Store size."""
import json, re, subprocess, sys
data = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devices", "available", "-j"]))["devices"]
def pick(os_name, patterns):
    found = [([int(n) for n in re.findall(r"\d+", rt)], d["name"], d["udid"])
             for rt, ds in data.items() if f"SimRuntime.{os_name}-" in rt for d in ds]
    for p in patterns:
        hits = sorted(f for f in found if re.search(p, f[1]))
        if hits:
            print(hits[-1], file=sys.stderr)
            return hits[-1][2]
    sys.exit(f"no {os_name} match in {[f[1] for f in found]}")
print("SHOT_WATCH=" + pick("watchOS", [r"Ultra 3", r"46mm", r"Ultra"]))
