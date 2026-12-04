#!/usr/bin/env bash
# Evgen4ik Proxy installer v1.0. Built 2026-11-17.
# https://github.com/koksik2022/evgen4ik-proxy
# Contains NO secrets: tokens and proxy secrets are generated or asked at install time.
# Bundles: telemt config/unit, mtproto-bot (bot.py, requirements), tgwp-clients + units.
# tg-webproxy (DigneZzZ, GPL-3.0) is downloaded at a pinned commit and checked by SHA-256.
write_template_telemt() { cat <<'__END_WRITE_TEMPLATE_TELEMT__'
[general]
use_middle_proxy = true

[general.modes]
classic = false
secure = false
tls = true

[server]
port = __PORT__

[server.api]
enabled = true
listen = "127.0.0.1:9091"
whitelist = ["127.0.0.1/32"]
auth_header = "Bearer __API_TOKEN__"

[censorship]
tls_domain = "__TLS_DOMAIN__"

[access.users]
__FIRST_USER__ = "__FIRST_SECRET__"
__END_WRITE_TEMPLATE_TELEMT__
}
write_unit_telemt() { cat <<'__END_WRITE_UNIT_TELEMT__'
[Unit]
Description=Telemt
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=telemt
Group=telemt
WorkingDirectory=/opt/telemt
ExecStart="/usr/bin/telemt" "/etc/telemt/telemt.toml"
Restart=on-failure
RestartSec=5
LimitNOFILE=65536
AmbientCapabilities=CAP_NET_BIND_SERVICE CAP_NET_ADMIN
CapabilityBoundingSet=CAP_NET_BIND_SERVICE CAP_NET_ADMIN
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
__END_WRITE_UNIT_TELEMT__
}
write_unit_bot() { cat <<'__END_WRITE_UNIT_BOT__'
[Unit]
Description=MTProto (telemt) client manager Telegram bot
After=network-online.target telemt.service
Wants=network-online.target

[Service]
Type=simple
User=mtbot
Group=mtbot
WorkingDirectory=/opt/mtproto-bot
EnvironmentFile=/opt/mtproto-bot/.env
ExecStart=/opt/mtproto-bot/venv/bin/python -I /opt/mtproto-bot/bot.py
Restart=always
RestartSec=10
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
PrivateDevices=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
RestrictSUIDSGID=true
LockPersonality=true
CapabilityBoundingSet=
MemoryMax=256M

[Install]
WantedBy=multi-user.target
__END_WRITE_UNIT_BOT__
}
write_bot_py() { cat <<'__END_WRITE_BOT_PY__'
#!/usr/bin/env python3
"""MTProto (telemt) client manager bot.

Talks to the local telemt Control API (default http://127.0.0.1:9091) and lets
admins create / list / edit / delete proxy clients from Telegram.

Environment (.env loaded by systemd EnvironmentFile):
  BOT_TOKEN      Telegram bot token from @BotFather
  ADMIN_IDS      comma-separated Telegram user IDs allowed to use the bot
  TELEMT_API     telemt API base URL (default http://127.0.0.1:9091)
  TELEMT_AUTH    exact Authorization header value from [server.api] auth_header
  PUBLIC_HOST    preferred server address in links (e.g. the IPv4 address)

TELEMT_AUTH empty = the telemt (MTProto) section is hidden (WEB-proxy-only install).

Optional — Telegram WEB proxy (tg-webproxy), managed by /usr/local/sbin/tgwp-clients:
  WEBPROXY_SOCKET       same host: unix socket of tgwp-clients.socket (e.g. /run/tgwp-clients.sock)
  WEBPROXY_SSH          another host: user@host; its key may run only tgwp-clients
                        (both empty = section hidden)
  WEBPROXY_KEY          private key (default /opt/mtproto-bot/ssh/id_tgwp)
  WEBPROXY_KNOWN_HOSTS  pinned host key (default /opt/mtproto-bot/ssh/known_hosts)
"""
from __future__ import annotations

from urllib.parse import unquote
import asyncio
import html
import json
import logging
import os
import re
from datetime import datetime, timedelta, timezone
from typing import Any

import aiohttp
from aiogram import Bot, Dispatcher, F, Router
from aiogram.client.default import DefaultBotProperties
from aiogram.enums import ParseMode
from aiogram.filters import Command, CommandStart
from aiogram.fsm.context import FSMContext
from aiogram.fsm.state import State, StatesGroup
from aiogram.types import CallbackQuery, InlineKeyboardButton, InlineKeyboardMarkup, Message

log = logging.getLogger("mtbot")

BOT_TOKEN = os.environ.get("BOT_TOKEN", "").strip()
ADMIN_IDS = {int(x) for x in re.findall(r"\d+", os.environ.get("ADMIN_IDS", ""))}
TELEMT_API = os.environ.get("TELEMT_API", "http://127.0.0.1:9091").rstrip("/")
TELEMT_AUTH = os.environ.get("TELEMT_AUTH", "").strip()
PUBLIC_HOST = os.environ.get("PUBLIC_HOST", "").strip()
WEBPROXY_SSH = os.environ.get("WEBPROXY_SSH", "").strip()
WEBPROXY_SOCKET = os.environ.get("WEBPROXY_SOCKET", "").strip()
BRAND = os.environ.get("BRAND", "⚡ Evgen4ik Proxy").strip()
TELEMT_ON = bool(TELEMT_AUTH)
WEBPROXY_KEY = os.environ.get("WEBPROXY_KEY", "/opt/mtproto-bot/ssh/id_tgwp").strip()
WEBPROXY_KNOWN_HOSTS = os.environ.get("WEBPROXY_KNOWN_HOSTS", "/opt/mtproto-bot/ssh/known_hosts").strip()

NAME_RE = re.compile(r"^[A-Za-z0-9_.-]{1,32}$")
PAGE = 10
GB = 1024 ** 3


# ───────────────────────── telemt API client ─────────────────────────
class ApiError(Exception):
    def __init__(self, status: int, code: str, message: str):
        super().__init__(f"{status} {code}: {message}")
        self.status, self.code, self.message = status, code, message


class Telemt:
    def __init__(self, base: str, auth: str):
        self.base, self.auth = base, auth
        self.session: aiohttp.ClientSession | None = None

    async def _s(self) -> aiohttp.ClientSession:
        if self.session is None or self.session.closed:
            headers = {"Authorization": self.auth} if self.auth else {}
            self.session = aiohttp.ClientSession(
                headers=headers, timeout=aiohttp.ClientTimeout(total=15)
            )
        return self.session

    async def close(self) -> None:
        if self.session and not self.session.closed:
            await self.session.close()

    async def req(self, method: str, path: str, body: dict | None = None) -> Any:
        s = await self._s()
        async with s.request(method, self.base + path, json=body) as r:
            try:
                data = await r.json(content_type=None)
            except Exception:
                raise ApiError(r.status, "bad_response", (await r.text())[:200])
            if not isinstance(data, dict) or not data.get("ok"):
                err = (data or {}).get("error", {}) if isinstance(data, dict) else {}
                raise ApiError(r.status, err.get("code", "error"), err.get("message", str(data)[:200]))
            return data.get("data")

    async def users(self) -> list[dict]:
        return await self.req("GET", "/v1/users") or []

    async def user(self, name: str) -> dict:
        return await self.req("GET", f"/v1/users/{name}")

    async def create(self, body: dict) -> dict:
        return await self.req("POST", "/v1/users", body)

    async def patch(self, name: str, body: dict) -> dict:
        return await self.req("PATCH", f"/v1/users/{name}", body)

    async def delete(self, name: str) -> Any:
        return await self.req("DELETE", f"/v1/users/{name}")

    async def action(self, name: str, op: str) -> Any:
        # op: rotate-secret | enable | disable | reset-quota
        return await self.req("POST", f"/v1/users/{name}/{op}", {} if op == "rotate-secret" else None)


api = Telemt(TELEMT_API, TELEMT_AUTH)
router = Router()


# ───────────────────────── WEB proxy (tg-webproxy over SSH) ─────────────────────────
class WebProxy:
    """Calls the helper `tgwp-clients`: local unix socket, or SSH forced command."""

    def __init__(self, target: str, key: str, known_hosts: str, sock: str = ""):
        self.target, self.key, self.known_hosts, self.sock = target, key, known_hosts, sock
        self.lock = asyncio.Lock()   # changes restart services on the host — one at a time

    @property
    def enabled(self) -> bool:
        return bool(self.sock or self.target)

    async def _via_socket(self, args: tuple[str, ...], timeout: float) -> tuple[bytes, bytes, int]:
        try:
            r, w = await asyncio.wait_for(asyncio.open_unix_connection(self.sock), 10)
        except (OSError, asyncio.TimeoutError) as ex:
            raise ApiError(502, "socket", f"нет связи с tgwp-clients: {ex}")
        w.write((" ".join(args) + "\n").encode())
        await w.drain()
        try:
            out = await asyncio.wait_for(r.read(65536), timeout)
        except asyncio.TimeoutError:
            raise ApiError(504, "timeout", "tgwp-clients не ответил вовремя")
        finally:
            w.close()
        return out, b"", 0

    async def _via_ssh(self, args: tuple[str, ...], timeout: float) -> tuple[bytes, bytes, int]:
        cmd = ["ssh", "-F", "/dev/null", "-i", self.key,
               "-o", f"UserKnownHostsFile={self.known_hosts}", "-o", "StrictHostKeyChecking=yes",
               "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "LogLevel=ERROR",
               self.target, "tgwp-clients", *args]
        p = await asyncio.create_subprocess_exec(
            *cmd, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
        try:
            out, err = await asyncio.wait_for(p.communicate(), timeout)
        except asyncio.TimeoutError:
            p.kill()
            raise ApiError(504, "timeout", "сервер WEB-прокси не ответил вовремя")
        return out, err, p.returncode or 0

    async def call(self, *args: str, timeout: float = 90) -> dict:
        async with self.lock:
            if self.sock:
                out, err, rc = await self._via_socket(args, timeout)
            else:
                out, err, rc = await self._via_ssh(args, timeout)
        try:
            data = json.loads(out.decode() or "{}")
        except ValueError:
            raise ApiError(502, "tgwp", (err.decode().strip() or f"код {rc}")[:200])
        if not data.get("ok"):
            raise ApiError(400, "tgwp", str(data.get("error", "ошибка"))[:200])
        return data


web = WebProxy(WEBPROXY_SSH, WEBPROXY_KEY, WEBPROXY_KNOWN_HOSTS, WEBPROXY_SOCKET)


# ───────────────────────── helpers ─────────────────────────
def fmt_bytes(n: int | None) -> str:
    if not n:
        return "0 Б"
    for unit in ("Б", "КБ", "МБ", "ГБ", "ТБ"):
        if n < 1024 or unit == "ТБ":
            return f"{n:.1f} {unit}" if unit != "Б" else f"{n} Б"
        n /= 1024
    return str(n)


def parse_ts(s: str | None) -> datetime | None:
    if not s:
        return None
    try:
        return datetime.fromisoformat(s.replace("Z", "+00:00"))
    except ValueError:
        return None


def iso(dt: datetime) -> str:
    return dt.astimezone(timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")


def pick_link(u: dict) -> str | None:
    links = ((u.get("links") or {}).get("tls")) or []
    if not links:
        return None
    if PUBLIC_HOST:
        for l in links:
            if f"server={PUBLIC_HOST}&" in l:
                return l
    for l in links:  # prefer IPv4 / hostname over IPv6
        m = re.search(r"server=([^&]+)", l)
        if m and ":" not in m.group(1):
            return l
    return links[0]


def expired(u: dict) -> bool:
    dt = parse_ts(u.get("expiration_rfc3339"))
    return bool(dt and dt <= datetime.now(timezone.utc))


def status_icon(u: dict) -> str:
    if not u.get("enabled", True):
        return "⏸"
    if expired(u):
        return "⌛"
    return "🟢" if u.get("current_connections") else "⚪"


def card_text(u: dict) -> str:
    e = html.escape
    name = e(u["username"])
    exp = parse_ts(u.get("expiration_rfc3339"))
    if exp:
        days = (exp - datetime.now(timezone.utc)).days
        exp_s = f"{exp.astimezone(timezone.utc):%d.%m.%Y %H:%M} UTC" + (" (истёк)" if expired(u) else f" (≈{days} дн.)")
    else:
        exp_s = "без срока"
    ips = u.get("max_unique_ips")
    quota = u.get("data_quota_bytes")
    period = {"daily": "/день", "weekly": "/неделю", "monthly": "/месяц"}.get(u.get("quota_period") or "", "")
    state = "выключен" if not u.get("enabled", True) else ("истёк" if expired(u) else "активен")
    link = pick_link(u)
    lines = [
        f"<b>{status_icon(u)} {name}</b> — {state}",
        f"Срок: {exp_s}",
        f"Лимит устройств (IP): {ips if ips else 'без лимита'}",
        f"Квота: {fmt_bytes(quota) + period if quota else 'без лимита'}",
        f"Сейчас: {u.get('current_connections', 0)} подкл., {u.get('active_unique_ips', 0)} IP",
        f"Трафик всего: {fmt_bytes(u.get('total_octets'))}",
    ]
    if link:
        tme = link.replace("tg://proxy?", "https://t.me/proxy?", 1)
        lines += ["", f"<a href=\"{e(tme)}\">🔗 Подключиться</a>", f"<code>{e(link)}</code>"]
    return "\n".join(lines)


def kb(rows: list[list[tuple[str, str]]]) -> InlineKeyboardMarkup:
    return InlineKeyboardMarkup(
        inline_keyboard=[[InlineKeyboardButton(text=t, callback_data=d) for t, d in row] for row in rows]
    )


def main_kb() -> InlineKeyboardMarkup:
    rows = [[("➕ Создать клиента", "new")], [("📋 Клиенты", "list:0")]] if TELEMT_ON else []
    if web.enabled:
        rows.append([("🌐 WEB-прокси", "wl")])
    return kb(rows)


def card_kb(u: dict) -> InlineKeyboardMarkup:
    n = u["username"]
    toggle = ("▶️ Включить", f"a|enable|{n}") if not u.get("enabled", True) else ("⏸ Выключить", f"a|disable|{n}")
    return kb([
        [toggle, ("🔄 Новый секрет", f"q|rotate|{n}")],
        [("📅 +30 дней", f"a|ext30|{n}"), ("♾ Без срока", f"a|noexp|{n}")],
        [("🌐 Лимит IP", f"m|ips|{n}"), ("📊 Квота", f"m|quota|{n}")],
        [("♻️ Сбросить счётчик квоты", f"a|resetq|{n}")],
        [("🔃 Обновить", f"u|{n}"), ("🗑 Удалить", f"q|delete|{n}")],
        [("⬅️ К списку", "list:0")],
    ])


IPS_CHOICES = [("1", 1), ("2", 2), ("3", 3), ("5", 5), ("10", 10), ("∞", None)]
QUOTA_CHOICES = [("10 ГБ/мес", 10), ("50 ГБ/мес", 50), ("100 ГБ/мес", 100), ("300 ГБ/мес", 300), ("∞", None)]
DAYS_CHOICES = [("30 дн.", 30), ("90 дн.", 90), ("365 дн.", 365), ("∞", 0)]


async def safe_edit(cq: CallbackQuery, text: str, markup: InlineKeyboardMarkup | None) -> None:
    try:
        await cq.message.edit_text(text, reply_markup=markup, disable_web_page_preview=True)
    except Exception as ex:  # "message is not modified" etc.
        if "not modified" not in str(ex):
            await cq.message.answer(text, reply_markup=markup, disable_web_page_preview=True)


async def show_card(cq: CallbackQuery, name: str, note: str = "") -> None:
    try:
        u = await api.user(name)
    except ApiError as ex:
        await safe_edit(cq, f"⚠️ {html.escape(ex.message)}", main_kb())
        return
    await safe_edit(cq, (note + "\n\n" if note else "") + card_text(u), card_kb(u))


# ───────────────────────── access control ─────────────────────────
router.message.filter(F.from_user.id.in_(ADMIN_IDS))
router.callback_query.filter(F.from_user.id.in_(ADMIN_IDS))


class NewClient(StatesGroup):
    name = State()
    days = State()
    ips = State()
    quota = State()


# ───────────────────────── handlers ─────────────────────────
@router.message(CommandStart())
@router.message(Command("menu"))
async def start(m: Message, state: FSMContext) -> None:
    await state.clear()
    await m.answer(f"<b>{html.escape(BRAND)}</b> — управление клиентами", reply_markup=main_kb())


@router.message(Command("cancel"))
async def cancel(m: Message, state: FSMContext) -> None:
    await state.clear()
    await m.answer("Отменено.", reply_markup=main_kb())


@router.callback_query(F.data == "menu")
async def cb_menu(cq: CallbackQuery, state: FSMContext) -> None:
    await state.clear()
    await safe_edit(cq, f"<b>{html.escape(BRAND)}</b> — управление клиентами", main_kb())
    await cq.answer()


@router.callback_query(F.data.startswith("list:"))
async def cb_list(cq: CallbackQuery, state: FSMContext) -> None:
    await state.clear()
    page = int(cq.data.split(":")[1])
    try:
        users = await api.users()
    except ApiError as ex:
        await cq.answer(ex.message[:180], show_alert=True)
        return
    total = len(users)
    chunk = users[page * PAGE:(page + 1) * PAGE]
    rows = [[(f"{status_icon(u)} {u['username']}", f"u|{u['username']}")] for u in chunk
            if len(f"u|{u['username']}".encode()) <= 64]
    nav = []
    if page > 0:
        nav.append(("◀️", f"list:{page - 1}"))
    if (page + 1) * PAGE < total:
        nav.append(("▶️", f"list:{page + 1}"))
    if nav:
        rows.append(nav)
    rows.append([("➕ Создать", "new"), ("🏠 Меню", "menu")])
    await safe_edit(cq, f"Клиенты: {total}\n🟢 онлайн · ⚪ офлайн · ⏸ выключен · ⌛ истёк", kb(rows))
    await cq.answer()


@router.callback_query(F.data.startswith("u|"))
async def cb_user(cq: CallbackQuery) -> None:
    await show_card(cq, cq.data[2:])
    await cq.answer()


# ── create flow ──
@router.callback_query(F.data == "new")
async def cb_new(cq: CallbackQuery, state: FSMContext) -> None:
    await state.set_state(NewClient.name)
    await cq.message.answer("Имя клиента (латиница, цифры, <code>_ . -</code>, до 32 символов).\n/cancel — отмена")
    await cq.answer()


@router.message(NewClient.name)
async def new_name(m: Message, state: FSMContext) -> None:
    name = (m.text or "").strip()
    if not NAME_RE.match(name):
        await m.answer("Недопустимое имя. Только A-Z a-z 0-9 _ . - и до 32 символов. Попробуйте ещё раз.")
        return
    try:
        await api.user(name)
        await m.answer("Такой клиент уже есть. Введите другое имя.")
        return
    except ApiError as ex:
        if ex.status != 404:
            await m.answer(f"⚠️ API: {html.escape(ex.message)}")
            return
    await state.update_data(name=name)
    await state.set_state(NewClient.days)
    await m.answer("Срок действия:", reply_markup=kb([[(t, f"nd|{v}") for t, v in DAYS_CHOICES]]))


@router.callback_query(NewClient.days, F.data.startswith("nd|"))
async def new_days(cq: CallbackQuery, state: FSMContext) -> None:
    await state.update_data(days=int(cq.data[3:]))
    await state.set_state(NewClient.ips)
    await safe_edit(cq, "Лимит устройств (одновременных IP):",
                    kb([[(t, f"ni|{v or 0}") for t, v in IPS_CHOICES]]))
    await cq.answer()


@router.callback_query(NewClient.ips, F.data.startswith("ni|"))
async def new_ips(cq: CallbackQuery, state: FSMContext) -> None:
    await state.update_data(ips=int(cq.data[3:]))
    await state.set_state(NewClient.quota)
    await safe_edit(cq, "Квота трафика:", kb([[(t, f"nq|{v or 0}") for t, v in QUOTA_CHOICES[:3]],
                                              [(t, f"nq|{v or 0}") for t, v in QUOTA_CHOICES[3:]]]))
    await cq.answer()


@router.callback_query(NewClient.quota, F.data.startswith("nq|"))
async def new_quota(cq: CallbackQuery, state: FSMContext) -> None:
    d = await state.get_data()
    await state.clear()
    quota_gb = int(cq.data[3:])
    body: dict[str, Any] = {"username": d["name"]}
    if d.get("days"):
        body["expiration_rfc3339"] = iso(datetime.now(timezone.utc) + timedelta(days=d["days"]))
    if d.get("ips"):
        body["max_unique_ips"] = d["ips"]
    if quota_gb:
        body["data_quota_bytes"] = quota_gb * GB
        body["quota_period"] = "monthly"
    try:
        await api.create(body)
    except ApiError as ex:
        await safe_edit(cq, f"⚠️ Не создан: {html.escape(ex.message)}", main_kb())
        await cq.answer()
        return
    log.info("created user %s by %s", d["name"], cq.from_user.id)
    await show_card(cq, d["name"], "✅ Клиент создан")
    await cq.answer("Создан")


# ── quick actions ──
@router.callback_query(F.data.startswith("a|"))
async def cb_action(cq: CallbackQuery) -> None:
    _, op, name = cq.data.split("|", 2)
    note = ""
    try:
        if op in ("enable", "disable"):
            await api.action(name, op)
            note = "▶️ Включён" if op == "enable" else "⏸ Выключен"
        elif op == "ext30":
            u = await api.user(name)
            base = max(parse_ts(u.get("expiration_rfc3339")) or datetime.now(timezone.utc),
                       datetime.now(timezone.utc))
            await api.patch(name, {"expiration_rfc3339": iso(base + timedelta(days=30))})
            note = "📅 Продлён на 30 дней"
        elif op == "noexp":
            await api.patch(name, {"expiration_rfc3339": None})
            note = "♾ Срок снят"
        elif op == "resetq":
            await api.action(name, "reset-quota")
            note = "♻️ Счётчик квоты сброшен"
        elif op == "rotate":
            await api.action(name, "rotate-secret")
            note = "🔄 Секрет заменён — старая ссылка больше не работает"
        elif op == "delete":
            await api.delete(name)
            log.info("deleted user %s by %s", name, cq.from_user.id)
            await safe_edit(cq, f"🗑 Клиент <b>{html.escape(name)}</b> удалён", main_kb())
            await cq.answer("Удалён")
            return
    except ApiError as ex:
        await cq.answer(f"Ошибка: {ex.message}"[:190], show_alert=True)
        return
    await show_card(cq, name, note)
    await cq.answer()


@router.callback_query(F.data.startswith("q|"))
async def cb_confirm(cq: CallbackQuery) -> None:
    _, op, name = cq.data.split("|", 2)
    text = {"rotate": "Заменить секрет? Старая ссылка перестанет работать.",
            "delete": "Удалить клиента безвозвратно?"}[op]
    await safe_edit(cq, f"<b>{html.escape(name)}</b>: {text}",
                    kb([[("✅ Да", f"a|{op}|{name}"), ("❌ Нет", f"u|{name}")]]))
    await cq.answer()


@router.callback_query(F.data.startswith("m|"))
async def cb_limit_menu(cq: CallbackQuery) -> None:
    _, what, name = cq.data.split("|", 2)
    if what == "ips":
        rows = [[(t, f"s|ips|{v or 0}|{name}") for t, v in IPS_CHOICES]]
        title = "Лимит устройств (IP):"
    else:
        rows = [[(t, f"s|q|{v or 0}|{name}") for t, v in QUOTA_CHOICES[:3]],
                [(t, f"s|q|{v or 0}|{name}") for t, v in QUOTA_CHOICES[3:]]]
        title = "Квота трафика:"
    rows.append([("⬅️ Назад", f"u|{name}")])
    await safe_edit(cq, f"<b>{html.escape(name)}</b> — {title}", kb(rows))
    await cq.answer()


@router.callback_query(F.data.startswith("s|"))
async def cb_set_limit(cq: CallbackQuery) -> None:
    _, what, val, name = cq.data.split("|", 3)
    v = int(val)
    try:
        if what == "ips":
            await api.patch(name, {"max_unique_ips": v or None})
            note = f"🌐 Лимит IP: {v or 'без лимита'}"
        else:
            if v:
                await api.patch(name, {"data_quota_bytes": v * GB, "quota_period": "monthly"})
                note = f"📊 Квота: {v} ГБ/мес"
            else:
                await api.patch(name, {"data_quota_bytes": None, "quota_period": None})
                note = "📊 Квота снята"
    except ApiError as ex:
        await cq.answer(f"Ошибка: {ex.message}"[:190], show_alert=True)
        return
    await show_card(cq, name, note)
    await cq.answer()


# ───────────────────────── WEB proxy section ─────────────────────────
class WebNew(StatesGroup):
    name = State()
    days = State()


WEB_NOTE = ("ℹ️ Создание и удаление перезапускают WEB-прокси: все его клиенты переподключатся "
            "за несколько секунд. Лимитов IP и квот у WEB-прокси нет.")


def web_status(c: dict) -> str:
    if c.get("admin"):
        return "⭐"
    return "⌛" if c.get("expired") else "🟢"


def web_card(c: dict) -> str:
    e = html.escape
    exp = parse_ts(c.get("expires"))
    if exp:
        days = (exp - datetime.now(timezone.utc)).days
        exp_s = f"{exp:%d.%m.%Y %H:%M} UTC" + (" (истёк)" if c.get("expired") else f" (≈{days} дн.)")
    else:
        exp_s = "без срока"
    cr = parse_ts(c.get("created"))
    host = re.search(r"server=([^&]+)", c["link"])
    sec = re.search(r"secret=([^&]+)", c["link"])
    lines = [
        f"<b>{web_status(c)} {e(c['name'])}</b> — WEB-прокси" + (" (основной)" if c.get("admin") else ""),
        f"Срок: {exp_s}",
        f"Создан: {cr:%d.%m.%Y} " if cr else "",
        "",
        "Ссылка (скопируйте и отправьте в Telegram):",
        f"<code>{e(c['link'])}</code>",
        "",
        "Вручную: Настройки → Продвинутые → Тип соединения → Добавить прокси → <b>WEB</b>",
        f"Сервер: <code>{e(unquote(host.group(1)) if host else '?')}</code>",
        f"Secret: <code>{e(sec.group(1) if sec else '?')}</code>",
        "",
        "Нужен Telegram Desktop ≥ 7.1.1 или Android beta 12.10.2+; iOS пока не поддерживает.",
    ]
    return "\n".join(l for l in lines if l is not None)


def web_card_kb(c: dict) -> InlineKeyboardMarkup:
    n = c["name"]
    rows = [[("📅 +30 дней", f"wa|ext30|{n}"), ("♾ Без срока", f"wa|noexp|{n}")]]
    if not c.get("admin"):
        rows.append([("🗑 Удалить", f"wq|{n}")])
    rows.append([("⬅️ К списку", "wl")])
    return kb(rows)


async def web_find(name: str) -> dict:
    for c in (await web.call("list"))["clients"]:
        if c["name"] == name:
            return c
    raise ApiError(404, "not_found", "клиент не найден")


async def web_show(cq: CallbackQuery, name: str, note: str = "") -> None:
    try:
        c = await web_find(name)
    except ApiError as ex:
        await safe_edit(cq, f"⚠️ WEB-прокси: {html.escape(ex.message)}", kb([[("⬅️ К списку", "wl")]]))
        return
    await safe_edit(cq, (note + "\n\n" if note else "") + web_card(c), web_card_kb(c))


@router.callback_query(F.data == "wl")
async def cb_web_list(cq: CallbackQuery, state: FSMContext) -> None:
    await state.clear()
    await cq.answer()
    try:
        data = await web.call("list")
    except ApiError as ex:
        await safe_edit(cq, f"⚠️ WEB-прокси: {html.escape(ex.message)}", main_kb())
        return
    cl = data["clients"]
    rows = [[(f"{web_status(c)} {c['name']}", f"wu|{c['name']}")] for c in cl]
    rows.append([("➕ Создать", "wn"), ("🏠 Меню", "menu")])
    await safe_edit(cq, f"🌐 WEB-прокси: клиентов {len(cl)} из {data.get('max', 16)}\n"
                        f"⭐ основной · 🟢 активен · ⌛ истёк (удаляется автоматически в течение часа)",
                    kb(rows))


@router.callback_query(F.data.startswith("wu|"))
async def cb_web_user(cq: CallbackQuery) -> None:
    await cq.answer()
    await web_show(cq, cq.data[3:])


@router.callback_query(F.data == "wn")
async def cb_web_new(cq: CallbackQuery, state: FSMContext) -> None:
    await state.set_state(WebNew.name)
    await cq.message.answer("🌐 Новый клиент WEB-прокси.\nИмя (латиница, цифры, <code>_ . -</code>, до 32 символов).\n"
                            "/cancel — отмена")
    await cq.answer()


@router.message(WebNew.name)
async def web_new_name(m: Message, state: FSMContext) -> None:
    name = (m.text or "").strip()
    if not NAME_RE.match(name):
        await m.answer("Недопустимое имя. Только A-Z a-z 0-9 _ . - и до 32 символов. Попробуйте ещё раз.")
        return
    await state.update_data(name=name)
    await state.set_state(WebNew.days)
    await m.answer(f"<b>{html.escape(name)}</b> — срок действия:\n\n{WEB_NOTE}",
                   reply_markup=kb([[(t, f"wd|{v}") for t, v in DAYS_CHOICES]]))


@router.callback_query(WebNew.days, F.data.startswith("wd|"))
async def web_new_days(cq: CallbackQuery, state: FSMContext) -> None:
    d = await state.get_data()
    await state.clear()
    name, days = d["name"], int(cq.data[3:])
    await cq.answer("Создаю…")
    await safe_edit(cq, f"⏳ Создаю <b>{html.escape(name)}</b>, перезапуск WEB-прокси…", None)
    try:
        c = (await web.call("add", name, str(days)))["client"]
    except ApiError as ex:
        await safe_edit(cq, f"⚠️ Не создан: {html.escape(ex.message)}", kb([[("⬅️ К списку", "wl")]]))
        return
    log.info("web: created %s by %s", name, cq.from_user.id)
    await safe_edit(cq, "✅ Клиент создан\n\n" + web_card(c), web_card_kb(c))


@router.callback_query(F.data.startswith("wq|"))
async def cb_web_confirm(cq: CallbackQuery) -> None:
    name = cq.data[3:]
    await safe_edit(cq, f"<b>{html.escape(name)}</b>: удалить клиента WEB-прокси? Его ссылка перестанет работать, "
                        f"остальные WEB-клиенты переподключатся.",
                    kb([[("✅ Да", f"wa|del|{name}"), ("❌ Нет", f"wu|{name}")]]))
    await cq.answer()


@router.callback_query(F.data.startswith("wa|"))
async def cb_web_action(cq: CallbackQuery) -> None:
    _, op, name = cq.data.split("|", 2)
    await cq.answer()
    try:
        if op == "del":
            await safe_edit(cq, f"⏳ Удаляю <b>{html.escape(name)}</b>…", None)
            await web.call("del", name)
            log.info("web: deleted %s by %s", name, cq.from_user.id)
            await safe_edit(cq, f"🗑 WEB-клиент <b>{html.escape(name)}</b> удалён", kb([[("⬅️ К списку", "wl")]]))
            return
        if op == "ext30":
            await web.call("extend", name, "30")
            note = "📅 Продлён на 30 дней"
        elif op == "noexp":
            await web.call("extend", name, "0")
            note = "♾ Срок снят"
        else:
            return
    except ApiError as ex:
        await safe_edit(cq, f"⚠️ {html.escape(ex.message)}", kb([[("⬅️ К списку", "wl")]]))
        return
    await web_show(cq, name, note)


# ───────────────────────── main ─────────────────────────
async def main() -> None:
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s: %(message)s")
    if not BOT_TOKEN or not ADMIN_IDS:
        raise SystemExit("BOT_TOKEN and ADMIN_IDS must be set")
    if not TELEMT_ON and not web.enabled:
        raise SystemExit("nothing to manage: set TELEMT_AUTH and/or WEBPROXY_SOCKET / WEBPROXY_SSH")
    if TELEMT_ON:
        await api.users()  # fail fast if API/auth is wrong
    bot = Bot(BOT_TOKEN, default=DefaultBotProperties(parse_mode=ParseMode.HTML))
    dp = Dispatcher()
    dp.include_router(router)
    try:
        await dp.start_polling(bot, allowed_updates=dp.resolve_used_update_types())
    finally:
        await api.close()
        await bot.session.close()


if __name__ == "__main__":
    asyncio.run(main())
__END_WRITE_BOT_PY__
}
write_requirements() { cat <<'__END_WRITE_REQUIREMENTS__'
aiofiles==25.1.0
aiogram==3.31.0
aiohappyeyeballs==2.7.1
aiohttp==3.14.5
aiosignal==1.4.0
annotated-types==0.8.0
attrs==26.1.0
certifi==2026.10.23
frozenlist==1.8.0
idna==3.20
magic-filter==1.0.12
multidict==7.2.1
propcache==0.5.4
pydantic==2.13.5
pydantic_core==2.46.5
typing-inspection==0.4.5
typing_extensions==4.16.0
yarl==1.25.1
__END_WRITE_REQUIREMENTS__
}
write_tgwp_clients() { cat <<'__END_WRITE_TGWP_CLIENTS__'
#!/usr/bin/env python3
"""tgwp-clients — клиенты Telegram WEB-прокси (tg-webproxy) на этом сервере.

Каждый клиент = отдельный секрет: профиль в /etc/tproxy-server/profiles.json
и ключ -S у MTProxy. Источник правды — /etc/tgwp-clients/clients.json; из него
пересобираются profiles.json, /etc/mtproxy/mtproxy.env и drop-in MTProxy.
Любое изменение = перезапуск mtproxy и tproxy-server (обрыв ~несколько секунд);
при неудаче — откат к прошлым файлам.

Команды (вывод — JSON одной строкой):
  list                     все клиенты
  add NAME [DAYS]          создать (DAYS=0 или нет — бессрочно)
  del NAME                 удалить
  extend NAME DAYS         продлить от max(сейчас, текущий срок); 0 — бессрочно
  expire                   удалить истёкших (для таймера)
  apply                    пересобрать конфиги из clients.json (после tgwebproxy update)
Через SSH-ключ бота вызывается как forced command: команда берётся из
SSH_ORIGINAL_COMMAND. Бот на этом же сервере ходит через tgwp-clients.socket
(/run/tgwp-clients.sock, группа бота): команда — одна строка в stdin (TGWP_STDIN=1).

Лимит MTProxy: не больше 16 секретов (assert в net-tcp-rpc-ext-server.c).
"""
import base64
import fcntl
import json
import os
import re
import secrets
import shutil
import subprocess
import sys
import time
import urllib.request
from datetime import datetime, timedelta, timezone

STATE_DIR = "/etc/tgwp-clients"
STATE = f"{STATE_DIR}/clients.json"
LOCK = "/run/tgwp-clients.lock"
PROFILES = "/etc/tproxy-server/profiles.json"
MT_ENV = "/etc/mtproxy/mtproxy.env"
MT_DROPIN = "/etc/systemd/system/mtproxy.service.d/tgwp.conf"
TP_CONFIG = "/etc/tproxy-server/config.json"
TP_BIN = "/usr/local/bin/tproxy-server"
INFO_ENV = "/opt/tgwebproxy/info.env"
READYZ = "http://127.0.0.1:8081/readyz"
MAX_SECRETS = 16
NAME_RE = re.compile(r"^[A-Za-z0-9_.-]{1,32}$")
BACKEND = "127.0.0.1:2398"
MT_EXEC = ("/opt/MTProxy/objs/bin/mtproto-proxy -u mtproxy -p 8888 -H 2398{sflags} "
           "$MTPROXY_NAT_ARGS --aes-pwd /etc/mtproxy/proxy-secret /etc/mtproxy/proxy-multi.conf "
           "-M ${{MTPROXY_WORKERS}} -C ${{MTPROXY_MAX_CONNECTIONS}}")


class Fail(Exception):
    pass


def now() -> datetime:
    return datetime.now(timezone.utc)


def iso(dt: datetime) -> str:
    return dt.strftime("%Y-%m-%dT%H:%M:%SZ")


def parse(s: str | None) -> datetime | None:
    if not s:
        return None
    return datetime.strptime(s, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)


def info_env() -> dict:
    out = {}
    try:
        for line in open(INFO_ENV, encoding="utf-8"):
            if "=" in line and not line.lstrip().startswith("#"):
                k, v = line.rstrip("\n").split("=", 1)
                out[k.strip()] = v.strip().strip('"').strip("'")
    except OSError:
        pass
    return out


def hostname() -> str:
    return info_env().get("HOSTNAME", "")


def link(secret: str) -> str:
    return (f"tg://webproxy?server={hostname()}%2F{info_env().get('BASE_PATH', '').strip(chr(34))}"
            f"&secret={base64.urlsafe_b64encode(bytes([0x70]) + bytes.fromhex(secret)).decode().rstrip('=')}")


def write_atomic(path: str, data: str, mode: int, owner: str, group: str) -> None:
    tmp = f"{path}.tgwp-tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(data)
    os.chmod(tmp, mode)
    shutil.chown(tmp, owner, group)
    os.replace(tmp, path)


def load_state() -> list[dict]:
    if os.path.exists(STATE):
        with open(STATE, encoding="utf-8") as f:
            return json.load(f)["clients"]
    # первая инициализация: берём текущий default-профиль, чтобы он не пропал
    with open(PROFILES, encoding="utf-8") as f:
        profs = json.load(f)["profiles"]
    return [{"name": p["name"], "secret": p["secret"], "created": iso(now()), "expires": None,
             "admin": True} for p in profs]


def save_state(clients: list[dict]) -> None:
    os.makedirs(STATE_DIR, mode=0o700, exist_ok=True)
    write_atomic(STATE, json.dumps({"clients": clients}, indent=1) + "\n", 0o600, "root", "root")


def render(clients: list[dict]) -> tuple[str, str, str]:
    profiles = {"profiles": [{"name": c["name"], "secret": c["secret"], "backend": BACKEND}
                             for c in clients]}
    env_keep = []
    for line in open(MT_ENV, encoding="utf-8"):
        if not re.match(r"^MTPROXY_SECRET\d*=", line):
            env_keep.append(line.rstrip("\n"))
    sflags = ""
    for i, c in enumerate(clients, 1):
        var = "MTPROXY_SECRET" if i == 1 else f"MTPROXY_SECRET{i}"
        env_keep.append(f"{var}={c['secret']}")
        sflags += f" -S ${{{var}}}"
    dropin = "[Service]\nExecStart=\nExecStart=" + MT_EXEC.format(sflags=sflags) + "\n"
    return json.dumps(profiles, separators=(",", ":")) + "\n", "\n".join(env_keep) + "\n", dropin


def run(*cmd: str) -> subprocess.CompletedProcess:
    return subprocess.run(cmd, capture_output=True, text=True)


def ready(timeout: float = 25) -> bool:
    end = time.time() + timeout
    while time.time() < end:
        try:
            with urllib.request.urlopen(READYZ, timeout=3) as r:
                if r.status == 200 and b"ready" in r.read():
                    return True
        except Exception:
            pass
        time.sleep(1)
    return False


def apply(clients: list[dict]) -> None:
    if not clients:
        raise Fail("нельзя оставить ноль клиентов")
    if len(clients) > MAX_SECRETS:
        raise Fail(f"MTProxy держит не больше {MAX_SECRETS} секретов")
    prof, env, dropin = render(clients)

    tmp_prof = PROFILES + ".check"
    write_atomic(tmp_prof, prof, 0o400, "root", "tproxy")
    chk = run(TP_BIN, "-config", TP_CONFIG, "-profiles-file", tmp_prof, "-check")
    os.unlink(tmp_prof)
    if chk.returncode != 0:
        raise Fail("tproxy-server -check: " + (chk.stderr or chk.stdout).strip()[:300])

    backup = {p: open(p, encoding="utf-8").read() for p in (PROFILES, MT_ENV, MT_DROPIN)}
    try:
        write_atomic(PROFILES, prof, 0o400, "root", "tproxy")
        write_atomic(MT_ENV, env, 0o640, "root", "mtproxy")
        write_atomic(MT_DROPIN, dropin, 0o600, "root", "root")
        run("systemctl", "daemon-reload")
        r1 = run("systemctl", "restart", "mtproxy")
        r2 = run("systemctl", "restart", "tproxy-server")
        if r1.returncode or r2.returncode or not ready():
            raise Fail("службы не поднялись после изменения")
    except Exception as ex:
        write_atomic(PROFILES, backup[PROFILES], 0o400, "root", "tproxy")
        write_atomic(MT_ENV, backup[MT_ENV], 0o640, "root", "mtproxy")
        write_atomic(MT_DROPIN, backup[MT_DROPIN], 0o600, "root", "root")
        run("systemctl", "daemon-reload")
        run("systemctl", "restart", "mtproxy")
        run("systemctl", "restart", "tproxy-server")
        raise Fail(f"{ex} — откат выполнен ({'ok' if ready() else 'СЛУЖБЫ НЕ ГОТОВЫ'})")


def view(c: dict) -> dict:
    exp = parse(c.get("expires"))
    return {"name": c["name"], "created": c.get("created"), "expires": c.get("expires"),
            "expired": bool(exp and exp <= now()), "admin": bool(c.get("admin")),
            "link": link(c["secret"])}


def find(clients: list[dict], name: str) -> dict:
    for c in clients:
        if c["name"] == name:
            return c
    raise Fail("клиент не найден")


def days_arg(s: str) -> int:
    if not re.fullmatch(r"\d{1,4}", s):
        raise Fail("срок — целое число дней 0..9999")
    return int(s)


def main(argv: list[str]) -> dict:
    if not argv:
        raise Fail("нет команды")
    cmd, args = argv[0], argv[1:]
    os.makedirs(STATE_DIR, mode=0o700, exist_ok=True)
    with open(LOCK, "w") as lk:
        fcntl.flock(lk, fcntl.LOCK_EX)
        clients = load_state()

        if cmd == "list" and not args:
            return {"ok": True, "max": MAX_SECRETS, "clients": [view(c) for c in clients]}

        if cmd == "add" and 1 <= len(args) <= 2:
            name = args[0]
            if not NAME_RE.match(name):
                raise Fail("имя: A-Z a-z 0-9 _ . - до 32 символов")
            if any(c["name"] == name for c in clients):
                raise Fail("такой клиент уже есть")
            days = days_arg(args[1]) if len(args) == 2 else 0
            c = {"name": name, "secret": secrets.token_hex(16), "created": iso(now()),
                 "expires": iso(now() + timedelta(days=days)) if days else None}
            new = clients + [c]
            apply(new)
            save_state(new)
            return {"ok": True, "client": view(c)}

        if cmd == "del" and len(args) == 1:
            c = find(clients, args[0])
            if c.get("admin"):
                raise Fail("основной (admin) секрет удалять нельзя")
            new = [x for x in clients if x is not c]
            apply(new)
            save_state(new)
            return {"ok": True, "deleted": c["name"]}

        if cmd == "extend" and len(args) == 2:
            c = find(clients, args[0])
            days = days_arg(args[1])
            if days == 0:
                c["expires"] = None
            else:
                base = max(now(), parse(c.get("expires")) or now())
                c["expires"] = iso(base + timedelta(days=days))
            save_state(clients)          # секреты не меняются — перезапуск не нужен
            return {"ok": True, "client": view(c)}

        if cmd == "expire" and not args:
            gone = [c["name"] for c in clients if not c.get("admin")
                    and parse(c.get("expires")) and parse(c["expires"]) <= now()]
            if gone:
                new = [c for c in clients if c["name"] not in gone]
                apply(new)
                save_state(new)
            return {"ok": True, "deleted": gone}

        if cmd == "apply" and not args:
            apply(clients)
            save_state(clients)
            return {"ok": True, "count": len(clients)}

    raise Fail("неизвестная команда или аргументы")


if __name__ == "__main__":
    if os.geteuid() != 0:
        print(json.dumps({"ok": False, "error": "нужен root"}, ensure_ascii=False))
        sys.exit(1)
    orig = os.environ.get("SSH_ORIGINAL_COMMAND")
    if os.environ.get("TGWP_STDIN") == "1":      # tgwp-clients@.service (unix socket, Accept=yes)
        orig = sys.stdin.readline(512)
    argv = orig.split() if orig is not None else sys.argv[1:]
    if argv and argv[0] == "tgwp-clients":
        argv = argv[1:]
    try:
        res = main(argv)
        code = 0
    except Fail as ex:
        res, code = {"ok": False, "error": str(ex)}, 1
    except Exception as ex:  # noqa: BLE001
        res, code = {"ok": False, "error": f"{type(ex).__name__}: {ex}"[:300]}, 2
    print(json.dumps(res, ensure_ascii=False))
    sys.exit(code)
__END_WRITE_TGWP_CLIENTS__
}
write_unit_tgwp_expire_service() { cat <<'__END_WRITE_UNIT_TGWP_EXPIRE_SERVICE__'
[Unit]
Description=tgwp-clients: удалить истёкших клиентов WEB-прокси
After=tproxy-server.service mtproxy.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/tgwp-clients expire
__END_WRITE_UNIT_TGWP_EXPIRE_SERVICE__
}
write_unit_tgwp_expire_timer() { cat <<'__END_WRITE_UNIT_TGWP_EXPIRE_TIMER__'
[Unit]
Description=tgwp-clients: проверка сроков раз в час

[Timer]
OnCalendar=hourly
RandomizedDelaySec=120
Persistent=true

[Install]
WantedBy=timers.target
__END_WRITE_UNIT_TGWP_EXPIRE_TIMER__
}
write_unit_tgwp_socket() { cat <<'__END_WRITE_UNIT_TGWP_SOCKET__'
[Unit]
Description=tgwp-clients: локальный сокет для бота управления

[Socket]
ListenStream=/run/tgwp-clients.sock
Accept=yes
SocketUser=root
SocketGroup=__BOT_GROUP__
SocketMode=0660
MaxConnections=4

[Install]
WantedBy=sockets.target
__END_WRITE_UNIT_TGWP_SOCKET__
}
write_unit_tgwp_conn() { cat <<'__END_WRITE_UNIT_TGWP_CONN__'
[Unit]
Description=tgwp-clients: запрос бота

[Service]
Type=oneshot
Environment=TGWP_STDIN=1
ExecStart=/usr/local/sbin/tgwp-clients
StandardInput=socket
StandardOutput=socket
StandardError=journal
TimeoutStartSec=120
__END_WRITE_UNIT_TGWP_CONN__
}
# ───────────── Evgen4ik Proxy — main installer logic (bundled by build.sh) ─────────────
set -Eeuo pipefail
umask 027
export LC_ALL=C.UTF-8 DEBIAN_FRONTEND=noninteractive

EP_VERSION="1.0"
LOG=/var/log/evgen4ik-proxy-install.log

# tg-webproxy (DigneZzZ, GPL-3.0) — pinned to a reviewed version
TGWP_COMMIT="16946be115857fc40598a123fb8f9eb91da63309"          # 1.4.1
TGWP_SHA256="69cb5f3da8c1d27fecdaf41bea62c3941308c1838248a9e944b9c5a35806fca1"
TGWP_UPSTREAM_REF="c8adb8b7c6b7fc46c12ae3acb68be9070c26a8e8"     # telegramdesktop/tproxy-server

# telemt — pinned binary
TELEMT_VERSION="${TELEMT_VERSION:-3.5.17}"
# binary from telemt-x86_64-linux-gnu.tar.gz (GitHub digest of the tgz: 0570762d…).
declare -A PINNED_SHA=( ["3.5.17-x86_64"]="e8ff277bbb8ec4676d6264e593fe2a0d255facec8f1cb305e357a3859198ffd4" )

# answers (can be preset via environment for an unattended run)
PROXY="${PROXY:-}"                 # telemt | web | both
BOT="${BOT:-}"                     # 1 | 0
DOMAIN="${DOMAIN:-}"
EMAIL="${EMAIL:-}"
BOT_TOKEN="${BOT_TOKEN:-}"
ADMIN_IDS="${ADMIN_IDS:-}"
TELEMT_PORT="${TELEMT_PORT:-}"
TLS_DOMAIN="${TLS_DOMAIN:-www.microsoft.com}"
FIRST_USER="${FIRST_USER:-hello}"
YES="${YES:-0}"
RECONFIGURE_BOT="${RECONFIGURE_BOT:-0}"

usage() { cat <<U
Evgen4ik Proxy $EP_VERSION — Telegram-прокси (MTProxy/telemt и/или WEB-прокси) + бот управления.
Запуск:  bash evgen4ik-proxy-install.sh [--reconfigure-bot]

Без вопросов (всё через переменные окружения):
  PROXY=telemt|web|both  BOT=1|0  DOMAIN=…  EMAIL=…  BOT_TOKEN=…  ADMIN_IDS=…
  TELEMT_PORT=… (по умолчанию 443, при PROXY=both — 8443)  TLS_DOMAIN=…  YES=1
Повторный запуск безопасен: клиенты и настройки сохраняются.
U
}
while [ $# -gt 0 ]; do case "$1" in
  --reconfigure-bot) RECONFIGURE_BOT=1; shift;;
  -h|--help) usage; exit 0;;
  *) echo "Неизвестный параметр: $1"; usage; exit 1;;
esac; done

# ───────────── UI ─────────────
if [ -t 1 ]; then C_G=$'\e[32m'; C_R=$'\e[31m'; C_Y=$'\e[33m'; C_C=$'\e[36m'; C_B=$'\e[1m'; C_0=$'\e[0m'
else C_G=; C_R=; C_Y=; C_C=; C_B=; C_0=; fi
STEP=0
header() {
  # no right border: emoji/Cyrillic widths differ between terminals and would break it
  printf '%s\n' "${C_C}╭──────────────────────────────────────────" \
                "│  ⚡ Evgen4ik Proxy  ·  v${EP_VERSION}" \
                "│  Telegram-прокси + бот управления" \
                "╰──────────────────────────────────────────${C_0}"
}
step() { STEP=$((STEP + 1)); printf '\n%s[%d] %s%s\n' "$C_B" "$STEP" "$1" "$C_0"; }
ok()   { printf '  %s✅%s %s\n' "$C_G" "$C_0" "$*"; }
info() { printf '  %s\n' "$*"; }
warn() { printf '  %s⚠️  %s%s\n' "$C_Y" "$*" "$C_0"; }
die()  { printf '\n  %s❌ %s%s\n' "$C_R" "$*" "$C_0" >&2; exit 1; }
HAS_TTY=0; { [ -r /dev/tty ] && : </dev/tty; } 2>/dev/null && HAS_TTY=1
ask() { # ask VAR "prompt" [default] [secret]
  local __v="" __def="${3:-}"
  [ "$HAS_TTY" = 1 ] || die "Нет терминала для вопроса «$2». Задайте ответ переменной окружения (см. --help)."
  if [ "${4:-}" = secret ]; then read -rsp "  $2: " __v </dev/tty; echo >/dev/tty
  else read -rp "  $2${__def:+ [$__def]}: " __v </dev/tty; fi
  printf -v "$1" '%s' "${__v:-$__def}"
}
yesno() { # yesno "prompt" default(y|n) -> 0 = yes
  local a; [ "$YES" = 1 ] && return 0
  ask a "$1 [$( [ "$2" = y ] && echo Y/n || echo y/N )]" ""
  a="${a:-$2}"; [[ "$a" =~ ^[YyДд] ]]
}
run() { # run "title" function — output goes to $LOG, one status line on screen
  local t0=$SECONDS title="$1" rc; shift
  printf '  ⏳ %s…' "$title"
  { echo; echo "===== $(date '+%F %T') $title"; } >>"$LOG"
  # subshell outside an if-condition, so `set -e` really stops the step on the first error
  set +e; ( set -e; "$@" ) >>"$LOG" 2>&1; rc=$?; set -e
  if [ "$rc" = 0 ]; then
    printf '\r  %s✅%s %-40s %4ss\n' "$C_G" "$C_0" "$title" "$((SECONDS - t0))"
  else
    printf '\r  %s❌%s %-40s %4ss\n' "$C_R" "$C_0" "$title" "$((SECONDS - t0))"
    echo; info "Последние строки журнала ($LOG):"; tail -n 25 "$LOG" | sed 's/^/    /'
    echo; info "Резервная копия прежнего состояния: ${BK:-нет}"
    exit 1
  fi
}
in_list() { [[ " $2 " == *" $1 "* ]]; }

# ───────────── checks ─────────────
header
[ "$(id -u)" = 0 ] || die "Запустите от root."
: >>"$LOG"; chmod 600 "$LOG"
TS=$(date +%Y%m%d-%H%M%S)

step "Проверка сервера"
command -v systemctl >/dev/null || die "Нужен systemd."
. /etc/os-release
ARCH=$(uname -m)
[ "$ARCH" = x86_64 ] || die "Нужен x86_64, а здесь $ARCH."
case "${ID:-}-${VERSION_ID:-}" in
  ubuntu-22.04|ubuntu-24.04|ubuntu-2[5-9]*|debian-12|debian-1[3-9]) ok "root, ${PRETTY_NAME}, $ARCH, systemd";;
  *) warn "Проверено на Ubuntu 22.04/24.04 и Debian 12+, здесь ${PRETTY_NAME:-неизвестно}";;
esac
MEM=$(awk '/MemTotal/{printf "%.1f", $2/1048576}' /proc/meminfo)
DISK=$(df -BG --output=avail / | tail -1 | tr -dc 0-9)
ok "Память ${MEM} ГБ, диск ${DISK} ГБ свободно"
[ "${DISK:-0}" -ge 3 ] || die "Нужно хотя бы 3 ГБ свободного места."
apt-get install -y -qq curl ca-certificates >/dev/null 2>&1 || true
PUBIP=""
for s in https://ipv4.icanhazip.com https://api.ipify.org https://ifconfig.me/ip; do
  PUBIP=$(curl -4 -fsS --max-time 8 "$s" 2>/dev/null | tr -dc '0-9.') && [ -n "$PUBIP" ] && break
done
[ -n "$PUBIP" ] && ok "Публичный IPv4: $PUBIP" || die "Не удалось определить публичный IPv4."
tg_ok=0
for ip in 149.154.175.50 149.154.167.51 149.154.175.100 149.154.167.91 91.108.56.130; do
  timeout 5 bash -c "</dev/tcp/$ip/443" 2>/dev/null && tg_ok=$((tg_ok + 1))
done
core=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 https://core.telegram.org || true)
if [ "$tg_ok" -ge 2 ] && [ "$core" = 200 ]; then ok "Telegram доступен (DC $tg_ok/5, core.telegram.org)"
else die "Telegram с этого сервера недоступен (DC $tg_ok/5, core.telegram.org: ${core:-нет ответа}). Нужен другой сервер (часто так на хостингах в РФ)."; fi

# ───────────── choices ─────────────
step "Что ставим?"
if [ -z "$PROXY" ]; then
  info "1) MTProxy (telemt, Fake-TLS)            — работает везде, iOS тоже"
  info "2) WEB-прокси (tg-webproxy, свой домен)  — выглядит как обычный сайт"
  info "3) Оба"
  ask c "Выбор" 1
  case "$c" in 1) PROXY=telemt;; 2) PROXY=web;; 3) PROXY=both;; *) die "Нужно 1, 2 или 3.";; esac
fi
in_list "$PROXY" "telemt web both" || die "PROXY должен быть telemt, web или both."
WANT_TELEMT=0; WANT_WEB=0
[ "$PROXY" = telemt ] || [ "$PROXY" = both ] && WANT_TELEMT=1
[ "$PROXY" = web ] || [ "$PROXY" = both ] && WANT_WEB=1
if [ -z "$BOT" ]; then yesno "Бот для управления клиентами?" y && BOT=1 || BOT=0; fi
ok "Выбрано: $(case $PROXY in telemt) echo MTProxy;; web) echo WEB-прокси;; both) echo "MTProxy + WEB-прокси";; esac)$([ "$BOT" = 1 ] && echo ' + бот')"

port_busy() { # port_busy PORT allowed-process-regex
  ss -Htlnp "sport = :$1" 2>/dev/null | grep -vE "$2" | grep -q .
}
if [ "$WANT_TELEMT" = 1 ]; then
  [ -n "$TELEMT_PORT" ] || TELEMT_PORT=$([ "$WANT_WEB" = 1 ] && echo 8443 || echo 443)
  [[ "$TELEMT_PORT" =~ ^[0-9]{2,5}$ ]] || die "TELEMT_PORT должен быть числом."
  [ "$WANT_WEB" = 1 ] && [ "$TELEMT_PORT" = 443 ] && die "443 занимает WEB-прокси — выберите для telemt другой порт (TELEMT_PORT)."
  [ "$WANT_WEB" = 1 ] && warn "telemt будет на порту $TELEMT_PORT: 443 занят WEB-прокси, маскировка telemt хуже"
  port_busy "$TELEMT_PORT" '"telemt"' && die "Порт $TELEMT_PORT занят: $(ss -Htlnp "sport = :$TELEMT_PORT" | head -1)"
fi
if [ "$WANT_WEB" = 1 ]; then
  for p in 80 443; do
    port_busy "$p" '"caddy"' && die "Порт $p занят: $(ss -Htlnp "sport = :$p" | head -1)"
  done
  ok "Порты 80, 443 свободны"
fi

if [ "$WANT_WEB" = 1 ]; then
  step "Настройки WEB-прокси"
  PREV_HOST=$(sed -nE 's/^HOSTNAME="?([^"]*)"?/\1/p' /opt/tgwebproxy/info.env 2>/dev/null || true)
  PREV_EMAIL=$(sed -nE 's/^EMAIL="?([^"]*)"?/\1/p' /opt/tgwebproxy/info.env 2>/dev/null || true)
  while :; do
    [ -n "$DOMAIN" ] || ask DOMAIN "Домен (A-запись на $PUBIP, без Cloudflare-прокси)" "$PREV_HOST"
    DOMAIN=$(echo "$DOMAIN" | tr 'A-Z' 'a-z')
    if [[ ! "$DOMAIN" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,}$ ]]; then
      warn "Некорректный домен"; DOMAIN=""; [ "$HAS_TTY" = 1 ] && continue; die "DOMAIN некорректен."; fi
    ips=$(getent ahostsv4 "$DOMAIN" 2>/dev/null | awk '{print $1}' | sort -u | tr '\n' ' ')
    if in_list "$PUBIP" "$ips"; then ok "$DOMAIN → $PUBIP"; break; fi
    warn "$DOMAIN указывает на: ${ips:-ничего}. Нужна A-запись на $PUBIP (DNS-only, без CDN)."
    DOMAIN=""; [ "$HAS_TTY" = 1 ] || die "DNS домена не указывает на этот сервер."
  done
  while :; do
    [ -n "$EMAIL" ] || ask EMAIL "Почта для Let's Encrypt" "$PREV_EMAIL"
    [[ "$EMAIL" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[a-z]{2,}$ ]] && break
    warn "Некорректная почта"; EMAIL=""; [ "$HAS_TTY" = 1 ] || die "EMAIL некорректен."
  done
fi

BOT_USERNAME=""; KEEP_BOT_ENV=0
TG_ERR=""; TG_USER=""
tg_getme() { # sets TG_USER (bot username) or TG_ERR (reason); token never appears in argv
  local r; TG_USER=""; TG_ERR=""
  r=$(printf 'url = "https://api.telegram.org/bot%s/getMe"\n' "$1" | curl -s --max-time 10 -K - 2>/dev/null) || r=""
  if [ -z "$r" ]; then TG_ERR="нет связи с api.telegram.org"; return 0; fi
  TG_USER=$(printf '%s' "$r" | sed -nE 's/.*"username":"([^"]+)".*/\1/p')
  TG_ERR=$(printf '%s' "$r" | sed -nE 's/.*"description":"([^"]+)".*/\1/p')
}
clean_token() { # drops bracketed-paste markers, spaces, CR and anything not allowed in a token
  printf '%s' "$1" | sed -e 's/\x1b\[20[01]~//g' | tr -cd '0-9A-Za-z:_-'
}
mask_token() { local t="$1"; [ ${#t} -gt 12 ] && printf '%s…%s (%d симв.)' "${t:0:6}" "${t: -3}" ${#t} || printf '%d симв' ${#t}; }
if [ "$BOT" = 1 ]; then
  step "Настройки бота"
  ENVF=/opt/mtproto-bot/.env
  if [ -f "$ENVF" ] && [ "$RECONFIGURE_BOT" != 1 ] && [ -z "$BOT_TOKEN" ]; then
    old_tok=$(sed -nE 's/^BOT_TOKEN=//p' "$ENVF")
    tg_getme "$old_tok"; BOT_USERNAME=$TG_USER
    if yesno "Бот уже настроен (@${BOT_USERNAME:-?}). Оставить его токен и админов?" y; then KEEP_BOT_ENV=1; fi
  fi
  if [ "$KEEP_BOT_ENV" = 0 ]; then
    while :; do
      [ -n "$BOT_TOKEN" ] || ask BOT_TOKEN "Токен бота от @BotFather (вставьте; символы не отображаются)" "" secret
      BOT_TOKEN=$(clean_token "$BOT_TOKEN")
      if [ -z "$BOT_TOKEN" ]; then
        warn "Пусто: ничего не вставилось. В MobaXterm/PuTTY вставка — правой кнопкой мыши или Shift+Insert"
      elif [[ ! "$BOT_TOKEN" =~ ^[0-9]{6,12}:[A-Za-z0-9_-]{30,}$ ]]; then
        warn "Не похоже на токен: получено $(mask_token "$BOT_TOKEN"), нужен вид 1234567890:AAH… целиком"
      else
        tg_getme "$BOT_TOKEN"; BOT_USERNAME=$TG_USER
        if [ -n "$BOT_USERNAME" ]; then ok "Бот @$BOT_USERNAME найден ($(mask_token "$BOT_TOKEN"))"; break; fi
        warn "Telegram не принял токен $(mask_token "$BOT_TOKEN"): ${TG_ERR:-неизвестная ошибка}"
        [ "$TG_ERR" = Unauthorized ] && info "Токен неверный или отозван — скопируйте его заново из @BotFather (/mybots → бот → API Token)"
      fi
      BOT_TOKEN=""
      [ "$HAS_TTY" = 1 ] || die "BOT_TOKEN не принят."
    done
    while :; do
      [ -n "$ADMIN_IDS" ] || ask ADMIN_IDS "Ваш Telegram ID (узнать: @userinfobot), можно несколько через запятую"
      ADMIN_IDS=$(echo "$ADMIN_IDS" | tr -s ' ;' ',,' | tr -cd '0-9,' | sed 's/^,*//;s/,*$//')
      [[ "$ADMIN_IDS" =~ ^[0-9]{4,15}(,[0-9]{4,15})*$ ]] && break
      warn "Нужны числовые ID"; ADMIN_IDS=""; [ "$HAS_TTY" = 1 ] || die "ADMIN_IDS некорректен."
    done
  fi
fi

UFW_ACTIVE=0; ufw status 2>/dev/null | grep -q '^Status: active' && UFW_ACTIVE=1
step "Проверьте перед установкой"
{
  [ "$WANT_TELEMT" = 1 ] && echo "MTProxy      telemt $TELEMT_VERSION, порт $TELEMT_PORT, маска $TLS_DOMAIN"
  [ "$WANT_WEB" = 1 ]    && echo "WEB-прокси   $DOMAIN  (:80, :443), tg-webproxy 1.4.1"
  [ "$BOT" = 1 ]         && echo "Бот          @${BOT_USERNAME:-?}$([ "$KEEP_BOT_ENV" = 1 ] && echo ' (настройки сохраняются)' || echo ", админ $ADMIN_IDS")"
  if [ "$UFW_ACTIVE" = 1 ]; then
    fw="22"; [ "$WANT_WEB" = 1 ] && fw="$fw, 80, 443"; [ "$WANT_TELEMT" = 1 ] && fw="$fw, $TELEMT_PORT"
    echo "Firewall     ufw: откроются $fw/tcp"
  else echo "Firewall     ufw выключен — не трогаю"; fi
} | sed 's/^/  │ /'
yesno "Начать установку?" n || { info "Отменено, ничего не изменено."; exit 0; }

# ───────────── install ─────────────
step "Установка"
BK=/root/evgen4ik-backup-$TS
do_backup() {
  mkdir -p "$BK"; chmod 700 "$BK"
  local p
  for p in /etc/telemt /opt/mtproto-bot/.env /opt/mtproto-bot/bot.py /etc/systemd/system/telemt.service \
           /etc/systemd/system/mtproto-bot.service /usr/bin/telemt /etc/tproxy-server /etc/mtproxy \
           /etc/systemd/system/mtproxy.service.d /etc/tgwp-clients /opt/tgwebproxy/info.env /etc/caddy/Caddyfile; do
    [ -e "$p" ] && cp -a --parents "$p" "$BK/" || true
  done
}
do_packages() {
  apt-get update -qq
  apt-get install -y -qq curl ca-certificates openssl tar python3 python3-venv iproute2
}
run "Резервная копия ($BK)" do_backup
run "Пакеты" do_packages

# ── telemt ──
API_AUTH=""; API_LISTEN="127.0.0.1:9091"
do_telemt() {
  id telemt >/dev/null 2>&1 || useradd --system --home-dir /opt/telemt --shell /usr/sbin/nologin telemt
  local cur; cur=$(/usr/bin/telemt --version 2>/dev/null | awk '{print $2}' || true)
  if [ "$cur" != "$TELEMT_VERSION" ]; then
    local t bin got exp ok=0 tag; t=$(mktemp -d)
    for tag in "$TELEMT_VERSION" "v$TELEMT_VERSION"; do
      curl -fsSL --retry 3 -o "$t/t.tgz" "https://github.com/telemt/telemt/releases/download/$tag/telemt-$ARCH-linux-gnu.tar.gz" && { ok=1; break; }
    done
    [ $ok = 1 ] || { echo "download failed"; return 1; }
    tar -xzf "$t/t.tgz" -C "$t"
    bin=$(find "$t" -type f -name telemt | head -1); [ -n "$bin" ] || return 1
    got=$(sha256sum "$bin" | awk '{print $1}'); exp="${PINNED_SHA[$TELEMT_VERSION-$ARCH]:-}"
    if [ -n "$exp" ]; then [ "$got" = "$exp" ] || { echo "SHA-256 mismatch: $got != $exp"; return 1; }
    else echo "WARNING: no pinned SHA-256 for $TELEMT_VERSION, got $got"; fi
    install -m 0755 -o root -g root "$bin" /usr/bin/telemt; rm -rf "$t"
  fi
  install -d -m 0750 -o telemt -g telemt /etc/telemt /opt/telemt
  local cfg=/etc/telemt/telemt.toml
  if [ ! -f "$cfg" ]; then
    write_template_telemt | sed -e "s/__PORT__/$TELEMT_PORT/" -e "s/__API_TOKEN__/$(openssl rand -hex 24)/" \
      -e "s/__TLS_DOMAIN__/$TLS_DOMAIN/" -e "s/__FIRST_USER__/$FIRST_USER/" -e "s/__FIRST_SECRET__/$(openssl rand -hex 16)/" > "$cfg"
  else
    sed -i -E "/^\[server\]/,/^\[/ s/^port *= *[0-9]+/port = $TELEMT_PORT/" "$cfg"
  fi
  chown telemt:telemt "$cfg"; chmod 0640 "$cfg"
  write_unit_telemt > /etc/systemd/system/telemt.service
  systemctl daemon-reload; systemctl enable -q telemt; systemctl restart telemt
  sleep 3; systemctl is-active -q telemt || { journalctl -u telemt -n 30 --no-pager; return 1; }
}
if [ "$WANT_TELEMT" = 1 ]; then
  run "MTProxy (telemt $TELEMT_VERSION)" do_telemt
  API_AUTH=$(sed -nE 's/^[[:space:]]*auth_header[[:space:]]*=[[:space:]]*"(.*)"/\1/p' /etc/telemt/telemt.toml | head -1)
  l=$(awk '/^\[server.api\]/{f=1;next} /^\[/{f=0} f && /^[[:space:]]*listen/{gsub(/.*= *"|"/,"");print;exit}' /etc/telemt/telemt.toml)
  API_LISTEN=${l:-127.0.0.1:9091}
fi

# ── WEB proxy ──
do_tgwp() {
  local d; d=$(mktemp -d)
  curl -fsSL --retry 3 -o "$d/tg-webproxy.sh" "https://raw.githubusercontent.com/DigneZzZ/tg-webproxy/$TGWP_COMMIT/tg-webproxy.sh"
  echo "$TGWP_SHA256  $d/tg-webproxy.sh" | sha256sum -c - || return 1
  # setsid: no controlling tty -> tg-webproxy takes all answers from the TGWP_* variables
  HOME=/root TGWP_YES=1 TGWP_HOSTNAME="$DOMAIN" TGWP_EMAIL="$EMAIL" TGWP_REF="$TGWP_UPSTREAM_REF" \
    TGWP_NO_UPDATE_CHECK=1 setsid -w bash "$d/tg-webproxy.sh" </dev/null
  rm -rf "$d"
  systemctl is-active -q caddy tproxy-server mtproxy
}
do_tgwp_clients() {
  write_tgwp_clients > /usr/local/sbin/tgwp-clients; chmod 0700 /usr/local/sbin/tgwp-clients
  write_unit_tgwp_expire_service > /etc/systemd/system/tgwp-clients-expire.service
  write_unit_tgwp_expire_timer   > /etc/systemd/system/tgwp-clients-expire.timer
  chmod 0644 /etc/systemd/system/tgwp-clients-expire.*
  systemctl daemon-reload; systemctl enable -q --now tgwp-clients-expire.timer
  # reinstalling tg-webproxy may reset profiles.json to one secret — restore our clients
  if [ -f /etc/tgwp-clients/clients.json ]; then /usr/local/sbin/tgwp-clients apply; fi
  /usr/local/sbin/tgwp-clients list >/dev/null
}
if [ "$WANT_WEB" = 1 ]; then
  run "WEB-прокси (сборка Go и MTProxy, 3–5 мин)" do_tgwp
  run "Клиенты WEB-прокси + таймер сроков" do_tgwp_clients
fi

# ── bot ──
set_env() { # set_env FILE KEY VALUE (empty VALUE removes the key)
  sed -i "/^$2=/d" "$1"; [ -z "$3" ] || printf '%s=%s\n' "$2" "$3" >> "$1"
}
do_bot() {
  local D=/opt/mtproto-bot ENVF=/opt/mtproto-bot/.env
  id mtbot >/dev/null 2>&1 || useradd --system --home-dir "$D" --shell /usr/sbin/nologin mtbot
  install -d -m 0750 -o root -g mtbot "$D"
  write_bot_py > "$D/bot.py"; chown root:root "$D/bot.py"; chmod 0644 "$D/bot.py"
  write_requirements > "$D/requirements.txt"; chmod 0644 "$D/requirements.txt"
  [ -x "$D/venv/bin/python" ] || python3 -m venv "$D/venv"
  "$D/venv/bin/pip" install -q --upgrade pip
  "$D/venv/bin/pip" install -q -r "$D/requirements.txt"
  chmod -R go-w "$D/venv"; chmod -R o+rX "$D/venv"
  if [ "$KEEP_BOT_ENV" = 0 ]; then
    ( umask 077; printf 'BOT_TOKEN=%s\nADMIN_IDS=%s\n' "$BOT_TOKEN" "$ADMIN_IDS" > "$ENVF.new" ); mv "$ENVF.new" "$ENVF"
  fi
  if [ "$WANT_TELEMT" = 1 ]; then
    set_env "$ENVF" TELEMT_API "http://$API_LISTEN"; set_env "$ENVF" TELEMT_AUTH "$API_AUTH"
    set_env "$ENVF" PUBLIC_HOST "$PUBIP"
  fi
  if [ "$WANT_WEB" = 1 ]; then
    write_unit_tgwp_socket | sed "s/__BOT_GROUP__/mtbot/" > /etc/systemd/system/tgwp-clients.socket
    write_unit_tgwp_conn > /etc/systemd/system/tgwp-clients@.service
    chmod 0644 /etc/systemd/system/tgwp-clients.socket /etc/systemd/system/tgwp-clients@.service
    systemctl daemon-reload; systemctl enable -q --now tgwp-clients.socket
    set_env "$ENVF" WEBPROXY_SOCKET /run/tgwp-clients.sock
  fi
  chown root:mtbot "$ENVF"; chmod 0640 "$ENVF"
  write_unit_bot > /etc/systemd/system/mtproto-bot.service
  systemctl daemon-reload; systemctl enable -q mtproto-bot; systemctl restart mtproto-bot
  sleep 6; systemctl is-active -q mtproto-bot || { journalctl -u mtproto-bot -n 30 --no-pager; return 1; }
}
if [ "$BOT" = 1 ]; then run "Бот: venv, aiogram, служба" do_bot; fi

do_fw() {
  ufw allow 22/tcp comment "SSH"
  if [ "$WANT_WEB" = 1 ]; then ufw allow 80/tcp comment "WEB-proxy http"; ufw allow 443/tcp comment "WEB-proxy https"; fi
  if [ "$WANT_TELEMT" = 1 ]; then ufw allow "$TELEMT_PORT/tcp" comment "telemt"; fi
}
if [ "$UFW_ACTIVE" = 1 ]; then run "Firewall (ufw)" do_fw; fi

# ───────────── verify ─────────────
step "Проверка"
FAILS=0
chk() { if eval "$2" >/dev/null 2>&1; then ok "$1"; else printf '  %s❌%s %s\n' "$C_R" "$C_0" "$1"; FAILS=$((FAILS + 1)); fi; }
if [ "$WANT_TELEMT" = 1 ]; then
  chk "telemt работает, порт $TELEMT_PORT" "systemctl is-active -q telemt && ss -Htln 'sport = :$TELEMT_PORT' | grep -q ."
fi
if [ "$WANT_WEB" = 1 ]; then
  chk "caddy, tproxy-server, mtproxy — работают" "systemctl is-active -q caddy tproxy-server mtproxy"
  chk "relay readyz: ready" "curl -fsS --max-time 5 http://127.0.0.1:8081/readyz | grep -q ready"
  chk "https://$DOMAIN — сертификат и ответ 200" "curl -fsS -o /dev/null --max-time 15 --resolve $DOMAIN:443:127.0.0.1 https://$DOMAIN/"
fi
if [ "$BOT" = 1 ]; then
  chk "Бот запущен и подключился к Telegram" "systemctl is-active -q mtproto-bot && journalctl -u mtproto-bot --since '-2min' --no-pager | grep -q 'Run polling'"
fi

# ───────────── summary ─────────────
WEB_LINK=""; TELEMT_LINK=""
if [ "$WANT_WEB" = 1 ]; then
  WEB_LINK=$(/usr/local/sbin/tgwp-clients list 2>/dev/null | python3 -c 'import json,sys
d=json.load(sys.stdin); print(next((c["link"] for c in d.get("clients",[]) if c.get("admin")),""))' 2>/dev/null || true)
fi
if [ "$WANT_TELEMT" = 1 ] && [ -n "$API_AUTH" ]; then
  TELEMT_LINK=$(curl -fsS --max-time 5 -H "Authorization: $API_AUTH" "http://$API_LISTEN/v1/users" 2>/dev/null | python3 -c 'import json,sys
u=(json.load(sys.stdin).get("data") or [{}])[0]; l=(u.get("links") or {}).get("tls") or []
print(next((x for x in l if "server='"$PUBIP"'&" in x), l[0] if l else ""))' 2>/dev/null || true)
fi
echo
if [ "$FAILS" = 0 ]; then
  printf '%s\n' "${C_G}╭──────────────────────────────────────────" \
                "│  🎉 Evgen4ik Proxy — готово" \
                "╰──────────────────────────────────────────${C_0}"
else
  printf '%s\n' "${C_Y}╭──────────────────────────────────────────" \
                "│  ⚠️  Установлено, но есть ошибки проверки" \
                "╰──────────────────────────────────────────${C_0}"
  info "Журнал: $LOG"
fi
[ "$BOT" = 1 ] && { info "Откройте @${BOT_USERNAME:-ваш_бот} → /start"; info "Там: создать клиента, срок, ссылка."; echo; }
[ -n "$WEB_LINK" ] && { info "WEB-прокси, основная ссылка (для себя):"; info "$WEB_LINK"; echo; }
[ -n "$TELEMT_LINK" ] && { info "MTProxy, ссылка клиента «$FIRST_USER»:"; info "$TELEMT_LINK"; echo; }
info "Ссылки содержат секрет — не публикуйте их открыто."
mgmt=""; [ "$WANT_WEB" = 1 ] && mgmt="tgwebproxy · tgwp-clients list"; [ "$WANT_TELEMT" = 1 ] && mgmt="${mgmt:+$mgmt · }systemctl status telemt"
info "Управление на сервере: $mgmt"
info "Повторный запуск установщика безопасен (настройки сохранятся)."
info "Резервная копия прежнего состояния: $BK"
info "Журнал установки: $LOG"
[ "$FAILS" = 0 ]
