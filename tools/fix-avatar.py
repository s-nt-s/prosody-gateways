from os import environ
from pathlib import Path
from io import BytesIO
import re

import requests
from PIL import Image

PROSODY = Path(__file__).parent.parent / "prosody/data/avatar"
DOMAIN = environ['XMPP_DOMAIN']

SUPPORTED_IMAGE_FORMATS = {"JPEG", "PNG", "GIF", "WEBP", "BMP", "TIFF"}


def dwn(url: str, destination: Path) -> Path:
    url = re.sub(r"=s\d+$", "", url)
    response = requests.get(url, timeout=30)
    response.raise_for_status()

    with Image.open(BytesIO(response.content)) as image:
        if image.format not in SUPPORTED_IMAGE_FORMATS:
            raise ValueError(f"Unsupported image format: {image.format}")
        image.load()
        png = BytesIO()
        image.convert("RGBA").save(png, format="PNG")

    destination.parent.mkdir(parents=True, exist_ok=True)
    output = destination.with_name(destination.name + ".png")
    temporary = output.with_name(output.name + ".tmp")
    temporary.write_bytes(png.getvalue())
    temporary.replace(output)
    return output


def get_json(url: str):
    r = requests.get(url)
    r.raise_for_status()
    js = r.json()
    if not isinstance(js, dict):
        raise ValueError("Expected a dictionary")
    return js


DATA = get_json(environ['ROSTER_FIX'])


for k, v in DATA.items():
    if not isinstance(k, str):
        continue
    if "@" not in k and not k.endswith(f".{DOMAIN}"):
        continue
    if not isinstance(v, dict):
        continue
    avatar = v.get("avatar")
    if not isinstance(avatar, dict):
        continue
    custom = avatar.get("custom")
    default = avatar.get("default")
    if isinstance(custom, str):
        dwn(custom, PROSODY / "custom" / k)
    elif isinstance(default, str):
        dwn(default, PROSODY / "default" / k)
