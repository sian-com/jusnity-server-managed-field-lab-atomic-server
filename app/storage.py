"""保管領域：アップロードされたファイルを、サーバーが決めた保管名で読み書きする（教材用の自作コード）。"""
import os
import uuid

FILES_DIR = os.environ["FILES_DIR"]


class StoredFileMissing(Exception):
    """保管ファイルを返せない。API は 404 を返す。"""


def store_new(data: bytes) -> str:
    """新しい保管名（32桁の16進数）を決めて書き込み、その名前を返す。"""
    storage_key = uuid.uuid4().hex
    with open(os.path.join(FILES_DIR, storage_key), "xb") as f:
        f.write(data)
    return storage_key


def read_stored(storage_key: str) -> bytes:
    """保管名のファイルの中身を返す。無ければ StoredFileMissing。"""
    path = os.path.join(FILES_DIR, storage_key)
    try:
        with open(path, "rb") as f:
            return f.read()
    except (OSError, ValueError):
        raise StoredFileMissing(storage_key) from None
