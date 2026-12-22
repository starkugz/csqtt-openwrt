#!/bin/sh
# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

# >>> release-pins: generated from openwrt/release-pins.env (do not edit by hand)
base=https://raw.githubusercontent.com/starkugz/csqtt-openwrt/b70a0019eca09ae274d112cf77a642085da5e007
installer=router/install.sh
sha=542be47524e05ac006dc7d0d238522ee18ef0a2d59657162d9ad092e6bd4e35d
# <<< release-pins

install_csqtt() (
    set -eu
    umask 077
    if [ -f /etc/openwrt_release ]; then
        platform=OpenWrt
        case "${1:---menu}" in
            --menu) [ "$#" -eq 0 ] || shift; set -- install --menu "$@" ;;
            2.5|3.0) shift; set -- install --set panel "$@" ;;
            --release)
                [ "$#" -ge 2 ] || { printf 'Укажите выпуск: --release v2.5.3\n' >&2; exit 2; }
                release=$2
                shift 2
                case "$release" in
                    v2.5.3|2.5.3)
                        [ "$#" -gt 0 ] || set -- install --menu
                        ;;
                    *) printf 'Неизвестный выпуск: %s. Доступен v2.5.3.\n' "$release" >&2; exit 2 ;;
                esac
                ;;
            2.0) printf 'Панель 2.0 больше не поставляется. Используйте меню текущего выпуска.\n' >&2; exit 2 ;;
        esac
    else
        installer=server/install.sh
        sha=d9a68c3ad687d15ce3f9ec1320e75fda2b68392e9d3a885c1bcdfe73151a5e09
        platform=VPS
        [ "$#" -gt 0 ] || set -- --menu
    fi
    work=$(mktemp -d)
    trap 'rm -f "$work/installer.sh"; rmdir "$work"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    printf 'CSQTT — загрузка установщика %s…
' "$platform"
    if command -v wget >/dev/null 2>&1 &&
       wget -T 30 -qO "$work/installer.sh" "$base/$installer" &&
       [ -s "$work/installer.sh" ]; then
        :
    elif command -v curl >/dev/null 2>&1; then
        curl -fLsS --connect-timeout 15 --max-time 60 -o "$work/installer.sh" "$base/$installer"
    else
        printf 'Не удалось скачать установщик. Проверьте доступ к GitHub.
' >&2
        exit 1
    fi
    [ -s "$work/installer.sh" ] || { printf '%s\n' 'Установщик не скачан или пуст.' >&2; exit 1; }
    printf '%s  %s
' "$sha" "$work/installer.sh" | sha256sum -c -
    if [ -t 0 ]; then
        sh "$work/installer.sh" "$@"
    elif ( : </dev/tty ) 2>/dev/null; then
        sh "$work/installer.sh" "$@" </dev/tty
    else
        sh "$work/installer.sh" "$@"
    fi
)
install_csqtt "$@"
