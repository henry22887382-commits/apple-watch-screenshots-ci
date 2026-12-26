#!/usr/bin/env python3
"""Fail unless the simulator app's upload reached the stand-in server and its receipt came back.

Reads the stand-in server's JSON-lines log and the result file the app wrote (CISelfTest.swift).
"""
import argparse
import json
import sys

failures = []


def check(cond, message):
    print(("ok   " if cond else "FAIL ") + message)
    if not cond:
        failures.append(message)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--log", required=True)
    ap.add_argument("--result", required=True)
    args = ap.parse_args()

    events = [json.loads(line) for line in open(args.log, encoding="utf-8") if line.strip()]
    print("---- stand-in server log (CSV bodies omitted) ----")
    for e in events:
        print(json.dumps({k: v for k, v in e.items() if k != "csv"}, sort_keys=True))
    print("---- checks ----")
    try:
        app = json.load(open(args.result, encoding="utf-8"))
    except (OSError, ValueError) as e:
        print(f"FAIL cannot read app result {args.result}: {e}")
        return 1

    check(app.get("error") is None, f"app self-test reported no error ({app.get('error')})")
    check(app.get("finished") is True, "app self-test finished")

    # Positive: a chunk from the paired device with a steps_today row was accepted and a receipt exists.
    accepted = [e for e in events if e.get("kind") == "chunk-post" and e.get("status") == 200]
    steps = [e for e in accepted if "steps_today" in (e.get("metrics") or {})]
    check(len(steps) == 1, f"stand-in log has exactly one accepted chunk containing steps_today (found {len(steps)})")
    if steps:
        chunk = steps[0]
        csv = chunk.get("csv", "")
        check(csv.startswith("sample_time_utc,metric,value,aux\n"), "logged body has the vitals-csv-v1 header")
        check(any(line.split(",")[1:2] == ["steps_today"] for line in csv.split("\n")[1:]),
              "logged body has a steps_today row")
        pos = app.get("positive", {})
        check(pos.get("queueStatus") == "stored", f"app queue entry is stored ({pos.get('queueStatus')})")
        check(pos.get("receiptId") == chunk.get("receiptId"),
              "receipt id in the app equals the receipt id the stand-in issued")
        check(pos.get("chunkId") == chunk.get("chunkId"), "chunk id in the app equals the logged chunk id")
        gets = [e for e in events if e.get("kind") == "receipt-get" and e.get("receiptId") == chunk.get("receiptId")
                and e.get("status") == 200]
        check(len(gets) >= 1, "stand-in log shows GET /receipts/{id} returned 200 for that receipt")
        check(pos.get("getReceiptStatus") == "stored", f"app read the receipt back as stored ({pos.get('getReceiptStatus')})")
        print(f"received: chunk {chunk.get('chunkId')} receipt {chunk.get('receiptId')} metrics {chunk.get('metrics')} "
              f"sha256 {chunk.get('sha256')}")

    # Motion: one sensor-csv-v2 chunk went through the watch file format, the phone inbox and the queue.
    moved = [e for e in accepted if "gyroscope" in (e.get("metrics") or {})]
    check(len(moved) == 1 and moved[0]["metrics"] == {"accelerometer": 100, "gyroscope": 100},
          f"stand-in accepted one motion chunk with 100 rows per sensor (found {len(moved)})")
    motion = app.get("motion", {})
    check(motion.get("queueStatus") == "stored", f"app motion entry is stored ({motion.get('queueStatus')})")
    if moved:
        check(motion.get("receiptId") == moved[0].get("receiptId"), "motion receipt id matches the stand-in")

    # Negative: an unbound device got 404 device_identity_not_bound and nothing was stored for it.
    nf = [e for e in events if e.get("kind") == "chunk-post" and e.get("status") == 404]
    check(len(nf) == 1, f"stand-in log has exactly one 404 chunk post (found {len(nf)})")
    check(all(e.get("error") == "device_identity_not_bound" for e in nf), "the 404 is device_identity_not_bound")
    neg = app.get("negative", {})
    check(neg.get("summary") == "pausedUnpaired", f"app runner paused as unpaired ({neg.get('summary')})")
    check(neg.get("pairedAfter") is False, "app cleared its paired flag after the 404")
    check(neg.get("queueStatus") == "queued", f"app kept the rejected chunk queued ({neg.get('queueStatus')})")
    if nf and steps:
        check(nf[0].get("device") != steps[0].get("device"), "the 404 came from a different device than the stored chunk")

    # Nothing but the expected chunk posts, and no contract rejections.
    rejected = [e for e in events if e.get("status") in (400, 409, 415)]
    check(not rejected, f"stand-in rejected no request for contract violations ({len(rejected)})")

    print("PASS" if not failures else f"{len(failures)} check(s) failed")
    return 0 if not failures else 1


if __name__ == "__main__":
    sys.exit(main())
