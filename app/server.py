"""架空の「資料カード台帳」。テキストのファイルを預かり、表題やメモを付けて共有する（127.0.0.1 の演習環境専用）。"""
import hmac
import os
import socket
from urllib.parse import quote

from flask import Flask, Response, jsonify, request
from werkzeug.exceptions import HTTPException

import cards
import storage


def required_env(name: str) -> str:
    value = os.environ.get(name, "")
    if not value:
        raise SystemExit(f"environment variable {name} is required")
    return value


TOKENS = {
    "member-a": required_env("MEMBER_A_TOKEN"),
    "member-b": required_env("MEMBER_B_TOKEN"),
    "manager": required_env("MANAGER_TOKEN"),
}
DEMO_SECRET = os.path.join(required_env("DATA_DIR"), "demo_secret.txt")
DEMO_SECRET_TEXT = "LAB-DEMO-MARKER 保管領域の外に置いた架空の目印です。本物の秘密ではありません。\n"

app = Flask(__name__)
app.config["MAX_CONTENT_LENGTH"] = 64 * 1024
app.json.ensure_ascii = False


class ApiError(Exception):
    def __init__(self, status: int, code: str):
        self.status, self.code = status, code


def prepare() -> None:
    os.makedirs(storage.FILES_DIR, exist_ok=True)
    os.makedirs(os.path.dirname(cards.DB_PATH), exist_ok=True)
    cards.prepare()
    with open(DEMO_SECRET, "w", encoding="utf-8") as f:
        f.write(DEMO_SECRET_TEXT)


def current_user() -> str:
    scheme, _, token = request.headers.get("Authorization", "").partition(" ")
    if scheme.lower() == "bearer" and token:
        for user, expected in TOKENS.items():
            if hmac.compare_digest(token.encode("utf-8"), expected.encode("utf-8")):
                return user
    raise ApiError(401, "authentication_required")


def json_object() -> dict:
    body = request.get_json(silent=True)
    if not isinstance(body, dict):
        raise ApiError(400, "json_object_required")
    return body


def readable(user: str, card: dict) -> bool:
    return user == "manager" or card["owner"] == user or card["shared"]


def find_card(card_id: int) -> dict:
    card = cards.find(card_id)
    if card is None:
        raise ApiError(404, "unknown_card")
    return card


@app.get("/ready")
def ready():
    return jsonify(service="jusnity-managed-field-lab", component="api", seed="card-shelf-v1", instance=socket.gethostname())


@app.get("/api/cards")
def list_cards():
    user = current_user()
    return jsonify(cards=[c for c in cards.all_cards() if readable(user, c)])


@app.post("/api/cards")
def create_card():
    user = current_user()
    return jsonify(cards.save_new(cards.build(user, json_object()), saved_by=user)), 201


@app.post("/api/cards/import")
def import_cards():
    """ほかの台帳から書き出した一覧を取り込む。カードの保存は、取り込みの処理が行う。"""
    user = current_user()
    items = json_object().get("cards")
    if not isinstance(items, list) or not 0 < len(items) <= 50 or any(not isinstance(x, dict) for x in items):
        raise ApiError(400, "cards_required")
    built = [cards.build(user, item) for item in items]
    return jsonify(cards=[cards.save_new(card, saved_by="service") for card in built]), 201


@app.get("/api/cards/<int:card_id>")
def show_card(card_id):
    user = current_user()
    card = find_card(card_id)
    if not readable(user, card):
        raise ApiError(403, "permission_denied")
    return jsonify(card)


@app.patch("/api/cards/<int:card_id>")
def update_card(card_id):
    user = current_user()
    card = find_card(card_id)
    if user != "manager" and card["owner"] != user:
        raise ApiError(403, "permission_denied")
    body = json_object()
    assign, append = body.get("assign", {}), body.get("append", {})
    if set(body) - {"assign", "append"} or not isinstance(assign, dict) or not isinstance(append, dict) or not (assign or append):
        raise ApiError(400, "assign_or_append_required")
    return jsonify(cards.update(card_id, assign, append, saved_by=user))


@app.post("/api/files")
def upload():
    """ファイルを預かり、保管名を付けたカードを作る。"""
    user = current_user()
    sent = request.files.get("file")
    if sent is None or not sent.filename:
        raise ApiError(400, "file_required")
    data = sent.read()
    try:
        data.decode("utf-8")
    except UnicodeDecodeError:
        raise ApiError(400, "text_only") from None
    card = cards.build(user, {
        "title": request.form.get("title") or sent.filename,
        "memo": request.form.get("memo") or "",
        "kind": "file",
        "file_name": sent.filename,
        "size": len(data),
    })
    card["storage_key"] = storage.store_new(data)
    card = cards.save_new(card, saved_by="service")
    cards.record_file(card["storage_key"], card["id"], len(data))
    return jsonify(card), 201


@app.get("/api/cards/<int:card_id>/content")
def card_content(card_id):
    """カードの保管ファイルの中身を返す。"""
    user = current_user()
    card = find_card(card_id)
    if not readable(user, card):
        raise ApiError(403, "permission_denied")
    data = storage.read_stored(card["storage_key"])
    return Response(data, content_type="text/plain; charset=utf-8", headers={
        "Content-Disposition": f"attachment; filename*=UTF-8''{quote(card['file_name'] or 'file.txt', safe='')}",
        "X-Content-Type-Options": "nosniff",
    })


@app.errorhandler(ApiError)
def on_api_error(e):
    return jsonify(error=e.code), e.status


@app.errorhandler(cards.CardRefused)
def on_refused(e):
    return jsonify(error=str(e)), 400


@app.errorhandler(storage.StoredFileMissing)
def on_missing(e):
    return jsonify(error="file_not_available"), 404


@app.errorhandler(HTTPException)
def on_http_error(e):
    return jsonify(error=e.name.lower().replace(" ", "_")), e.code


@app.errorhandler(Exception)
def on_unexpected(e):
    app.logger.error("unexpected error: %s", type(e).__name__)
    return jsonify(error="internal_error"), 500


@app.after_request
def add_instance(response):
    response.headers["X-Lab-Instance"] = socket.gethostname()
    return response


prepare()
