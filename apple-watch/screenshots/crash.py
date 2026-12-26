"""Print the reason and the crashing thread of an .ips report."""
import json, sys
head, body = open(sys.argv[1]).read().split("\n", 1)
r = json.loads(body)
print("CRASH", r.get("procName"), json.dumps(r.get("exception")), json.dumps(r.get("termination")), json.dumps(r.get("asi")))
images = r.get("usedImages", [])
frames = r.get("lastExceptionBacktrace") or next((t["frames"] for t in r.get("threads", []) if t.get("triggered")), [])
for f in frames[:18]:
    print("CRASH  ", images[f["imageIndex"]].get("name"), f.get("symbol"), f.get("sourceFile", ""), f.get("sourceLine", ""))
