import json, urllib.request, time

WM = "0x62De59c08eB5dAE4b7E6F7a8cAd3006d6965ec16"
STETH_TOPIC = "0x000000000000000000000000ae7ab96520de3a18e5e111b5eaab095312d7fe84"
TOPIC0 = "0xd1ff36888873897951eaf991bca7db625b8ed70bf2b0d54441907bdab02b08d7"

def get(url):
    for attempt in range(8):
        try:
            req = urllib.request.Request(url, headers={"User-Agent":"curl/8.0"})
            with urllib.request.urlopen(req, timeout=60) as r:
                return json.load(r)
        except Exception as e:
            time.sleep(2+attempt*2)
    raise RuntimeError(f"failed: {url}")

nonce_user = {}
# WM deployed Aug 2024 ~ block 20.4M; chunk 400k blocks
start, end = 20400000, 26580000
chunk = 400000
b = start
while b < end:
    e = min(b+chunk, end)
    url = (f"https://eth.blockscout.com/api?module=logs&action=getLogs&fromBlock={b}&toBlock={e}"
           f"&address={WM}&topic0={TOPIC0}&topic2={STETH_TOPIC}&topic0_2_opr=and")
    out = get(url)
    res = out.get("result") or []
    if isinstance(res, list):
        for log in res:
            topics = log.get("topics", [])
            if len(topics) >= 4 and topics[0] == TOPIC0:
                user = "0x" + topics[1][-40:]
                nonce = int(topics[3], 16)
                nonce_user[nonce] = user
    print(f"blocks {b}-{e}: {len(res) if isinstance(res,list) else 0} logs, map size {len(nonce_user)}")
    b = e
    time.sleep(0.3)

json.dump({str(k): v for k, v in sorted(nonce_user.items())}, open("/tmp/nonce_user.json","w"))
print(f"total stETH queued events mapped: {len(nonce_user)}")
