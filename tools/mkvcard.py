import json
import hashlib
import re
import unicodedata
from pathlib import Path
from typing import NamedTuple, Optional
import vobject
from os import environ
from tg import MyClient, FullUser
import asyncio
from collections import defaultdict
import logging
import requests


logger = logging.getLogger(__name__)
logging.basicConfig(level=logging.INFO)

for k in (
    'telethon.network.mtprotosender',
    'telethon.client.downloads'
):
    logging.getLogger(k).setLevel(level=logging.CRITICAL)


OUT = "/tmp/v"
Path(OUT).mkdir(parents=True, exist_ok=True)
TLG_JID = environ['TELEGRAM_COMPONENT_JID']
WHT_JID = environ['WHATSAPP_COMPONENT_JID']
URL_ROSTER_FIX = environ['ROSTER_FIX']
ROSTER_FIXED  = tuple(requests.get(environ['ROSTER_FIX']).json().keys())


class User(NamedTuple):
    name: str
    xmpp: tuple[str, ...]
    groups: tuple[str, ...]
    phone: Optional[str] = None
    avatar: Optional[str] = None
    telegram: Optional[int] = None


def tp_uq(*args):
    st = set(args)
    st.discard(None)
    st.discard("")
    return tuple(sorted(st))


def read_json(path: str | Path):
    path = Path(__file__).parent.parent / path if isinstance(path, str) else path
    with open(path, "r", encoding="utf-8") as f:
        data = json.load(f)
        if not isinstance(data, dict):
            raise ValueError(f"{path} is {type(data)}")
        return data


ROSTER: dict[str, dict] = read_json("prosody/data/roster-names.json")
TLF_TLG: dict[str, int] = {k: v for k, v in read_json("tools/tg.json").items() if isinstance(v, int) and v > 0}
TLF_TLF: dict[int, str] = {v: k for k, v in TLF_TLG.items()}
AVATAR_DIR = Path(__file__).parent / "avatar"


def find_avatar(k: str):
    for ext in ("png", "jpg", "jpeg", "gif", "webp", "bmp", "tiff"):
        f = AVATAR_DIR / f"{k}.{ext}"
        if f.is_file():
            return str(f)


def find_phone(k: str):
    a, z = k.split("@")
    if z == WHT_JID:
        return a
    if z == TLG_JID and a.isdecimal():
        return TLF_TLF.get(int(a))


def _trim(s: str):
    if s is None:
        return None
    s = s.strip()
    if len(s) == 0:
        return None
    return s


def get_users():
    phn_users: dict[str, set[User]] = defaultdict(set)
    for k, v in ROSTER.items():
        if k in ROSTER_FIXED:
            continue
        raw_groups = v.get("groups", ())
        name = _trim(v.get("name")) or ""
        if isinstance(raw_groups, str):
            raw_groups = (raw_groups,)
        groups = tuple(
            group.strip()
            for group in raw_groups
            if isinstance(group, str) and group.strip()
        ) if isinstance(raw_groups, (list, tuple)) else ()
        avatar = find_avatar(k)
        phone = find_phone(k)
        tlg = TLF_TLG.get(phone)
        if not phone:
            continue
        if len((name or "").split()) < 3:
            continue
        xmpp = set({k, })
        if tlg:
            xmpp.add(f"{tlg}@{TLG_JID}")
        if phone:
            xmpp.add(f"{phone}@{WHT_JID}")
        phn_users[phone].add(User(
            xmpp=tuple(xmpp),
            name=name,
            groups=groups or ("otros",),
            avatar=avatar,
            phone=phone,
            telegram=tlg,
        ))
    users: set[User] = set()
    for us in phn_users.values():
        u = us.pop()
        for x in us:
            name = x.name
            if len(name) < len(u.name):
                name = u.name
            u._replace(
                xmpp=tp_uq(*u.xmpp, *x.xmpp),
                name=u.name if len(u.name) > len(x.name) else x.name,
                groups=tp_uq(*u.groups, *x.groups),
                avatar=u.avatar or x.avatar
            )
        users.add(u)
    return tuple(sorted(users))


users = get_users()
logger.info(f"Usuarios {len(users)}")


def safe_filename(name: str) -> str:
    normalized = unicodedata.normalize("NFKD", name)
    ascii_name = normalized.encode("ascii", "ignore").decode("ascii")
    slug = re.sub(r"[^a-zA-Z0-9._-]+", "-", ascii_name).strip(".-_").lower()
    return slug or "grupo"


def user_to_vcard(user: User, group: str, tg: FullUser | None):
    if tg:
        user = user._replace(
            phone=user.phone or tg.phone,
            name=_trim(user.name) or _trim(tg.name)
        )
    card = vobject.vCard()
    card.add("version").value = "3.0"
    card.add("fn").value = user.name or ""
    if user.name:
        card.add("url").value = f'https://www.google.es/search?complete=0&q="{user.name}"'
    card.add("n").value = vobject.vcard.Name(
        family=user.name,
        given="",
        additional="",
        prefix="",
        suffix="",
    )
    card.add("uid").value = f"xmpp:{user.xmpp[0]}"
    for xmpp in user.xmpp:
        card.add("url").value = f"xmpp:{xmpp}"
    card.add("categories").value = [group]
    if user.phone:
        telephone = card.add("tel")
        telephone.value = user.phone
        telephone.params["TYPE"] = ["CELL"]
        p = user.phone.replace('+34', '')
        card.add("url").value = f'https://www.google.es/search?complete=0&q="{p}"'
    if user.avatar:
        photo = card.add("photo")
        photo.value = Path(user.avatar).read_bytes()
        photo.encoding_param = "b"
        extension = Path(user.avatar).suffix.lower().lstrip(".")
        image_type = (
            "JPEG" if extension in ("jpg", "jpeg") else extension.upper()
        )
        photo.params["TYPE"] = [image_type]
    elif tg and tg.avatar:
        photo = card.add("photo")
        photo.value = tg.avatar.content
        photo.encoding_param = "b"
        photo.params["TYPE"] = [tg.avatar.image_type.upper()]
    if tg:
        if tg.nickname:
            card.add("nickname").value = tg.nickname
        for a in tg.alias:
            card.add("url").value = f"https://t.me/{a}"
        if tg.birthday:
            card.add("bday").value = tg.birthday
        if tg.address:
            address = card.add("adr")
            address.value = vobject.vcard.Address(
                box="",
                extended="",
                street=tg.address,
                city="",
                region="",
                code="",
                country="",
            )
            address.params["TYPE"] = ["WORK"]
        if tg.latlon:
            card.add("geo").value = ";".join(map(str, tg.latlon))
        if tg.notes:
            card.add("note").value = "\n\n".join(tg.notes)
    return card


async def generate_vcards() -> None:
    tlg_ids: set[str | int] = set()
    grouped_users: dict[str, set[User]] = {}
    for user in users:
        tlg_ids.add(user.phone)
        tlg_ids.add(user.telegram)
        for group in user.groups:
            grouped_users.setdefault(group, set()).add(user)

    tlg_ids.discard(None)
    logger.info(f"Obtener {len(tlg_ids)} usuarios de telegram")
    tlg_users = await MyClient.find_users(*tlg_ids)
    logger.info(f"Obtenidos {len(tlg_users)} usuarios de telegram")

    def _find_tlg(u: User):
        ok: list[FullUser] = []
        for t in tlg_users:
            if t.user.id == u.telegram or t.user.phone == u.phone:
                ok.append(t)
        if len(ok) == 0:
            return None
        if len(ok) > 1:
            raise ValueError(f"Duplicados en {u}: {ok}")
        return ok.pop()

    output_dir = Path(OUT)
    output_dir.mkdir(parents=True, exist_ok=True)
    filenames: dict[str, str] = {}
    for group, group_users in sorted(grouped_users.items()):
        cards = sorted(
            user_to_vcard(
                user,
                group,
                _find_tlg(user)
            ).serialize()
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
    asyncio.run(generate_vcards())
