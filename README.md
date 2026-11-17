# ⚡ Evgen4ik Proxy

Установщик Telegram-прокси одной командой: **MTProxy** (telemt, Fake-TLS) и/или **WEB-прокси**
(tg-webproxy — снаружи выглядит как обычный сайт) + **бот** для создания клиентов прямо в Telegram.

## Установка

На сервере, от root:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/koksik2022/evgen4ik-proxy/main/evgen4ik-proxy-install.sh)
```

Если `curl` нет:

```bash
bash <(wget -qO- https://raw.githubusercontent.com/koksik2022/evgen4ik-proxy/main/evgen4ik-proxy-install.sh)
```

Установщик сам всё проверит и задаст вопросы по шагам. До подтверждения «Начать установку?» на сервере ничего не меняется.

## Что нужно заранее

1. **VPS**: Ubuntu 22.04 / 24.04 или Debian 12+, x86_64, доступ root, от 1 ГБ памяти.
   С сервера должен быть доступ к Telegram — на многих хостингах в РФ его нет (установщик проверит).
2. **Бот** (если нужен): в Telegram @BotFather → `/newbot` → скопировать токен.
   Свой Telegram ID — у @userinfobot.
3. **Только для WEB-прокси**: свой домен с A-записью на IP сервера, **без** прокси Cloudflare (серое облако).
   MTProxy домен не нужен.

## Порядок

1. Проверка сервера (ОС, память, диск, IP, доступ к Telegram, свободные порты).
2. Выбор: **1** — MTProxy, **2** — WEB-прокси, **3** — оба; нужен ли бот.
3. Домен и почта (для WEB-прокси), токен бота и ваш Telegram ID.
4. Сводка → `y` → установка (1–5 минут) → проверка → ссылки.
5. В своём боте: `/start` → создать клиента → выбрать срок → отправить человеку ссылку.

**Токен вставляйте правой кнопкой мыши или Shift+Insert** — Ctrl+V в терминале не работает, символы не отображаются.

## Важно знать

| | MTProxy (telemt) | WEB-прокси |
|---|---|---|
| Нужен домен | нет | да |
| iOS | ✅ | ❌ пока нет |
| Лимит устройств, квота трафика | ✅ | ❌ |
| Клиентов | много | до 16 |

- Выбор «оба»: MTProxy на порту 8443 (443 занят WEB-прокси).
- Повторный запуск безопасен: клиенты и настройки сохраняются.
- Журнал: `/var/log/evgen4ik-proxy-install.log`, бэкап перед установкой: `/root/evgen4ik-backup-<время>/`.
- Ссылки клиентов содержат секрет — не публикуйте их открыто.

## Без вопросов

```bash
curl -fsSL -o evgen4ik-proxy-install.sh https://raw.githubusercontent.com/koksik2022/evgen4ik-proxy/main/evgen4ik-proxy-install.sh
PROXY=web BOT=1 DOMAIN=proxy.example.com EMAIL=me@example.com BOT_TOKEN=… ADMIN_IDS=123456789 YES=1 bash evgen4ik-proxy-install.sh
```

`PROXY=telemt|web|both`, `BOT=1|0`, `TELEMT_PORT`, `TLS_DOMAIN`, `YES=1`. Справка: `bash evgen4ik-proxy-install.sh --help`.

## Что внутри

Один файл без секретов: токены и секреты прокси генерируются или спрашиваются при установке.

- [telemt](https://github.com/telemt/telemt) — скачивается с GitHub, проверяется SHA-256.
- [tg-webproxy](https://github.com/DigneZzZ/tg-webproxy) (GPL-3.0) — скачивается закреплённая версия 1.4.1, проверяется SHA-256.
- Бот на aiogram 3, `tgwp-clients` — управление клиентами WEB-прокси (по секрету на клиента, сроки, автоудаление истёкших).
