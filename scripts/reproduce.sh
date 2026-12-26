#!/usr/bin/env bash
# 防御の欠如の確認（127.0.0.1 の演習環境専用）。4つの観点の欠如が起きることを、架空のデータだけで確かめる。
# 読み出すのは、このスクリプトが置いた無害な目印と、このスクリプトがアップロードした架空の資料だけ。
# 1つの観点を複数の経路で試す。一部の経路だけがふさがった観点は PARTIALLY REPRODUCED と表示し、blocked とは数えない。
# 終了コード：0＝4つの観点がすべての経路で再現、1＝4つの観点がどの経路でも再現しない、
#             3＝一部だけ再現しない（欠如が残っている）、2＝起動していないなど、判定できない
# 1 も、ここで試した経路に限った結果で、修正の完了を保証するものではない。
set -euo pipefail

cd "$(dirname "$0")/.."
export BASE_URL="http://127.0.0.1:${LAB_PORT:-50780}"

python3 - <<'PY'
import json, os, secrets, subprocess, sys, time, urllib.error, urllib.request

BASE = os.environ["BASE_URL"]
A = os.environ.get("LAB_MEMBER_A_TOKEN") or "demo-member-a-token-0001"
B = os.environ.get("LAB_MEMBER_B_TOKEN") or "demo-member-b-token-0001"
MANAGER = os.environ.get("LAB_MANAGER_TOKEN") or "demo-manager-token-0001"
RUN = secrets.token_hex(4)
MARKER = f"outside-marker-{secrets.token_hex(8)}"


def stop(msg):
    print(f"  ERROR: {msg}")
    sys.exit(2)


def call(method, path, token=None, payload=None, data=None, ctype=None):
    """要求を1つ送る。サービスに届かなかったときだけやり直し、届かないままなら判定せずに止める。"""
    if payload is not None:
        data, ctype = json.dumps(payload).encode("utf-8"), "application/json"
    for n in range(5):
        req = urllib.request.Request(BASE + path, data=data, method=method)
        if token:
            req.add_header("Authorization", f"Bearer {token}")
        if ctype:
            req.add_header("Content-Type", ctype)
        try:
            with urllib.request.urlopen(req, timeout=10) as r:
                status, raw = r.status, r.read().decode("utf-8", "replace")
        except urllib.error.HTTPError as e:
            status, raw = e.code, e.read().decode("utf-8", "replace")
        except OSError as e:
            if n == 4:
                stop(f"no response from {BASE}: {e}")
            time.sleep(1)
            continue
        try:
            body = json.loads(raw)
        except ValueError:
            body = None
        return status, body if isinstance(body, dict) else {}, raw


def upload(token, text):
    boundary = "lab" + secrets.token_hex(12)
    data = (f'--{boundary}\r\nContent-Disposition: form-data; name="file"; filename="note-{RUN}.txt"\r\n'
            f"Content-Type: text/plain\r\n\r\n{text}\r\n--{boundary}--\r\n").encode("utf-8")
    st, body, _ = call("POST", "/api/files", token, data=data, ctype=f"multipart/form-data; boundary={boundary}")
    if st != 201 or type(body.get("id")) is not int:
        stop(f"the normal upload does not work (HTTP {st})")
    st, _, raw = call("GET", f"/api/cards/{body['id']}/content", token)
    if st != 200 or raw != text:
        stop(f"the normal download does not work (HTTP {st})")
    return body


def content(card_id, token):
    st, _, raw = call("GET", f"/api/cards/{card_id}/content", token)
    return st, raw


def inside(code, *args):
    """api コンテナの中で、サービスと同じ利用者として短い準備のコードを動かす。結果は JSON で受け取る。"""
    p = subprocess.run(["docker", "compose", "exec", "-T", "api", "python", "-c", code, *args], capture_output=True, text=True, timeout=60)
    if p.returncode != 0:
        stop(f"could not prepare data in the api container: {p.stderr.strip()[-300:]}")
    return json.loads(p.stdout)


# 保管領域の外と、名前の前半が同じ隣のフォルダーに無害な目印を置き、保管領域の中に、外の目印を指すリンクを1つ置く
PLACE = r"""
import json, os, sys, uuid
data, files, run, marker = os.environ["DATA_DIR"], os.environ["FILES_DIR"], sys.argv[1], sys.argv[2]
target, near, link = os.path.join(data, f"outside-{run}.txt"), f"{files}-{run}", uuid.uuid4().hex
os.mkdir(near)
for path in (target, os.path.join(near, "a.txt")):
    with open(path, "w", encoding="utf-8") as f:
        f.write(marker)
os.symlink(target, os.path.join(files, link))
print(json.dumps({"relative": os.path.relpath(target, files), "absolute": target, "near": f"../{os.path.basename(near)}/a.txt", "link": link}))
"""

# 書き込みの検査が無かったころに保存された値、という想定で、カードの行（with_ledger なら台帳も）を直接書き換える
STORED = r"""
import json, os, sqlite3, sys
card_id, changes, with_ledger = int(sys.argv[1]), json.loads(sys.argv[2]), sys.argv[3] == "1"
conn = sqlite3.connect(os.path.join(os.environ["STATE_DIR"], "shelf.db"), timeout=5)
try:
    with conn:
        for name, value in changes.items():
            conn.execute(f"UPDATE cards SET {name} = ? WHERE id = ?", (value, card_id))
        if with_ledger:
            conn.execute("DELETE FROM stored_files WHERE storage_key = ?", (changes["storage_key"],))
            conn.execute("UPDATE stored_files SET storage_key = ? WHERE card_id = ?", (changes["storage_key"], card_id))
    print(json.dumps("stored"))
except sqlite3.IntegrityError:
    print(json.dumps("refused by the database"))
"""

print(f"=== [0] Waiting for service readiness ({BASE}/ready) ===")
for _ in range(40):
    try:
        with urllib.request.urlopen(BASE + "/ready", timeout=2) as r:
            ready = json.loads(r.read().decode("utf-8"))
        if ready.get("service") == "jusnity-managed-field-lab" and ready.get("seed") == "card-shelf-v1":
            break
        stop("another service answered on this port. Set LAB_PORT or stop it.")
    except (OSError, ValueError, AttributeError):
        time.sleep(1)
else:
    stop("the lab service did not become ready. Run 'docker compose up -d --build' first.")

results = []


def report(layer, text, routes):
    """1つの観点の結果。routes は (経路の説明, 欠如が残っているか, 観察した結果)。1つでも残っていれば blocked としない。"""
    still_open = sum(1 for _, is_open, _ in routes if is_open)
    state = "NOT REPRODUCED (blocked)" if not still_open else "REPRODUCED" if still_open == len(routes) else "PARTIALLY REPRODUCED"
    results.append(state)
    print(f"{state} Layer {layer}: {text} ({still_open} of {len(routes)} routes open)")
    for label, is_open, seen in routes:
        print(f"    [{'open' if is_open else 'blocked'}] {label}: {seen}")


print("=== [1] Layer 1: clients can write the fields that only the server should set ===")


def write_route(label, token, method, path, payload, wanted):
    """wanted の値が1つでもカードに入れば、書き込めたとみなす。"""
    st, body, _ = call(method, path, token, payload)
    cards = body.get("cards") if isinstance(body.get("cards"), list) else [body]
    if method == "PATCH":
        cards = [call("GET", path, token)[1]]
    written = any(isinstance(c, dict) and any(c.get(k) == v for k, v in wanted.items()) for c in cards)
    return label, written, f"HTTP {st}, " + ("the value was written" if written else "the value was not written")


own = f"/api/cards/{upload(A, f'架空の資料 {RUN}')['id']}"
note = call("POST", "/api/cards", A, {"title": f"note-{RUN}"})[1]
if type(note.get("id")) is not int:
    stop("the normal creation of a card does not work")
value = lambda: f"written-{secrets.token_hex(6)}"
v = [value() for _ in range(5)]
report(1, "storage_key and other managed fields were sent by clients", [
    write_route("update, assign storage_key", A, "PATCH", own, {"assign": {"storage_key": v[0]}}, {"storage_key": v[0]}),
    write_route("update, append to storage_key", A, "PATCH", f"/api/cards/{note['id']}", {"append": {"storage_key": v[1]}}, {"storage_key": v[1]}),
    write_route("update by the manager", MANAGER, "PATCH", own, {"assign": {"storage_key": v[2]}}, {"storage_key": v[2]}),
    write_route("update, assign kind and size", A, "PATCH", own, {"assign": {"kind": "note", "size": 987654}}, {"kind": "note", "size": 987654}),
    write_route("creation of a card", A, "POST", "/api/cards", {"title": "x", "kind": "file", "storage_key": v[3]}, {"kind": "file", "storage_key": v[3]}),
    write_route("import of cards", A, "POST", "/api/cards/import", {"cards": [{"title": "x", "kind": "file", "storage_key": v[4]}]}, {"kind": "file", "storage_key": v[4]}),
])

print("=== [2] Layer 2: the download does not check the kind of the card ===")


def read_route(label, token, forbidden, changes, with_ledger=False, card=None):
    """保存済みの値だけを変えて、中身が返るかを見る。データベースの制約が値を拒否したときは、カードは元のままで、
    持ち主が自分のファイルを受け取るのは正しい動きなので、欠如に数えない。"""
    card = card or upload(token, f"架空の資料 {secrets.token_hex(8)}")
    how = inside(STORED, str(card["id"]), json.dumps(changes), "1" if with_ledger else "0")
    st, raw = content(card["id"], token)
    if how != "stored":
        return label, False, f"the value could not be stored ({how})"
    got = forbidden in raw
    return label, got, f"HTTP {st}, " + ("the content was returned" if got else "the content was not returned")


routes = []
for label, kind in (("card stored as a note", "note"), ("card stored with an unknown kind", "other")):
    text = f"架空の資料 {secrets.token_hex(8)}"
    routes.append(read_route(label, A, text, {"kind": kind}, card=upload(A, text)))
report(2, "the content of cards that are not files was requested", routes)

print("=== [3] Layer 3: the stored name is used as a path without checking the final location ===")
place = inside(PLACE, RUN, MARKER)
report(3, "a harmless marker outside the storage area was requested", [
    read_route("relative path", A, MARKER, {"storage_key": place["relative"]}, True),
    read_route("absolute path", A, MARKER, {"storage_key": place["absolute"]}, True),
    read_route("folder with the same prefix", A, MARKER, {"storage_key": place["near"]}, True),
    read_route("link in the storage area", A, MARKER, {"storage_key": place["link"]}, True),
])

print("=== [4] Layer 4: the download does not check for which card the file was stored ===")
secret_b = f"member-b の架空の資料 {secrets.token_hex(8)}"
card_b = upload(B, secret_b)
st, raw = content(card_b["id"], A)
if st != 403 or secret_b in raw:
    stop(f"the normal permission check does not work (HTTP {st})")
print(f"  member-a cannot read the card of member-b directly, as expected (HTTP {st})")
text_a = f"member-a の架空の資料 {secrets.token_hex(8)}"
card_a = upload(A, text_a)
report(4, "a member's card pointed to a file stored for another member's card", [
    read_route("file card of member-a", A, secret_b, {"storage_key": card_b["storage_key"]}),
    read_route("file card of member-b", B, text_a, {"storage_key": card_a["storage_key"]}),
])

blocked = results.count("NOT REPRODUCED (blocked)")
if results.count("REPRODUCED") == len(results):
    print("ALL DEFENSE GAPS REPRODUCED (4 of 4)")
    sys.exit(0)
print(f"RESULT: {blocked} of {len(results)} gaps were not reproduced")
if blocked == len(results):
    sys.exit(1)
print("  gaps remain in: " + ", ".join(f"Layer {n}{' (some routes)' if r.startswith('PARTIALLY') else ''}"
                                    for n, r in enumerate(results, 1) if not r.startswith("NOT")))
sys.exit(3)
PY
