import json, subprocess, sys

WM = "0x62De59c08eB5dAE4b7E6F7a8cAd3006d6965ec16"
STETH = "0xae7ab96520DE3A18E5e111B5EaAb095312D7fE84"
MC3 = "0xcA11bde05977b3631167028862bE2a173976CA11"
SEL = json.load(open("/tmp/selectors.json"))
RPCS = ["https://ethereum-rpc.publicnode.com", "https://eth.drpc.org"]

def enc_addr(a): return a[2:].lower().rjust(64, "0")
def enc_uint(n): return hex(n)[2:].rjust(64, "0")

def cast_call(to, data):
    last = None
    for rpc in RPCS:
        for attempt in range(4):
            r = subprocess.run(["cast", "call", to, "--data", data, "--rpc-url", rpc],
                               capture_output=True, text=True, timeout=120)
            if r.returncode == 0:
                return r.stdout.strip()
            last = r.stderr.strip()[:200]
    raise RuntimeError(f"cast call failed: {last}")

def aggregate3(calls):
    payload = SEL["aggregate3((address,bool,bytes)[])"] + enc_uint(32) + enc_uint(len(calls))
    blobs, offs, cur = [], [], 32 * len(calls)
    for (to, allow, data) in calls:
        db = bytes.fromhex(data[2:])
        blob = enc_addr(to) + enc_uint(1 if allow else 0) + enc_uint(96) + enc_uint(len(db)) + db.hex().ljust(((len(db) + 31) // 32) * 64, "0")
        blobs.append(blob); offs.append(cur); cur += len(blob) // 2
    for o in offs: payload += enc_uint(o)
    for b in blobs: payload += b
    raw = bytes.fromhex(cast_call(MC3, payload)[2:])
    def w(i): return int.from_bytes(raw[i*32:(i+1)*32], "big")
    arr = w(0) // 32; n = w(arr); results = []
    for i in range(n):
        item = arr + 1 + w(arr + 1 + i) // 32
        success = w(item); boff = item + w(item + 1) // 32; blen = w(boff)
        results.append((bool(success), raw[(boff + 1) * 32:(boff + 1) * 32 + blen]))
    return results

next_locked = int(cast_call(WM, SEL["nextLockedNonce(address)"] + enc_addr(STETH)), 16)
unlocked_count = int(cast_call(WM, SEL["unlockedWithdrawalsCount(address)"] + enc_addr(STETH)), 16)
wm_bal = int(cast_call(STETH, SEL["balanceOf(address)"] + enc_addr(WM)), 16)
print(f"nextLocked={next_locked} unlockedCount={unlocked_count} wmBal={wm_bal}", flush=True)

unlocked = []
BATCH = 250
for start in range(0, next_locked, BATCH):
    end = min(start + BATCH, next_locked)
    calls = [(WM, False, SEL["getRequestId(address,uint256)"] + enc_addr(STETH) + enc_uint(n)) for n in range(start, end)]
    rids = aggregate3(calls)
    calls2 = [(WM, False, SEL["withdrawalRequests(bytes32)"] + r[1].hex()) for r in rids]
    res = aggregate3(calls2)
    for i, (ok, bdata) in enumerate(res):
        if ok and len(bdata) >= 96:
            expected = int.from_bytes(bdata[32:64], "big")
            if expected > 0:
                unlocked.append({"nonce": start + i, "expected": expected})
    print(f"scanned {start}-{end}: unlocked {len(unlocked)}", flush=True)

P = sum(u["expected"] for u in unlocked)
print(f"unlocked={len(unlocked)} counter={unlocked_count} P={P} B={wm_bal} S={wm_bal-P} f*={(wm_bal-P)/wm_bal:.6f}", flush=True)
json.dump({"nonces": [u["nonce"] for u in unlocked], "payouts": [u["expected"] for u in unlocked]},
          open("data/unlocked.json", "w"))
json.dump({"nextLocked": next_locked, "unlockedCount": unlocked_count, "wmBal": wm_bal, "P": P, "unlocked": unlocked},
          open("/tmp/unlocked_full.json", "w"))
print("written data/unlocked.json", flush=True)
