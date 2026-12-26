#!/usr/bin/env python3
"""Stand-in device-ingest server for CI. Listens on 127.0.0.1 only. Not a real server.

It enforces the contract the real server was read to have at 55d4bd8 (see apple-watch/README.md):

  POST /api/v1/device-pairing/start   -> deviceCode, userCode, expiresInSeconds, pollIntervalSeconds
  POST /api/v1/device-pairing/poll    -> pending on the first poll, paired after that (stands in for staff
                                         confirming the code); unknown code -> 404
  POST /api/v1/device-ingest/chunks   -> X-Wearable-Manifest (base64url JSON) + vitals-csv-v1 body
  GET  /api/v1/device-ingest/receipts/{id}

Unbound device -> 404 device_identity_not_bound. Every request and its outcome is appended to --log (JSON lines).
"""
import argparse
import base64
import hashlib
import json
import re
import sys
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

FORBIDDEN_KEYS = {k.lower() for k in (
    "participantId", "patientId", "patientReference", "jwt", "grant", "token", "accessToken", "refreshToken",
    "authorization", "clientSecret", "password", "credential", "credentials")}
METRIC_RE = re.compile(r"^[a-z][a-z0-9_]{0,39}$")
TIME_RE = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$")
GUID_RE = re.compile(r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")
CSV_HEADER = "sample_time_utc,metric,value,aux"
MOTION_HEADER = "sensor_timestamp_ns,sample_time_utc,sensor_type,accuracy,x,y,z"
MOTION_TIME_RE = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{6}Z$")
MANIFEST_FIELDS = ("chunkId", "sessionId", "deviceIdentifiers", "contentType", "byteLength", "sha256",
                   "dataFormatVersion", "startTime", "endTime", "sampleCount", "source", "syncStatus")

lock = threading.Lock()
pairings = {}   # deviceCode -> {"identifiers": [...], "polls": int}
bound = set()   # (namespace, value)
receipts = {}   # receiptId -> receipt dict
chunks = {}     # chunkId -> receiptId
log_path = None
pending_polls = 1


def log(event):
    event["ts"] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    line = json.dumps(event, sort_keys=True, ensure_ascii=False)
    with lock:
        with open(log_path, "a", encoding="utf-8") as f:
            f.write(line + "\n")


def find_forbidden(obj, path=""):
    if isinstance(obj, dict):
        for k, v in obj.items():
            if k.lower() in FORBIDDEN_KEYS:
                return f"{path}/{k}"
            hit = find_forbidden(v, f"{path}/{k}")
            if hit:
                return hit
    elif isinstance(obj, list):
        for i, v in enumerate(obj):
            hit = find_forbidden(v, f"{path}/{i}")
            if hit:
                return hit
    return None


def validate_identifiers(items):
    if not isinstance(items, list) or not 1 <= len(items) <= 8:
        return "deviceIdentifiers must contain 1-8 items"
    for it in items:
        if not isinstance(it, dict):
            return "identifier must be an object"
        ns, val, plat, model = (it.get("namespace"), it.get("value"), it.get("platform"), it.get("model", ""))
        if not isinstance(ns, str) or not ns.strip() or len(ns) > 120:
            return "identifier namespace must be 1-120 characters"
        if not isinstance(val, str) or not val.strip() or len(val) > 256:
            return "identifier value must be 1-256 characters"
        if not isinstance(plat, str) or not plat.strip() or len(plat) > 80:
            return "identifier platform must be 1-80 characters"
        if not isinstance(model, str) or len(model) > 120:
            return "identifier model must be at most 120 characters"
    return None


def validate_csv(body):
    try:
        text = body.decode("utf-8")
    except UnicodeDecodeError:
        return "body is not UTF-8", None
    lines = text.split("\n")
    if lines and lines[-1] == "":
        lines.pop()
    if not lines or lines[0] != CSV_HEADER:
        return f"first line must be {CSV_HEADER}", None
    metrics = {}
    for n, line in enumerate(lines[1:], start=2):
        parts = line.split(",")
        if len(parts) != 4:
            return f"line {n}: expected 4 fields", None
        t, metric, value, _aux = parts
        if not TIME_RE.match(t):
            return f"line {n}: time must be yyyy-MM-ddTHH:mm:ssZ", None
        if not METRIC_RE.match(metric):
            return f"line {n}: bad metric name", None
        try:
            v = float(value)
        except ValueError:
            return f"line {n}: value is not a number", None
        if v < 0 or v != v or v in (float("inf"), float("-inf")):
            return f"line {n}: value must be >= 0", None
        if metric == "heart_rate_bpm" and not 30 <= v <= 220:
            return f"line {n}: heart_rate_bpm must be 30-220", None
        metrics[metric] = metrics.get(metric, 0) + 1
    if not metrics:
        return "body has no data rows", None
    return None, metrics


def validate_motion_csv(body):
    """Row rules of the Wear OS sensor-csv-v2 check. Stricter than the real server, which stores it unparsed."""
    lines = body.decode("utf-8", "replace").split("\n")
    if lines[-1] == "":
        lines.pop()
    if not lines or lines[0] != MOTION_HEADER:
        return f"first line must be {MOTION_HEADER}", None
    counts = {}
    for n, line in enumerate(lines[1:], start=2):
        f = line.split(",")
        try:
            ok = (len(f) == 7 and int(f[0]) >= 0 and MOTION_TIME_RE.match(f[1])
                  and f[2] in ("accelerometer", "gyroscope") and int(f[3]) >= -1
                  and all(abs(float(v)) < 1e6 for v in f[4:]))
        except ValueError:
            ok = False
        if not ok:
            return f"line {n}: bad motion row", None
        counts[f[2]] = counts.get(f[2], 0) + 1
    return (None, counts) if counts else ("body has no data rows", None)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "standin-ingest"

    def log_message(self, fmt, *args):  # silence default stderr logging
        pass

    def reply(self, status, obj, event):
        data = json.dumps(obj).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
        event.update({"method": self.command, "path": self.path, "status": status})
        log(event)

    def body_bytes(self):
        n = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(n) if n else b""

    def error(self, status, code, message, event=None):
        event = dict(event or {})
        event["error"] = code
        self.reply(status, {"error": code, "message": message}, event)

    def json_body(self):
        try:
            obj = json.loads(self.body_bytes().decode("utf-8"))
            return obj if isinstance(obj, dict) else None
        except (ValueError, UnicodeDecodeError):
            return None

    def do_GET(self):
        if self.path == "/health":
            return self.reply(200, {"ok": True}, {"kind": "health"})
        prefix = "/api/v1/device-ingest/receipts/"
        if self.path.startswith(prefix):
            rid = self.path[len(prefix):]
            r = receipts.get(rid)
            if r is None:
                return self.error(404, "receipt_not_found", "unknown receipt", {"kind": "receipt-get", "receiptId": rid})
            return self.reply(200, r, {"kind": "receipt-get", "receiptId": rid, "chunkId": r["chunkId"]})
        self.error(404, "not_found", "no such path", {"kind": "unknown"})

    def do_POST(self):
        if self.path == "/api/v1/device-pairing/start":
            return self.pairing_start()
        if self.path == "/api/v1/device-pairing/poll":
            return self.pairing_poll()
        if self.path == "/api/v1/device-ingest/chunks":
            return self.post_chunk()
        self.body_bytes()
        self.error(404, "not_found", "no such path", {"kind": "unknown"})

    def pairing_start(self):
        body = self.json_body()
        if body is None:
            return self.error(400, "invalid_request", "body must be a JSON object", {"kind": "pairing-start"})
        hit = find_forbidden(body)
        if hit:
            return self.error(400, "forbidden_field", f"forbidden field {hit}", {"kind": "pairing-start"})
        err = validate_identifiers(body.get("identifiers"))
        if err:
            return self.error(400, "invalid_request", err, {"kind": "pairing-start"})
        code = uuid.uuid4().hex
        user = uuid.uuid4().hex[:8].upper()
        with lock:
            pairings[code] = {"identifiers": body["identifiers"], "polls": 0}
        self.reply(200, {"deviceCode": code, "userCode": user, "expiresInSeconds": 600, "pollIntervalSeconds": 1},
                   {"kind": "pairing-start", "device": [i["value"] for i in body["identifiers"]], "userCode": user})

    def pairing_poll(self):
        body = self.json_body()
        code = (body or {}).get("deviceCode")
        with lock:
            p = pairings.get(code) if isinstance(code, str) else None
            if p is not None:
                p["polls"] += 1
                paired = p["polls"] > pending_polls   # then "staff confirmed"
                if paired:
                    for i in p["identifiers"]:
                        bound.add((i["namespace"], i["value"]))
        if p is None:
            return self.error(404, "pairing_not_found", "unknown or expired device code", {"kind": "pairing-poll"})
        self.reply(200, {"status": "paired" if paired else "pending"},
                   {"kind": "pairing-poll", "polls": p["polls"], "result": "paired" if paired else "pending"})

    def post_chunk(self):
        body = self.body_bytes()
        ev = {"kind": "chunk-post", "bodyBytes": len(body)}
        if (self.headers.get("Content-Type") or "").split(";")[0].strip() != "application/octet-stream":
            return self.error(415, "unsupported_content_type", "Content-Type must be application/octet-stream", ev)
        header = self.headers.get("X-Wearable-Manifest")
        if not header:
            return self.error(400, "invalid_manifest", "X-Wearable-Manifest header is required", ev)
        try:
            manifest = json.loads(base64.urlsafe_b64decode(header + "=" * (-len(header) % 4)).decode("utf-8"))
            if not isinstance(manifest, dict):
                raise ValueError("not an object")
        except (ValueError, UnicodeDecodeError):
            return self.error(400, "invalid_manifest", "manifest is not base64url JSON", ev)
        hit = find_forbidden(manifest)
        if hit:
            return self.error(400, "forbidden_field", f"forbidden field {hit}", ev)
        missing = [k for k in MANIFEST_FIELDS if k not in manifest]
        if missing:
            return self.error(400, "invalid_manifest", f"missing {missing}", ev)
        err = validate_identifiers(manifest["deviceIdentifiers"])
        if err:
            return self.error(400, "invalid_manifest", err, ev)
        validators = {"vitals-csv-v1": validate_csv, "sensor-csv-v2": validate_motion_csv}
        if manifest["dataFormatVersion"] not in validators:
            return self.error(400, "unsupported_data_format", "unknown dataFormatVersion", ev)
        if not GUID_RE.match(str(manifest["chunkId"])) or not GUID_RE.match(str(manifest["sessionId"])):
            return self.error(400, "invalid_manifest", "chunkId and sessionId must be GUIDs", ev)
        sha = hashlib.sha256(body).hexdigest()
        if manifest["byteLength"] != len(body) or str(manifest["sha256"]).lower() != sha:
            return self.error(400, "chunk_mismatch", "byteLength/sha256 do not match the body", ev)
        csv_err, metrics = validators[manifest["dataFormatVersion"]](body)
        if csv_err:
            return self.error(400, "invalid_csv", csv_err, ev)
        if manifest["sampleCount"] != sum(metrics.values()):
            return self.error(400, "invalid_manifest", "sampleCount does not match the CSV row count", ev)
        ev.update({"chunkId": manifest["chunkId"], "sessionId": manifest["sessionId"],
                   "device": [i["value"] for i in manifest["deviceIdentifiers"]],
                   "sha256": sha, "metrics": metrics, "sampleCount": manifest["sampleCount"],
                   "csv": body.decode("utf-8")})
        with lock:
            is_bound = any((i["namespace"], i["value"]) in bound for i in manifest["deviceIdentifiers"])
        if not is_bound:
            return self.error(404, "device_identity_not_bound", "no active binding for this device identity", ev)
        with lock:
            rid = chunks.get(manifest["chunkId"])
            if rid is not None and receipts[rid]["sha256"] != sha:
                conflict = True
            else:
                conflict = False
                if rid is None:
                    rid = uuid.uuid4().hex
                    receipts[rid] = {"receiptId": rid, "chunkId": manifest["chunkId"], "status": "stored",
                                     "byteLength": len(body), "sha256": sha}
                    chunks[manifest["chunkId"]] = rid
        if conflict:
            return self.error(409, "chunk_conflict", "chunkId already stored with different content", ev)
        ev["receiptId"] = rid
        self.reply(200, receipts[rid], ev)


def main():
    global log_path, pending_polls
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=8765)
    ap.add_argument("--log", required=True)
    ap.add_argument("--pending-polls", type=int, default=1, help="polls answered pending before paired")
    args = ap.parse_args()
    log_path = args.log
    pending_polls = args.pending_polls
    open(log_path, "w").close()
    server = ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    log({"kind": "server-start", "port": args.port})
    print(f"stand-in ingest server on 127.0.0.1:{args.port}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    sys.exit(0)


if __name__ == "__main__":
    main()
