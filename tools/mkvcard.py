import json
import hashlib
import re
import unicodedata
from pathlib import Path
from typing import NamedTuple, Optional
import vobject

OUT = "/tmp/v"
Path(OUT).mkdir(parents=True, exist_ok=True)


class User(NamedTuple):
    name: str
    xmpp: str
    groups: tuple[str, ...]
    phone: Optional[str] = None
    avatar: Optional[str] = None


ROSTER = Path(__file__).parent.parent / "prosody/data/roster-names.json"
AVATAR_DIR = Path(__file__).parent / "avatar"


def read_json(path: str | Path):
    with open(path, "r", encoding="utf-8") as f:
        data = json.load(f)
        if not isinstance(data, dict):
            raise ValueError(f"{path} is {type(data)}")
        return data


def find_avatar(k: str):
    for ext in ("png", "jpg", "jpeg", "gif", "webp", "bmp", "tiff"):
        f = AVATAR_DIR / f"{k}.{ext}"
        if f.is_file():
            return str(f)


def find_phone(k: str):
    a, z = k.split("@")
    if z.startswith("whatsapp"):
        return a


users: set[User] = set()
for k, v in read_json(ROSTER).items():
    if not isinstance(v, dict):
        continue
    name = v.get("name")
    if not isinstance(name, str) or not name.strip():
        continue
    raw_groups = v.get("groups", ())
    if isinstance(raw_groups, str):
        raw_groups = (raw_groups,)
    groups = tuple(
        group.strip()
        for group in raw_groups
        if isinstance(group, str) and group.strip()
    ) if isinstance(raw_groups, (list, tuple)) else ()
    avatar = find_avatar(k)
    phone = find_phone(k)
    if None in (avatar, phone):
        continue
    users.add(User(
        xmpp=k,
        name=name.strip(),
        groups=groups or ("otros",),
        avatar=avatar,
        phone=phone
    ))
users = tuple(sorted(users))


def safe_filename(name: str) -> str:
    normalized = unicodedata.normalize("NFKD", name)
    ascii_name = normalized.encode("ascii", "ignore").decode("ascii")
    slug = re.sub(r"[^a-zA-Z0-9._-]+", "-", ascii_name).strip(".-_").lower()
    return slug or "grupo"


def user_to_vcard(user: User, group: str):
    card = vobject.vCard()
    card.add("version").value = "3.0"
    card.add("fn").value = user.name
    card.add("n").value = vobject.vcard.Name(
        family=user.name,
        given="",
        additional="",
        prefix="",
        suffix="",
    )
    card.add("uid").value = f"xmpp:{user.xmpp}"
    card.add("url").value = f"xmpp:{user.xmpp}"
    card.add("categories").value = [group]
    if user.phone:
        telephone = card.add("tel")
        telephone.value = user.phone
        telephone.params["TYPE"] = ["CELL"]
    if user.avatar:
        photo = card.add("photo")
        photo.value = Path(user.avatar).read_bytes()
        photo.encoding_param = "b"
        extension = Path(user.avatar).suffix.lower().lstrip(".")
        image_type = (
            "JPEG" if extension in ("jpg", "jpeg") else extension.upper()
        )
        photo.params["TYPE"] = [image_type]
    return card


def generate_vcards() -> None:
    grouped_users: dict[str, set[User]] = {}
    for user in users:
        for group in user.groups:
            grouped_users.setdefault(group, set()).add(user)

    output_dir = Path(OUT)
    output_dir.mkdir(parents=True, exist_ok=True)
    filenames: dict[str, str] = {}
    for group, group_users in sorted(grouped_users.items()):
        cards = sorted(
            user_to_vcard(user, group).serialize()
            for user in group_users
        )
        filename = safe_filename(group)
        if filename in filenames and filenames[filename] != group:
            suffix = hashlib.sha256(group.encode("utf-8")).hexdigest()[:8]
            filename = f"{filename}-{suffix}"
        filenames[filename] = group
        output_file = output_dir / f"{filename}.vcf"
        output_file.write_text("".join(cards), encoding="utf-8")
        print(f"{group}: {len(cards)} usuarios -> {output_file}")


if __name__ == "__main__":
    generate_vcards()
