#!/bin/sh
# SPDX-FileCopyrightText: 2026 amurcanov
# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
#
# Совместимый алиас: скачивает закреплённый install.sh, проверяет его
# SHA-256 и передаёт управление ему. Ядро 2.5.3 и панель ставит сам install.sh;
# здесь только разбор аргументов и транспорт.
set -eu
umask 077

# >>> release-pins: generated from openwrt/release-pins.env (do not edit by hand)
CSQTT_INSTALL_SHA_PIN=771d1f7a85de6b3ad45a09ef427c12d1de67522d855c8565f21dd4cd3b6c66ec
# <<< release-pins

url=https://raw.githubusercontent.com/starkugz/csqtt-openwrt/73d57642a353f78fc5b7a4338ffe85ebf0be732f/install.sh
sha=$CSQTT_INSTALL_SHA_PIN

usage() {
    cat <<'EOF'
Использование: sh install-openwrt.sh [ОПЦИЯ] [--yes|-y] [--dry-run]
  (без опции), --menu   меню ядра 2.5.3 / панели CSQTT 3.0
  3.0                   установка только панели CSQTT 3.0 (ядро — через --menu)
  2.5                   прежний алиас установки только панели CSQTT 3.0
  -h, --help            эта справка
Остальные параметры передаются install.sh без изменений.
EOF
}

choice=${1:---menu}
[ "$#" -eq 0 ] || shift
case "$choice" in
    -h|--help) usage; exit 0 ;;
    --menu|3.0|2.5) ;;
    *)
        printf 'Неизвестный параметр: %s\n' "$choice" >&2
        usage >&2
        exit 2
        ;;
esac
case "$choice" in
    --menu) set -- install --menu "$@" ;;
    3.0|2.5) set -- install --set panel "$@" ;;
esac

work=$(mktemp -d) || exit 1
installer=$work/install.sh
trap 'rm -f "$installer"; rmdir "$work" 2>/dev/null || :' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

printf 'CSQTT — загрузка install.sh…\n' >&2
if command -v wget >/dev/null 2>&1 && wget -T 30 -qO "$installer" "$url" && [ -s "$installer" ]; then
    :
elif command -v curl >/dev/null 2>&1 &&
     curl -fLsS --connect-timeout 15 --max-time 60 -o "$installer" "$url" && [ -s "$installer" ]; then
    :
elif command -v uclient-fetch >/dev/null 2>&1 &&
     uclient-fetch -q -O "$installer" "$url" && [ -s "$installer" ]; then
    :
else
    rm -f "$installer"
    printf 'Не удалось скачать %s\n' "$url" >&2
    exit 1
fi
[ -s "$installer" ] || { printf 'Пустой ответ: %s\n' "$url" >&2; exit 1; }

printf '%s  %s\n' "$sha" "$installer" | sha256sum -c - >/dev/null ||
    { printf 'Не совпал SHA-256 %s\n' "$url" >&2; exit 1; }

sh "$installer" "$@"
exit $?
