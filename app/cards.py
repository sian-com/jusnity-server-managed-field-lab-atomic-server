"""資料カード：表題・メモなどと、保管ファイルの情報を1件にまとめた記録（教材用の自作コード）。"""
import json
import os
import sqlite3

DB_PATH = os.path.join(os.environ["STATE_DIR"], "shelf.db")

# 項目と型。文字列は長さの上限も決める。
FIELDS = {
    "title": str,
    "memo": str,
    "tags": list,
    "shared": bool,
    "kind": str,          # "note"（メモだけ）か "file"（保管ファイルあり）
    "file_name": str,     # 元のファイル名
    "size": int,          # 保管ファイルの大きさ
    "storage_key": str,   # 保管名。アップロードのときにサーバーが決める
    "owner": str,         # カードの持ち主
}
MAX_TEXT = 2000

SCHEMA = """
CREATE TABLE IF NOT EXISTS cards (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    owner TEXT NOT NULL,
    kind TEXT NOT NULL,
    title TEXT NOT NULL,
    memo TEXT NOT NULL,
    tags TEXT NOT NULL,
    shared INTEGER NOT NULL,
    file_name TEXT NOT NULL,
    size INTEGER NOT NULL,
    storage_key TEXT NOT NULL,
    saved_by TEXT NOT NULL
);
-- 棚卸し用の台帳：どのカードのために、どの保管名でファイルを置いたか
CREATE TABLE IF NOT EXISTS stored_files (
    storage_key TEXT PRIMARY KEY,
    card_id INTEGER NOT NULL,
    size INTEGER NOT NULL
);
"""


class CardRefused(Exception):
    """入力がカードの規則に合わない。API は 400 と理由を返す。"""


def connect() -> sqlite3.Connection:
    conn = sqlite3.connect(DB_PATH, timeout=5, isolation_level=None)
    conn.row_factory = sqlite3.Row
    return conn


def prepare() -> None:
    conn = connect()
    conn.executescript(SCHEMA)
    conn.close()


def from_row(row: sqlite3.Row) -> dict:
    card = dict(row)
    card["tags"] = json.loads(card["tags"])
    card["shared"] = bool(card["shared"])
    return card


def check_value(name: str, value) -> None:
    if name not in FIELDS:
        raise CardRefused("unknown_field")
    if type(value) is not FIELDS[name]:
        raise CardRefused("wrong_type")
    if isinstance(value, list) and (len(value) > 20 or any(type(x) is not str or not 0 < len(x) <= 40 for x in value)):
        raise CardRefused("invalid_tags")
    if isinstance(value, str) and len(value) > MAX_TEXT:
        raise CardRefused("too_long")
    try:
        "".join(value if isinstance(value, (str, list)) else "").encode("utf-8")
    except UnicodeEncodeError:
        raise CardRefused("invalid_text") from None


def apply_changes(card: dict, assign: dict | None = None, append: dict | None = None) -> None:
    """assign は値の置き換え、append は文字列の追記とタグの追加。"""
    for name, value in (assign or {}).items():
        check_value(name, value)
        card[name] = value
    for name, value in (append or {}).items():
        check_value(name, value)
        if type(value) not in (str, list):
            raise CardRefused("cannot_append")
        card[name] = card[name] + value
        check_value(name, card[name])


def write(conn: sqlite3.Connection, card: dict, saved_by: str) -> int:
    values = {**card, "tags": json.dumps(card["tags"], ensure_ascii=False), "shared": int(card["shared"]), "saved_by": saved_by}
    names = [*FIELDS, "saved_by"]
    if card.get("id") is None:
        sql = f"INSERT INTO cards ({', '.join(names)}) VALUES ({', '.join(':' + n for n in names)})"
        return conn.execute(sql, values).lastrowid
    conn.execute(f"UPDATE cards SET {', '.join(f'{n} = :{n}' for n in names)} WHERE id = :id", values)
    return card["id"]


def build(owner: str, fields: dict) -> dict:
    """まだ保存していない新しいカードを組み立てる。"""
    card = {"title": "", "memo": "", "tags": [], "shared": False, "kind": "note",
            "file_name": "", "size": 0, "storage_key": "", "owner": owner}
    apply_changes(card, fields)
    return card


def save_new(card: dict, saved_by: str) -> dict:
    """新しいカードを保存する。saved_by は、利用者の名前か "service"（取り込みとアップロードの処理が保存したとき）。"""
    conn = connect()
    try:
        card_id = write(conn, card, saved_by)
    finally:
        conn.close()
    return find(card_id)


def update(card_id: int, assign: dict, append: dict, saved_by: str) -> dict:
    conn = connect()
    try:
        conn.execute("BEGIN IMMEDIATE")
        try:
            card = from_row(conn.execute("SELECT * FROM cards WHERE id = ?", (card_id,)).fetchone())
            apply_changes(card, assign, append)
            write(conn, card, saved_by)
            conn.execute("COMMIT")
        except BaseException:
            conn.execute("ROLLBACK")
            raise
    finally:
        conn.close()
    return find(card_id)


def find(card_id: int) -> dict | None:
    conn = connect()
    try:
        row = conn.execute("SELECT * FROM cards WHERE id = ?", (card_id,)).fetchone()
    finally:
        conn.close()
    return from_row(row) if row else None


def all_cards() -> list[dict]:
    conn = connect()
    try:
        return [from_row(r) for r in conn.execute("SELECT * FROM cards ORDER BY id")]
    finally:
        conn.close()


def record_file(storage_key: str, card_id: int, size: int) -> None:
    """台帳に、保管したファイルを記録する。"""
    conn = connect()
    try:
        conn.execute("INSERT INTO stored_files (storage_key, card_id, size) VALUES (?, ?, ?)", (storage_key, card_id, size))
    finally:
        conn.close()
