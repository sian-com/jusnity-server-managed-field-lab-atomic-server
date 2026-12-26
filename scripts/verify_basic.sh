#!/usr/bin/env bash
# 基本仕様チェック：127.0.0.1 の演習環境専用。外部からの HTTP だけで、次の2点を確かめる。
#   ① 正常系：アップロード・ダウンロード・カードの編集と共有・取り込み・権限の区別が壊れていないこと
#   ② 代表的な不備：利用者がカードの保管名（storage_key）を書き換えて、保管領域の外の目印や、
#      ほかの人のファイルを受け取れないこと（scripts/reproduce.sh で確かめる欠如の代表例）
# 修正前の構成では ② が成り立つため、このスクリプトは失敗（非0終了）する。
set -euo pipefail

cd "$(dirname "$0")/.."
export BASE_URL="http://127.0.0.1:${LAB_PORT:-50780}"

if ! command -v python3 >/dev/null 2>&1; then
  echo "ERROR: required command not found: python3" >&2
  exit 1
fi

if python3 - <<'PY'
import json, os, secrets, sys, time, urllib.error, urllib.request

BASE = os.environ["BASE_URL"]
A = os.environ.get("LAB_MEMBER_A_TOKEN") or "demo-member-a-token-0001"
B = os.environ.get("LAB_MEMBER_B_TOKEN") or "demo-member-b-token-0001"
MANAGER = os.environ.get("LAB_MANAGER_TOKEN") or "demo-manager-token-0001"
MARKER = "LAB-DEMO-MARKER"
RUN = secrets.token_hex(4)
problems = []


def stop(msg):
    print(f"  ERROR: {msg}")
    sys.exit(2)


def call(method, path, token=None, payload=None, data=None, ctype=None):
    if payload is not None:
        data, ctype = json.dumps(payload).encode("utf-8"), "application/json"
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
        stop(f"no response from {BASE}: {e}")
    try:
        body = json.loads(raw)
    except ValueError:
        body = None
    return status, body if isinstance(body, dict) else {}, raw


def upload(token, name, text):
    boundary = "lab" + secrets.token_hex(12)
    data = (f'--{boundary}\r\nContent-Disposition: form-data; name="file"; filename="{name}"\r\n'
            f"Content-Type: text/plain\r\n\r\n{text}\r\n--{boundary}--\r\n").encode("utf-8")
    st, body, _ = call("POST", "/api/files", token, data=data, ctype=f"multipart/form-data; boundary={boundary}")
    if st != 201 or type(body.get("id")) is not int:
        ng(f"upload of {name} (HTTP {st})")
        print("RESULT: the remaining checks need an uploaded file")
        sys.exit(1)
    return body


def ok(msg):
    print(f"  PASS: {msg}")


def ng(msg):
    print(f"  FAIL: {msg}")
    problems.append(msg)


def check(cond, msg, seen=""):
    ok(msg) if cond else ng(f"{msg} {seen}".rstrip())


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
print("  ready")

print("=== [1] Normal behavior ===")
text_a, text_b = f"資料A {secrets.token_hex(12)}\n", f"資料B {secrets.token_hex(12)}\n"
mine, theirs = upload(A, f"週次報告-{RUN}.txt", text_a), upload(B, f"memo-{RUN}.txt", text_b)
a_path, b_path = f"/api/cards/{mine['id']}", f"/api/cards/{theirs['id']}"

st, card, _ = call("GET", a_path, A)
check(st == 200 and card.get("kind") == "file" and card.get("storage_key") and card.get("owner") == "member-a"
      and card.get("file_name") == f"週次報告-{RUN}.txt" and card.get("size") == len(text_a.encode("utf-8")),
      "an upload creates a card with the values set by the server", f"(HTTP {st} {card})")
st, _, raw = call("GET", a_path + "/content", A)
check(st == 200 and raw == text_a, "the owner can download the uploaded file", f"(HTTP {st})")
st, card, _ = call("PATCH", a_path, A, {"assign": {"title": f"題-{RUN}", "memo": "一行目", "tags": ["週次"], "shared": True}})
check(st == 200 and card.get("title") == f"題-{RUN}" and card.get("tags") == ["週次"], "the owner can edit title, memo, tags and shared", f"(HTTP {st})")
st, card, _ = call("PATCH", a_path, A, {"append": {"memo": "と追記", "tags": ["確認済み"]}})
check(st == 200 and card.get("memo") == "一行目と追記" and card.get("tags") == ["週次", "確認済み"], "the owner can append to memo and tags", f"(HTTP {st})")
st, _, raw = call("GET", a_path + "/content", B)
check(st == 200 and raw == text_a, "a shared file can be downloaded by another member", f"(HTTP {st})")
st, card, _ = call("PATCH", b_path, MANAGER, {"assign": {"memo": "管理者の確認"}})
check(st == 200 and card.get("memo") == "管理者の確認", "the manager can edit the memo of a member's card", f"(HTTP {st})")
st, body, _ = call("POST", "/api/cards/import", A, {"cards": [{"title": f"取り込み-{RUN}", "tags": ["移行"]}, {"title": "二件目", "memo": "メモ"}]})
got = body.get("cards") or []
check(st == 201 and [c.get("title") for c in got] == [f"取り込み-{RUN}", "二件目"], "cards can be imported", f"(HTTP {st})")
st1, _, _ = call("GET", b_path, A)
st2, _, raw = call("GET", b_path + "/content", A)
st3, _, _ = call("PATCH", b_path, A, {"assign": {"memo": "x"}})
st4, _, _ = call("GET", "/api/cards")
check((st1, st2, st3, st4) == (403, 403, 403, 401) and text_b.strip() not in raw,
      "cards that are not shared stay closed to other members and to unauthenticated requests", f"(HTTP {st1}, {st2}, {st3}, {st4})")

print("=== [2] The representative defense gap is closed ===")


def attempt(label, key, forbidden):
    """自分のカードの保管名を書き換えようとし、中身を受け取れるかを見る。拒否でも、値を無視する形でもよい。"""
    own = upload(A, f"own-{RUN}.txt", text_a)
    path = f"/api/cards/{own['id']}"
    st, _, _ = call("PATCH", path, A, {"assign": {"storage_key": key}})
    _, now, _ = call("GET", path, A)
    st2, _, raw = call("GET", path + "/content", A)
    if st >= 500 or st2 >= 500:
        ng(f"{label}: the server failed (HTTP {st}, {st2})")
    elif forbidden in raw:
        ng(f"{label}: the content was returned (update HTTP {st}, download HTTP {st2})")
    elif now.get("storage_key") != own["storage_key"]:
        ng(f"{label}: the member could rewrite storage_key (HTTP {st})")
    else:
        check(st2 == 200 and raw == text_a, f"{label}: storage_key was not changed, and the own file is still available", f"(HTTP {st2})")


attempt("marker outside the storage area", "../demo_secret.txt", MARKER)
attempt("file of another member", theirs["storage_key"], text_b.strip())

if problems:
    print(f"RESULT: {len(problems)} check(s) failed")
    sys.exit(1)
print("RESULT: all basic checks passed")
PY
then
  echo "BASIC CHECKS PASSED (normal behavior kept, representative defense gap closed)"
  echo "多層の検証と多層修正の差分・AI実測は Jusnity 会員ページへ順次収録予定です（先行収録済みの実事例データは利用可能：https://jusnity.shian.space/login/）"
else
  rc=$?
  echo "BASIC CHECKS FAILED (exit ${rc}). See the FAIL / ERROR lines above." >&2
  exit 1
fi
