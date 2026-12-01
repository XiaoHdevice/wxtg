#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Read a Telegram sticker pack through the Bot API.

Examples (set TG_BOT_TOKEN in your shell first):
  python3 tgsticker_cli.py --pack <PACK_NAME>
  python3 tgsticker_cli.py --pack <PACK_NAME> --download ./out
"""

import argparse
import hashlib
import json
import os
import re
import sys
import urllib.parse
import urllib.request

API = "https://api.telegram.org/bot{token}/{method}"


def api_call(token, method, **params):
    url = API.format(token=token, method=method)
    if params:
        url += "?" + urllib.parse.urlencode(params)
    req = urllib.request.Request(url, headers={"User-Agent": "tgsticker-cli/1.0"})
    with urllib.request.urlopen(req, timeout=60) as response:
        payload = json.load(response)
    if not payload.get("ok"):
        raise RuntimeError(payload.get("description") or "Telegram API error")
    return payload["result"]


def normalize_pack(value):
    value = (value or "").strip()
    match = re.search(r"addstickers/([^?#/\s]+)", value, re.IGNORECASE)
    if match:
        return match.group(1)
    if "/" in value or "." in value:
        raise ValueError("unsupported link format; expected t.me/addstickers/NAME or a set name")
    return value or None


def sanitize_category(value):
    value = re.sub(r'[/\\:?%*|"<>\\n\\r\\t]', "", value or "").strip()
    if len(value) > 40:
        value = value[:40]
    if not value or value == "thumbs" or value.endswith("缩略图"):
        return None
    return value


def sticker_ext(sticker, file_path):
    if sticker.get("is_animated"):
        return "tgs"
    if sticker.get("is_video"):
        return "webm"
    return os.path.splitext(file_path)[1].lstrip(".").lower() or "webp"


def human_kind(sticker):
    if sticker.get("is_animated"):
        return "animated/tgs"
    if sticker.get("is_video"):
        return "video/webm"
    return "static/webp"


def download_file(token, file_id):
    info = api_call(token, "getFile", file_id=file_id)
    path = info["file_path"]
    url = "https://api.telegram.org/file/bot{token}/{path}".format(token=token, path=path)
    req = urllib.request.Request(url, headers={"User-Agent": "tgsticker-cli/1.0"})
    with urllib.request.urlopen(req, timeout=120) as response:
        return path, response.read()


def try_webp_to_gif(data):
    try:
        from io import BytesIO
        from PIL import Image
    except Exception:
        return None
    try:
        image = Image.open(BytesIO(data))
        if getattr(image, "is_animated", False):
            frames = []
            durations = []
            for index in range(image.n_frames):
                image.seek(index)
                frames.append(image.convert("RGBA"))
                durations.append(image.info.get("duration", 100))
            out = BytesIO()
            frames[0].save(out, format="GIF", save_all=True, append_images=frames[1:],
                           duration=durations, loop=0, disposal=2)
            return out.getvalue()
    except Exception:
        return None
    return None


def make_thumb(data, max_pixel=256):
    try:
        from io import BytesIO
        from PIL import Image
    except Exception:
        return None
    try:
        image = Image.open(BytesIO(data))
        image.seek(0)
        image = image.convert("RGBA")
        image.thumbnail((max_pixel, max_pixel))
        out = BytesIO()
        image.save(out, format="JPEG", quality=85)
        return out.getvalue()
    except Exception:
        return None


def main():
    parser = argparse.ArgumentParser(description="Read/download a Telegram sticker pack")
    parser.add_argument("--pack", required=True, help="t.me/addstickers/NAME, addstickers/NAME, or NAME")
    parser.add_argument("--token", default=os.environ.get("TG_BOT_TOKEN", ""), help="Bot token (or $TG_BOT_TOKEN)")
    parser.add_argument("--download", metavar="DIR", help="download sticker files into DIR")
    parser.add_argument("--zy-compat", action="store_true", help="use ZDY local-favorites naming (md5.ext + 缩略图)")
    parser.add_argument("--json", action="store_true", help="print raw sticker-set JSON")
    parser.add_argument("--limit", type=int, default=0, help="limit number of stickers to process")
    args = parser.parse_args()

    if not args.token:
        parser.error("missing Bot token; use --token or export TG_BOT_TOKEN")

    pack = normalize_pack(args.pack)
    if not pack:
        parser.error("empty pack name")

    result = api_call(args.token, "getStickerSet", name=pack)
    stickers = result.get("stickers", [])

    if args.json:
        print(json.dumps(result, ensure_ascii=False, indent=2))

    print("name       :", result.get("name"))
    print("title      :", result.get("title"))
    print("type       :", result.get("sticker_type", "regular"))
    print("count      :", len(stickers))
    print("thumb      :", (result.get("thumbnail") or {}).get("file_id", "-"))
    print()

    print(f"{'#':>4}  {'emoji':<8} {'kind':<13} {'size':<11} file_id")
    for index, sticker in enumerate(stickers):
        emoji = sticker.get("emoji", "")
        size = "{}x{}".format(sticker.get("width", "?"), sticker.get("height", "?"))
        print(f"{index + 1:>4}  {emoji:<8} {human_kind(sticker):<13} {size:<11} {sticker.get('file_id', '')}")

    if not args.download:
        return

    os.makedirs(args.download, exist_ok=True)
    category = sanitize_category(result.get("title") or "") or sanitize_category(pack) or "TG贴纸"
    target = os.path.join(args.download, category) if args.zy_compat else args.download
    thumb_dir = os.path.join(target, category + "缩略图") if args.zy_compat else None
    os.makedirs(target, exist_ok=True)
    if thumb_dir:
        os.makedirs(thumb_dir, exist_ok=True)

    limit = args.limit if args.limit > 0 else len(stickers)
    saved = 0
    for index, sticker in enumerate(stickers[:limit]):
        file_id = sticker.get("file_id")
        if not file_id:
            continue
        try:
            file_path, data = download_file(args.token, file_id)
        except Exception as exc:
            print(f"[{index + 1}/{len(stickers)}] download failed: {exc}", file=sys.stderr)
            continue

        ext = sticker_ext(sticker, file_path)
        payload = data
        if ext == "webp":
            gif = try_webp_to_gif(data)
            if gif:
                payload, ext = gif, "gif"

        if args.zy_compat:
            name = hashlib.md5(payload).hexdigest() + "." + ext
        else:
            unique = sticker.get("file_unique_id") or str(index + 1)
            name = f"{index + 1:03d}_{unique}.{ext}"

        path = os.path.join(target, name)
        with open(path, "wb") as handle:
            handle.write(payload)
        saved += 1

        if thumb_dir:
            thumb = make_thumb(payload)
            if thumb:
                thumb_name = os.path.splitext(name)[0] + ".jpg"
                with open(os.path.join(thumb_dir, thumb_name), "wb") as handle:
                    handle.write(thumb)

        print(f"[{index + 1}/{len(stickers)}] saved {path}")

    print(f"\ndone: {saved} file(s) -> {target}")


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(130)
    except Exception as error:
        print("error:", error, file=sys.stderr)
        sys.exit(1)
