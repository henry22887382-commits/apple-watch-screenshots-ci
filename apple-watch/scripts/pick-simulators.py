#!/usr/bin/env python3
"""Print IOS_SIM=<udid> and WATCH_SIM=<udid> for the newest available iPhone and Apple Watch simulators."""
import json
import re
import subprocess
import sys

data = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devices", "available", "-j"]))


def version(runtime):
    m = re.search(r"(iOS|watchOS)-(\d+)-(\d+)", runtime)
    return (int(m.group(2)), int(m.group(3))) if m else (0, 0)


def pick(os_name, name_prefix):
    best = None
    for runtime, devices in data["devices"].items():
        if f"SimRuntime.{os_name}-" not in runtime:
            continue
        for d in devices:
            if d.get("isAvailable") and d["name"].startswith(name_prefix):
                key = (version(runtime), d["name"])
                if best is None or key > best[0]:
                    best = (key, d["udid"], d["name"], runtime)
    if best is None:
        sys.exit(f"no available {os_name} simulator named {name_prefix}*")
    print(f"picked {os_name}: {best[2]} ({best[3]})", file=sys.stderr)
    return best[1]


print(f"IOS_SIM={pick('iOS', 'iPhone')}")
print(f"WATCH_SIM={pick('watchOS', 'Apple Watch')}")
