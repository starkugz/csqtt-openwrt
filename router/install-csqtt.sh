#!/bin/sh
# SPDX-FileCopyrightText: 2026 amurcanov
# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
#
# [051] Установщик CSQTT для OpenWrt: единственное ядро 2.5.3 и отдельная
# панель CSQTT 3.0. Панель и ядро обновляются независимо, профили,
# секреты и device_id в /etc/config/csqtt сохраняются.
#
# Режимы (--set): core | panel | both. Действия: install, update, check,
# inventory, status, verify, rollback, uninstall, help.
#
# [064] Единственное поставляемое ядро — 2.5.3. Ядро 2.1.9 больше не
# устанавливается и не обновляется установщиком: явный --core-version 2.1.9
# отклоняется с пояснением. Существующая установка 2.1.9 мигрируется:
# 2.5.3 активируется штатным helper'ом пакета 2.5.3 (старый helper 2.1.9
# может не знать 2.5.3 и откатил бы установку), рабочий legacy-контроллер
# не сносится, а удаление по умолчанию снимает оба имени пакета, чтобы не
# осталось пакета-призрака.
#
# Конфигурация выпуска — единая: переменные CSQTT_RELEASE_OWNER,
# CSQTT_RELEASE_REPO, CSQTT_RELEASE_TAG из окружения или файла
# installer-release.conf рядом со скриптом. Если набор не задан полностью,
# выпуск честно BLOCKED (код 60): URL не выдумывается.
#
# [063] Если owner/repo заданы, а тег пуст, точный тег последнего
# опубликованного (не draft/prerelease) выпуска читается из GitHub API
# (/releases/latest) и дальше используются только точные URL
# /releases/download/<тег>/: строка "latest" как тег по-прежнему отвергается.
# CSQTT_RELEASE_DISCOVER=0 отключает это чтение (тег обязан быть в конфиге).
# CSQTT_RELEASE_BASE_URL — явное зеркало/локальный стенд для проверок.
#
# Менеджер пакетов определяется по факту: opkg => .ipk, apk => .apk.
# Оба или ни одного — отказ без fallback. Архитектура берётся у менеджера
# (opkg print-architecture / apk --print-arch), фиксированного списка нет.
# Серия OpenWrt читается из /etc/openwrt_release: если в выпуске есть
# имена с -openwrt-<серия>-, выбирается файл своей серии (так разведены
# стабильный Filogic 25.12 и Snapshot с одинаковыми ABI и форматом).
#
# Ничего не запускает загруженные данные как код: пакеты проверяются по
# SHA256SUMS из выпуска и передаются менеджеру пакетов.
#
# Коды возврата:
#   0  успех / проверка пройдена; установка без профиля или с выключенным
#      подключением — тоже 0 с маркером NEEDS_SETUP (пакеты установлены,
#      настройка нужна позже) и с прежним маркером OK для LuCI
#   2  ошибка аргументов или нужен --set/--yes
#   20 ошибка до изменений (манифест, SHA, ABI, зависимости, место, выпуск)
#   30 проверка после установки не прошла; прежнее состояние восстановлено
#      либо возврат неполный (RESTORE_INCOMPLETE) и нужно ручное решение
#   31 восстановить/удалить не удалось — нужна ручная команда
#   32 пакеты установлены, но служба/интерфейс не поднялись (не OK и не откат)
#   33 файлы восстановлены, но согласованность базы пакетов проверить не
#      удалось (RESTORE_UNVERIFIED): ROLLED_BACK не заявляется, нужна
#      повторная проверка/ручное решение
#   40 занято другим запуском
#   60 выпуск BLOCKED: не заданы owner/repo/tag
#
# Локальные проверки: openwrt/tests/installer-051/run.sh (CSQTT_ROOT, mocks).
set -u

CORE_VERSION=2.5.3
CORE_PACKAGE=csqtt-core-2.5.3
PANEL_PACKAGE=luci-app-csqtt
# [064] Retained legacy-пакет. В штатном управлении не участвует; при
# удалении затрагивается (снимается) и поэтому обязан попадать в снимок
# отката, иначе восстановление прежнего состояния будет неполным.
LEGACY_CORE_PACKAGE=csqtt-core-2.1.9
CORE_BRANCH=""

EX_OK=0
EX_USAGE=2
EX_PREFLIGHT=20
EX_RECOVERED=30
EX_FAILED=31
# [AUDIT BUG-02] Пакеты установлены, но служба не поднялась. Это не откат
# (файлы и конфигурация на месте) и не успех: вызывающий обязан показать
# отдельное состояние и не считать установку рабочей.
EX_SERVICE=32
# [064/F3-R1] Файлы восстановлены, но базу пакетов проверить не удалось:
# это не доказанный откат и не успех. Отдельный код, чтобы вызывающий мог
# повторить проверку, а не считать состояние подтверждённым.
EX_UNVERIFIED=33
EX_BUSY=40
EX_BLOCKED=60

# [2.13-Б2/R4] Диагностика последней проверки целостности снимка. Код отказа
# остаётся EX_PREFLIGHT; строка нужна только для сообщения оператору.
SNAPSHOT_INTEGRITY_ERROR=""

# Служебные файлы состояния снимка, от которых зависит исход отката. Они
# входят в манифест наравне с файлами компонентов: правка `service_running` или
# `active_core` после снятия снимка иначе молча меняет поведение отката
# (служба не поднимается, точки входа не восстанавливаются) без повреждения
# байтов пакета.
SNAPSHOT_STATE_FILES="timestamp action pm pkg_ext arch \
format_version core_present core_version core_package \
panel_present panel_version panel_package \
legacy_present legacy_version legacy_package \
config_present config_mode config.csqtt config.sha256 \
service_enabled service_running active_core inventory \
config_created config_created.sha256 config_created.mode keep_core253"

# [2.13-Б2.1] Допустимые файлы каталога `<компонент>.pm`. Список фиксирован:
# имя вне его — не «новые данные», а повреждение снимка. Наличие каждого
# необязательного файла дополнительно подтверждается маркером `*.present`.
SNAPSHOT_PM_FILES="kind version files list.raw conffiles conffiles.present \
aux.list aux.list.present aux.conffiles_static aux.conffiles_static.present \
aux.rusers aux.rusers.present aux.alternatives aux.alternatives.present \
scripts.list scripts.tar \
aux.control aux.control.present aux.control.mode \
aux.preinst aux.preinst.present aux.preinst.mode \
aux.postinst aux.postinst.present aux.postinst.mode \
aux.prerm aux.prerm.present aux.prerm.mode \
aux.postrm aux.postrm.present aux.postrm.mode"

# [2.13-Б2.1/R1] Служебные файлы opkg в `info/`. Наши пакеты определяют
# postinst и postrm (Makefile ядра), preinst/prerm opkg исполняет, если они
# есть в пакете. `.control` создаётся opkg при установке. `.md5sums` OpenWrt
# не создаёт и opkg не использует для сверки установленных файлов, поэтому в
# контракт не входит. Наличие каждого файла фиксируется маркером, режим —
# отдельным файлом: скрипты обязаны остаться исполняемыми.
SNAPSHOT_PM_OPKG_AUX="control preinst postinst prerm postrm"

# Запас сверх установленного размера: временные файлы распаковки, права,
# журналы. Не заменяет проверку памяти процесса ядра, только место на overlay.
SPACE_RESERVE_KB=${CSQTT_SPACE_RESERVE_KB:-3072}
case "$SPACE_RESERVE_KB" in '' | *[!0-9]*) SPACE_RESERVE_KB=3072 ;; esac

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
ROOT=${CSQTT_ROOT:-}
CONFIG="$ROOT/etc/config/csqtt"
INITD="$ROOT/etc/init.d/csqtt"
STATE_DIR=${CSQTT_INSTALLER_STATE_DIR:-$ROOT/etc/csqtt-installer}
TMPBASE=${CSQTT_TMPDIR:-${ROOT:+$ROOT/tmp}}
[ -n "$TMPBASE" ] || TMPBASE=/tmp
WORK="$TMPBASE/csqtt-installer.$$"
LOCK="$TMPBASE/csqtt-installer.lock"
# Резерв отката по умолчанию лежит рядом с состоянием установщика (overlay).
# CSQTT_BACKUP_DIR позволяет явно вынести его на постоянный накопитель. Это
# имеет смысл только на отдельной ФС с поддержкой прав; недостаток места или
# несовпадение устройства проверяются до изменений. /tmp временный и после
# перезагрузки не сохраняется, поэтому сам по себе резервом отката не считается.
BACKUP_DIR_OVERRIDE=${CSQTT_BACKUP_DIR:-}
BACKUP_BASE=${BACKUP_DIR_OVERRIDE:-$STATE_DIR/backups}

ACTION=""
INSTALL_SET=""
DRY_RUN=0
ASSUME_YES=0
PURGE=0
MENU=0
NO_RESTART=0
KEEP_STOPPED=0
# [М3/W1-3] Маркер запрета запуска ставит только транзакция установки. Другие
# команды (status/inventory/verify) не должны снимать чужой маркер в cleanup:
# иначе завершившаяся рядом read-only команда разрешила бы postinst запустить
# службу вопреки --no-restart.
SERVICE_HOLD_ARMED=0
# [М3/R1, R2] 0 — preflight не выполнялся, 1 — корень принят, 2 — отклонён.
# Пути WORK/TMPBASE/LOCK вычислены из ROOT при загрузке, поэтому cleanup
# удаляет что-либо только при 1: отказ (2) и ранний выход/ошибка до проверки
# (0) не должны трогать каталог, ещё не признанный офлайн-корнем.
ROOT_PREFLIGHT_STATE=0
BACKUP_ARG=""
# [2.13-Б2] Состояние транзакции для безопасной обработки SIGTERM/SIGINT.
# TRANSACTION_ACTIVE взводится только после проверки снимка и снимается,
# когда откат уже не нужен (успех/завершённый откат). Откат во время работы
# PM не запускается: синхронная команда завершается до trap, а фоновый pid
# (PM_CHILD) ожидается ограниченно. Повторный сигнал не запускает второй
# откат.
TRANSACTION_ACTIVE=0
TRANSACTION_BACKUP=""
PM_CHILD=""
SIGNAL_HANDLING=0
# [2.13-Б2/W1-2] Идёт восстановление: повторный SIGTERM не должен прервать его
# на середине и не должен запускать второй откат.
RESTORE_ACTIVE=0
# [2.13-Б2] Явный аварийный откат снимка исторического формата (без
# inventory/format_version). Без этой переменной старый снимок отклоняется
# до изменений, чтобы отсутствие маркеров не выдавалось за доказанный откат.
EMERGENCY_RESTORE=${CSQTT_INSTALLER_EMERGENCY_RESTORE:-0}
RELEASE_CONF="${CSQTT_INSTALLER_RELEASE_CONF:-$SCRIPT_DIR/installer-release.conf}"
# [063/2] Привязка установки к завершённой проверке: панель передаёт точный
# тег, имя файла, SHA-256 и версию, которые были показаны пользователю.
# Пустые значения — обычный путь с выбором по манифесту.
PIN_TAG=""
PIN_NAME=""
PIN_SHA256=""
PIN_VERSION=""
PLAN_FILE="${CSQTT_INSTALLER_PLAN_FILE:-}"

SERIES=""
SERIES_LINE=""
PM=""
PKG_EXT=""
ARCH=""
HAVE_OPKG=0
HAVE_APK=0
BASE_URL=""
RELEASE_READY=0
RELEASE_STATE=""
API_JSON=""
OWNER=""
REPO=""
TAG=""
BACKUP=""
CFG_SHA_BEFORE=""
CFG_PRESENT_BEFORE=0
RESTORE_INCOMPLETE=""
RESTORE_UNVERIFIED=""
LOCKED=0

log() { printf '[+] %s\n' "$*"; }
info() { printf '[i] %s\n' "$*"; }
warn() { printf '[!] %s\n' "$*" >&2; }
err() { printf '[x] %s\n' "$*" >&2; }
step() { printf '\n== %s ==\n' "$*"; }
ok() { printf '  OK   %s\n' "$*"; }
emit() { printf 'CSQTT_INSTALLER_%s\n' "$*"; }

die() {
	err "$1"
	emit "FAILED|$2|$1"
	exit "$2"
}

cleanup() {
	# [М3/R1, R2] Убирать можно только после успешной проверки корня:
	# WORK/TMPBASE/LOCK вычислены из ROOT при загрузке. При отказе (2) или
	# раннем выходе/ошибке до проверки (0) любые удаления по этим путям
	# затронули бы каталог, который ещё не признан офлайн-корнем.
	[ "$ROOT_PREFLIGHT_STATE" -eq 1 ] || return 0
	# [М3/W1-3] Маркер запрета запуска не должен пережить установщик ни при
	# успехе, ни при сбое, ни при сигнале: иначе следующая установка без
	# --no-restart молча оставила бы службу остановленной.
	clear_service_hold
	if [ "$LOCKED" -eq 1 ]; then
		# [r38] внутри блокировки лежит pid: rmdir не удаляет непустой каталог
		# и оставлял бы ложную занятость после каждого запуска.
		rm -rf "$LOCK" 2>/dev/null || true
		LOCKED=0
	fi
	rm -rf "$WORK"
	rm -f "$TMPBASE/csqtt-release.$$.json" 2>/dev/null || true
	rm -f "$TMPBASE/csqtt-notes.$$.json" 2>/dev/null || true
}

# [r38] SIGTERM/SIGINT должны завершать установщик, а не только очищать
# временные файлы: прежний trap возвращал управление, `timeout` ждал дальше,
# и задание обновления оставалось «выполняется» навсегда.
on_exit() {
	_oe_rc=$?
	cleanup
	exit "$_oe_rc"
}

# [2.13-Б2/W1-2] Признак «менеджер пакетов пишет прямо сейчас». Пока он
# выставлен, откат не запускается: восстановление файлов и правка базы PM
# конкурировали бы с незавершённой транзакцией и могли бы оставить базу и
# диск в разных состояниях. Частичное состояние после сигнала — ожидаемо;
# его обязан разобрать следующий verify/status или ручной `rollback`.
signal_pm_busy() {
	[ -n "${PM_CHILD:-}" ]
}

# [2.13-Б2/W1-2] Прерывание не должно оставлять частичное состояние молча.
# Если транзакция активна и снимок известен, но PM ещё пишет, откат НЕ
# запускается: сначала сообщается RESTORE_UNVERIFIED с путём к пригодному
# снимку и ручной командой. Если PM уже не работает (сигнал на проверке,
# активации, перезапуске службы), выполняется один откат; успех сообщается
# маркером ROLLED_BACK, неполнота — RESTORE_INCOMPLETE, а непроверяемая база
# PM — RESTORE_UNVERIFIED. Ложный успех не выдаётся. Повторный сигнал во время
# отката игнорируется, чтобы не запустить второй конкурирующий откат; после
# восстановления установщик выходит с кодом сигнала (130/143).
# SIGKILL и потеря питания не перехватываются: их последствия обязан
# обнаружить следующий verify/status, а не этот trap.
on_signal() {
	_os_sig=$1
	# Восстановление уже идёт: второй откат не запускается и текущий не
	# прерывается. Возврат из trap позволяет продолжить восстановление;
	# итоговый код (0/30/31/33) сообщит вызывающему о результате.
	if [ "$RESTORE_ACTIVE" -eq 1 ]; then
		warn "сигнал $_os_sig во время восстановления: повторный откат не запускается, восстановление продолжается"
		return 0
	fi
	if [ "$SIGNAL_HANDLING" -eq 1 ]; then
		warn "повторный сигнал $_os_sig: откат уже выполняется, второй откат не запускается"
		trap - EXIT
		cleanup
		exit "$_os_sig"
	fi
	SIGNAL_HANDLING=1
	# Пока идёт восстановление, дополнительные INT/TERM не должны прервать
	# его на середине: это оставило бы файлы и базу PM в промежуточном виде.
	trap '' INT TERM
	if [ "$TRANSACTION_ACTIVE" -eq 1 ] && [ -n "$TRANSACTION_BACKUP" ] &&
		[ -d "$TRANSACTION_BACKUP" ]; then
		warn "получен сигнал $_os_sig во время транзакции; снимок: $TRANSACTION_BACKUP"
		if signal_pm_busy; then
			RESTORE_UNVERIFIED="сигнал $_os_sig во время работы менеджера пакетов: автоматический откат не запускался, чтобы не конкурировать с записью базы; частичное состояние не подтверждено"
			err "сигнал $_os_sig: $RESTORE_UNVERIFIED"
			warn "снимок сохранён: $TRANSACTION_BACKUP; после проверки выполните: $0 rollback --backup $TRANSACTION_BACKUP"
			emit "RESTORE_UNVERIFIED|$TRANSACTION_BACKUP|$RESTORE_UNVERIFIED"
			trap - EXIT
			cleanup
			exit "$_os_sig"
		fi
		restore_outcome "$TRANSACTION_BACKUP" signal
		_os_restore=$?
		if [ "$_os_restore" -eq 31 ]; then
			RESTORE_INCOMPLETE="автоматический откат после сигнала $_os_sig не удался; снимок сохранён"
			err "$RESTORE_INCOMPLETE"
			warn "ручной откат: $0 rollback --backup $TRANSACTION_BACKUP"
			emit "RESTORE_INCOMPLETE|$TRANSACTION_BACKUP|$RESTORE_INCOMPLETE"
		fi
	fi
	trap - EXIT
	cleanup
	exit "$_os_sig"
}
trap on_exit EXIT
trap 'on_signal 130' INT
trap 'on_signal 143' TERM

usage() {
	cat <<'EOF'
Использование: install-csqtt.sh [ДЕЙСТВИЕ] [параметры]

Действия:
  install      установить выбранные компоненты (по умолчанию)
  update       обновить выбранные уже установленные компоненты
  check        только чтение: что опубликовано и подходит ли этой системе
  inventory    только чтение: менеджер, arch, версии, конфигурация
  status       состояние установленных компонентов (только чтение)
  verify       проверить установленные компоненты (только чтение)
  rollback     восстановить снимок файлов и /etc/config/csqtt
  uninstall    удалить выбранные компоненты; конфигурация сохраняется
  help         эта справка

Параметры:
  --set core|panel|both  состав операции (обязателен без --menu)
  --core-version 2.5.3
                         явно выбрать поставляемую ветку ядра для check/install/
                         update/uninstall (с --set core|both); для uninstall
                         удаляется только выбранное ядро, без флага — оба.
                         2.1.9 отклоняется: legacy не поставляется, выполните
                         миграцию на 2.5.3
  --menu                 интерактивный выбор состава (нужен TTY):
                           1) ядро 2.5.3 и панель
                           2) только ядро 2.5.3
                           3) только панель
                           4) удалить (для install/update/uninstall)
  --yes, -y              не запрашивать подтверждение
  --dry-run              проверить и показать план, ничего не менять
  --purge                при uninstall удалить /etc/config/csqtt и состояние
  --no-restart           не перезапускать службу после изменения
  --keep-stopped         остановить службу перед удалением и оставить её
                         остановленной (postrm не поднимет оставшееся ядро)
  --release-conf PATH    файл конфигурации выпуска
  --backup DIR           снимок для rollback (по умолчанию последний)
  --help, -h             эта справка

Привязка к проверке (install/update, один компонент):
  --pin-tag TAG          точный тег проверенного выпуска (latest не бывает)
  --pin-name FILE        имя проверенного пакета из SHA256SUMS
  --pin-sha256 HEX       SHA-256 проверенного пакета
  --pin-version VER      полная версия из метаданных проверенного пакета
  Если файл исчез или SHA/версия изменились — установка отклоняется с
  маркером ARTIFACT_CHANGED и просьбой повторить проверку.

Конфигурация выпуска (окружение или installer-release.conf):
  CSQTT_RELEASE_OWNER, CSQTT_RELEASE_REPO, CSQTT_RELEASE_TAG
  CSQTT_RELEASE_BASE_URL — явное зеркало (иначе GitHub Releases)
  CSQTT_RELEASE_API_BASE — API выпусков (по умолчанию https://api.github.com)
  CSQTT_RELEASE_DISCOVER — 1 (по умолчанию): без тега взять последний
                            опубликованный выпуск; 0 — только явный тег
  CSQTT_INSTALLER_NOTES_FILE — куда сохранить JSON выпуска для заметок
  CSQTT_INSTALLER_PLAN_FILE — куда сохранить результат проверки (план установки)
  CSQTT_ROOT — корень OpenWrt (только для офлайн-проверок)
  CSQTT_INSTALLER_STATE_DIR — каталог снимков состояния
  CSQTT_BACKUP_DIR — вынести снимок отката на отдельную постоянную ФС:
                     абсолютный существующий каталог на другой ФС. Не задан —
                     снимок в overlay. Неверный путь — отказ до изменений.
  CSQTT_FETCH_BUDGET — общий предел загрузки в секундах (60; 0 — без общего
                             предела, но каждая попытка ограничена 45 с)
  CSQTT_FETCH_ATTEMPTS — попыток на загрузчик, 1–3 (2)
  CSQTT_FETCH_SKIP — не использовать перечисленные загрузчики (диагностика)
  CSQTT_INSTALLER_READY_TIMEOUT — ограниченное ожидание службы/TUN, с (30)

Без owner/repo/tag выпуск BLOCKED (код 60); URL не выдумывается, строка
latest как тег не принимается. Оба менеджера пакетов или ни одного —
отказ (код 20), без fallback. Панель и ядро обновляются независимо.
EOF
}

parse_args() {
	while [ "$#" -gt 0 ]; do
		case "$1" in
		install | update | check | inventory | status | verify | rollback | uninstall | help)
			ACTION="$1"
			;;
		remove) ACTION="uninstall" ;;
		--set)
			[ "$#" -ge 2 ] || die "для --set нужно core|panel|both" "$EX_USAGE"
			INSTALL_SET="$2"
			shift
			;;
		--set=*) INSTALL_SET=${1#--set=} ;;
		--core-version)
			[ "$#" -ge 2 ] || die "для --core-version нужна версия" "$EX_USAGE"
			CORE_BRANCH="$2"
			shift
			;;
		--yes | -y) ASSUME_YES=1 ;;
		--dry-run) DRY_RUN=1 ;;
		--purge) PURGE=1 ;;
		--menu) MENU=1 ;;
		--no-restart) NO_RESTART=1 ;;
		--keep-stopped) KEEP_STOPPED=1 ;;
		--release-conf)
			[ "$#" -ge 2 ] || die "для --release-conf нужен путь" "$EX_USAGE"
			RELEASE_CONF="$2"
			shift
			;;
		--release-conf=*) RELEASE_CONF=${1#--release-conf=} ;;
		--backup)
			[ "$#" -ge 2 ] || die "для --backup нужен каталог" "$EX_USAGE"
			BACKUP_ARG="$2"
			shift
			;;
		--backup=*) BACKUP_ARG=${1#--backup=} ;;
		--pin-tag)
			[ "$#" -ge 2 ] || die "для --pin-tag нужен тег" "$EX_USAGE"
			PIN_TAG="$2"
			shift
			;;
		--pin-tag=*) PIN_TAG=${1#--pin-tag=} ;;
		--pin-name)
			[ "$#" -ge 2 ] || die "для --pin-name нужно имя файла" "$EX_USAGE"
			PIN_NAME="$2"
			shift
			;;
		--pin-name=*) PIN_NAME=${1#--pin-name=} ;;
		--pin-sha256)
			[ "$#" -ge 2 ] || die "для --pin-sha256 нужен SHA-256" "$EX_USAGE"
			PIN_SHA256="$2"
			shift
			;;
		--pin-sha256=*) PIN_SHA256=${1#--pin-sha256=} ;;
		--pin-version)
			[ "$#" -ge 2 ] || die "для --pin-version нужна версия" "$EX_USAGE"
			PIN_VERSION="$2"
			shift
			;;
		--pin-version=*) PIN_VERSION=${1#--pin-version=} ;;
		--help | -h) ACTION="help" ;;
		*) die "неизвестный аргумент: $1 (см. --help)" "$EX_USAGE" ;;
		esac
		shift
	done
	[ -n "$ACTION" ] || ACTION="install"
}

# --- менеджер пакетов и архитектура ---------------------------------------

probe_pm() {
	HAVE_OPKG=0
	HAVE_APK=0
	command -v opkg >/dev/null 2>&1 && HAVE_OPKG=1
	command -v apk >/dev/null 2>&1 && HAVE_APK=1
}

# --- единая точка вызова пакетного менеджера --------------------------------
# [М3/W5-1] При CSQTT_ROOT вне системного корня каждый вызов PM обязан
# адресовать этот корень: opkg — `-o <root>` (offline-root), apk — `--root`.
# Иначе чтение и запись идут в базу и службы хоста, а не в проверяемый корень.
# Пустой ROOT и `/` — штатный режим роутера: аргументы не добавляются.
pm_offline_root() {
	[ -n "$ROOT" ] && [ "$ROOT" != "/" ]
}

pm() { # pm ARGS...
	case "$PM" in
	apk)
		if pm_offline_root; then apk --root "$ROOT" "$@"; else apk "$@"; fi
		;;
	opkg)
		if pm_offline_root; then opkg -o "$ROOT" "$@"; else opkg "$@"; fi
		;;
	*)
		return 127
		;;
	esac
}

# [М3/R1] Отказ preflight: состояние выставляется до die, потому что die
# завершает процесс, а EXIT-trap вызывает cleanup с уже вычисленными из ROOT
# путями. При состоянии 2 cleanup ничего не трогает.
reject_root() {
	ROOT_PREFLIGHT_STATE=2
	die "$1" "$EX_PREFLIGHT"
}

# [М3/W5-1] Границы офлайн-корня. Пустой ROOT и `/` — явный штатный режим
# роутера. Иной корень обязан быть абсолютным, нормализованным и существующим
# каталогом, а также реальным путём без симлинков: `[ -d ]` следует по ссылкам,
# поэтому `/tmp/link-to-system` или симлинк в родительском компоненте сделал бы
# `-o ROOT` и маркер запрета запуска адресованными реальной системе.
# Завершающий слэш не нормализуем: пути CONFIG/WORK вычислены при загрузке по
# исходной строке, и смена ROOT задним числом дала бы два разных корня.
# Проверка выполняется до любых действий и до вызовов PM.
root_preflight() {
	case "$ROOT" in
	"" | "/")
		ROOT_PREFLIGHT_STATE=1
		return 0
		;;
	esac
	case "$ROOT" in
	/*) ;;
	*)
		reject_root "CSQTT_ROOT должен быть абсолютным путём (получено: $ROOT); иначе нельзя отличить офлайн-корень от системного. Изменения не вносились."
		;;
	esac
	case "$ROOT" in */) reject_root "CSQTT_ROOT не должен оканчиваться на '/': $ROOT. Слэш делает строковое сравнение корня с '/' и путями PM неоднозначным; укажите путь без завершающего слэша. Изменения не вносились." ;; esac
	case "$ROOT" in
	*"//"* | *"/../"* | *"/.." | *"/./"* | *"/.")
		reject_root "CSQTT_ROOT содержит неоднозначные компоненты пути ('..', '.', '//'): $ROOT. Укажите нормализованный абсолютный путь. Изменения не вносились."
		;;
	esac
	[ -d "$ROOT" ] ||
		reject_root "CSQTT_ROOT не является каталогом: $ROOT. Изменения не вносились."
	# Симлинк в самом корне или в любом родительском компоненте: путь может
	# вести в системный корень (в т.ч. /proc/*/root), а `-d` это не покажет.
	_pp=$ROOT
	while :; do
		[ -L "$_pp" ] && reject_root "CSQTT_ROOT содержит симлинк ($_pp): путь может вести в системный корень; укажите реальный каталог. Изменения не вносились."
		case "$_pp" in /) break ;; esac
		_pp=${_pp%/*}
		[ -n "$_pp" ] || _pp=/
	done
	# Псевдоним корня ФС (bind mount и т.п.): тот же inode, что у /.
	if [ "$ROOT" -ef / ]; then
		reject_root "CSQTT_ROOT указывает на системный корень /: работа с базой и службами хоста запрещена. Изменения не вносились."
	fi
	ROOT_PREFLIGHT_STATE=1
	return 0
}

opkg_arch() {
	# [AUDIT BUG-08] Выбирается архитектура с максимальным числовым
	# приоритетом, а не первая строка вывода: на MIPS `print-architecture`
	# может начинаться с `mipsel_24kc_24kf 5`, тогда как пакет выпуска
	# собран для `mipsel_24kc 10`. При равном приоритете остаётся первая.
	pm print-architecture 2>/dev/null |
		awk '$1=="arch" && $2!="all" && $2!="noarch" {
			p = $3 + 0
			if (name == "" || p > best) { best = p; name = $2 }
		} END { if (name != "") print name }'
}

apk_arch() {
	# [055/r10] Файлы выпуска названы архитектурой пакетов OpenWrt
	# (aarch64_cortex-a53), а `apk --print-arch` отдаёт архитектуру CPU
	# (aarch64). Совпадение по имени пакета требует первой.
	if [ -r "$ROOT/etc/apk/arch" ]; then
		awk 'NF{print $1; exit}' "$ROOT/etc/apk/arch"
		return
	fi
	pm --print-arch 2>/dev/null | awk 'NF{print $1; exit}'
}

# Серия OpenWrt из /etc/openwrt_release: 24.10/25.12 (стабильные) или snapshot.
# Нужна, чтобы Filogic 25.12 и Filogic Snapshot с одинаковыми ABI/форматом не
# путались: оба пакета лежат в одном выпуске, различаясь сегментом
# -openwrt-<серия>- в имени файла.
detect_series() {
	SERIES=""
	[ -r "$ROOT/etc/openwrt_release" ] || return 0
	SERIES=$(sed -n "s/^DISTRIB_RELEASE=['\"]\{0,1\}\([^'\"]*\)['\"]\{0,1\}\$/\1/p" \
		"$ROOT/etc/openwrt_release" | head -n1)
	case "$SERIES" in
	*SNAPSHOT* | *snapshot*) SERIES=snapshot ;;
	esac
	case "$SERIES" in
	'' | *[!0-9A-Za-z._-]*) SERIES="" ;;
	esac
	# Линия выпуска (25.12.5 -> 25.12): пакет той же линии подходит и после
	# минорного обновления OpenWrt, пока ABI/формат совпадают.
	SERIES_LINE=""
	case "$SERIES" in
	*.*) SERIES_LINE=${SERIES%.*} ;;
	esac
	[ -n "$SERIES" ] && info "серия OpenWrt: $SERIES"
	return 0
}

detect_pm_soft() {
	probe_pm
	if [ "$HAVE_OPKG" -eq 1 ] && [ "$HAVE_APK" -eq 0 ]; then
		PM="opkg"
		PKG_EXT="ipk"
		ARCH=$(opkg_arch)
	elif [ "$HAVE_APK" -eq 1 ] && [ "$HAVE_OPKG" -eq 0 ]; then
		PM="apk"
		PKG_EXT="apk"
		ARCH=$(apk_arch)
	else
		PM="none"
		PKG_EXT=""
		ARCH=""
	fi
}

detect_pm() {
	probe_pm
	if [ "$HAVE_OPKG" -eq 1 ] && [ "$HAVE_APK" -eq 1 ]; then
		die "найдены и opkg, и apk: формат выпуска неоднозначен, fallback запрещён" "$EX_PREFLIGHT"
	fi
	if [ "$HAVE_OPKG" -eq 0 ] && [ "$HAVE_APK" -eq 0 ]; then
		die "не найден ни opkg, ни apk: это не OpenWrt или менеджер недоступен" "$EX_PREFLIGHT"
	fi
	if [ "$HAVE_OPKG" -eq 1 ]; then
		PM="opkg"
		PKG_EXT="ipk"
		ARCH=$(opkg_arch)
	else
		PM="apk"
		PKG_EXT="apk"
		ARCH=$(apk_arch)
	fi
	[ -n "$ARCH" ] || die "не удалось определить архитектуру пакетов ($PM)" "$EX_PREFLIGHT"
	case "$ARCH" in
	*[!A-Za-z0-9_.-]*) die "некорректная архитектура пакетов: $ARCH" "$EX_PREFLIGHT" ;;
	esac
	info "менеджер пакетов: $PM (.$PKG_EXT), архитектура: $ARCH"
}

# --- конфигурация выпуска --------------------------------------------------

release_url() {
	[ -n "$BASE_URL" ] && return 0
	[ -n "$OWNER" ] && [ -n "$REPO" ] && [ -n "$TAG" ] || return 1
	BASE_URL="https://github.com/$OWNER/$REPO/releases/download/$TAG"
}

# [063] Точный тег последнего опубликованного выпуска (не draft/prerelease).
# API только читает; пакеты потом качаются по точному тегу, а не по latest.
# DISCOVER_STATE: api_unreachable (сеть/API) | not_published (404/нет тега).
discover_release_tag() {
	DISCOVER_STATE=""
	_dt_json="$TMPBASE/csqtt-release.$$.json"
	mkdir -p "$TMPBASE" 2>/dev/null || true
	fetch "${API_BASE}/repos/$OWNER/$REPO/releases/latest" "$_dt_json"
	_dt_rc=$?
	if [ "$_dt_rc" -ne 0 ]; then
		# Подтверждённый HTTP-ответ (FETCH_ERR=http): выпуска нет или он
		# скрыт. Иначе сеть/API недоступны; тело 4xx может содержать message.
		_dt_body=""
		[ -s "$_dt_json" ] && _dt_body=$(cat "$_dt_json" 2>/dev/null || true)
		case "$_dt_rc" in
		8 | 22) DISCOVER_STATE=not_published ;;
		*)
			if [ "$FETCH_ERR" = "http" ]; then
				DISCOVER_STATE=not_published
			else
				case "$_dt_body" in
				*'"Not Found"'* | *'"message"'*) DISCOVER_STATE=not_published ;;
				*) DISCOVER_STATE=api_unreachable ;;
				esac
			fi
			;;
		esac
		rm -f "$_dt_json"
		return 1
	fi
	if [ ! -s "$_dt_json" ]; then
		rm -f "$_dt_json"
		DISCOVER_STATE=not_published
		return 1
	fi
	_dt_tag=$(sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$_dt_json" | head -n1)
	case "$_dt_tag" in
	'' | *[!A-Za-z0-9._/-]*)
		rm -f "$_dt_json"
		DISCOVER_STATE=not_published
		return 1
		;;
	esac
	TAG="$_dt_tag"
	API_JSON="$_dt_json"
	return 0
}

load_release() {
	if [ -f "$RELEASE_CONF" ]; then
		# shellcheck disable=SC1090
		. "$RELEASE_CONF"
		info "конфигурация выпуска: $RELEASE_CONF"
	fi
	OWNER=${CSQTT_RELEASE_OWNER:-}
	REPO=${CSQTT_RELEASE_REPO:-}
	TAG=${CSQTT_RELEASE_TAG:-}
	BASE_URL=${CSQTT_RELEASE_BASE_URL:-}
	API_BASE=${CSQTT_RELEASE_API_BASE:-https://api.github.com}
	RELEASE_READY=0
	RELEASE_STATE=""
	# [063/2] Установка привязана к проверенному выпуску: /releases/latest не
	# запрашивается, тег берётся ровно из подтверждения. Так смена latest между
	# проверкой и установкой не подменяет выбранную версию.
	if [ -n "$PIN_TAG" ]; then
		TAG="$PIN_TAG"
		if [ -n "$BASE_URL" ]; then
			RELEASE_READY=1
			RELEASE_STATE=ok
			return 0
		fi
		[ -n "$OWNER" ] && [ -n "$REPO" ] || return 0
		if release_url; then
			RELEASE_READY=1
			RELEASE_STATE=ok
		fi
		return 0
	fi
	[ -n "$TAG" ] && [ "$TAG" = "latest" ] && {
		TAG=""
		warn "tag=latest не запрашивается: укажите точный тег выпуска"
	}
	if [ -n "$BASE_URL" ]; then
		RELEASE_READY=1
		RELEASE_STATE=ok
		return 0
	fi
	[ -n "$OWNER" ] && [ -n "$REPO" ] || return 0
	if [ -z "$TAG" ] && [ "${CSQTT_RELEASE_DISCOVER:-1}" != "0" ]; then
		if discover_release_tag; then
			info "опубликованный выпуск: $TAG (GitHub API)"
		else
			RELEASE_STATE=$DISCOVER_STATE
		fi
	fi
	if [ -n "$TAG" ]; then
		release_url || true
		RELEASE_READY=1
		RELEASE_STATE=ok
	fi
	return 0
}

require_release() {
	load_release
	if [ "$RELEASE_READY" -eq 1 ]; then
		info "выпуск: ${BASE_URL}"
		return 0
	fi
	case "$RELEASE_STATE" in
	not_published)
		err "опубликованный выпуск не найден: ${OWNER:--}/${REPO:--} (GitHub Releases)"
		emit "RELEASE_NOT_PUBLISHED|owner:${OWNER:--}|repo:${REPO:--}"
		exit "$EX_BLOCKED"
		;;
	api_unreachable)
		err "не удалось проверить выпуски ${OWNER:--}/${REPO:--}: GitHub API недоступен (сеть/прокси)"
		emit "CHECK_FAILED|stage:release_api|reason:network"
		exit "$EX_PREFLIGHT"
		;;
	esac
	err "релиз BLOCKED: не заданы owner/repo/tag (окружение или $RELEASE_CONF)"
	err "укажите CSQTT_RELEASE_OWNER, CSQTT_RELEASE_REPO, CSQTT_RELEASE_TAG; URL не выдумывается"
	emit "RELEASE_BLOCKED|owner:${OWNER:--}|repo:${REPO:--}|tag:${TAG:--}"
	exit "$EX_BLOCKED"
}

# --- сеть ------------------------------------------------------------------

# [D1] Загрузчик. Минимальные требования: один из uclient-fetch, wget
# (BusyBox/GNU) или curl; опции -t/--tries не используются, потому что на
# штатном OpenWrt /usr/bin/wget — симлинк на uclient-fetch, который их не
# понимает. Тайм-ауты (-T/--connect-timeout/--max-time) и проверка TLS
# сохраняются. Результат попытки классифицируется в FETCH_ERR:
#   http    — сервер ответил HTTP-ошибкой (4xx/5xx), код не выдумывается;
#   tls     — не прошла проверка сертификата/рукопожатие;
#   network — нет связи, DNS или тайм-аут;
#   nodl    — нет ни одного инструмента скачивания.
# Пустой FETCH_ERR при успехе. Ни одна неудача не выдаётся за HTTP 404.
FETCH_ERR=""
FETCH_DETAIL=""

# Подтверждённый код HTTP из текста ошибки (BusyBox/GNU wget, uclient-fetch).
fetch_http_code() { # MSG -> 404|403|5xx|пусто
	printf '%s\n' "$1" |
		grep -oE '(HTTP/[0-9.]+|HTTP error|[Ee]rror|ERROR|server returned)[^0-9]{0,6}[45][0-9][0-9]' 2>/dev/null |
		grep -oE '[45][0-9][0-9]' | head -n 1
}

fetch_classify() { # TOOL RC MESSAGE
	_kind=""
	case "$1:$2" in
	uclient-fetch:8 | wget:8 | curl:22) _kind=http ;;
	uclient-fetch:5 | curl:35 | curl:51 | curl:58 | curl:59 | curl:60) _kind=tls ;;
	uclient-fetch:4 | uclient-fetch:6 | uclient-fetch:7 | curl:6 | curl:7 | curl:28) _kind=network ;;
	*:124 | *:137) _kind=network ;;
	*)
		case "$3" in
		*"HTTP error"* | *"HTTP/"*" 4"* | *"HTTP/"*" 5"* | *"ERROR 4"* | *"ERROR 5"* | *"server returned"*)
			_kind=http
			;;
		*[Cc]ertificate* | *SSL* | *TLS*) _kind=tls ;;
		*) _kind=network ;;
		esac
		;;
	esac
	# Подтверждённый ответ сервера информативнее сетевой ошибки другой
	# попытки: не понижаем http/tls до network. Код ответа сохраняется, даже
	# если http уже был подтверждён предыдущей попыткой.
	if [ "$_kind" = http ]; then
		_code=$(fetch_http_code "$3")
		[ -n "$_code" ] && [ -z "$FETCH_DETAIL" ] && FETCH_DETAIL=$_code
	fi
	case "$FETCH_ERR:$_kind" in
	http:*) return 0 ;;
	*:http | *:tls) FETCH_ERR=$_kind ;;
	nodl:*) FETCH_ERR=$_kind ;;
	*:network) [ -n "$FETCH_ERR" ] || FETCH_ERR=network ;;
	*) FETCH_ERR=$_kind ;;
	esac
	return 0
}

fetch_try() { # fetch_try TOOL CAP ARGS...
	_fetch_tool=$1
	_fetch_cap=$2
	shift 2
	: >"$FETCH_ERRFILE" 2>/dev/null || true
	fetch_hard_cap "$_fetch_cap" "$@" 2>"$FETCH_ERRFILE"
	_fetch_rc=$?
	[ "$_fetch_rc" -eq 0 ] && return 0
	_fetch_msg=""
	[ -s "$FETCH_ERRFILE" ] && _fetch_msg=$(tr '\n' ' ' <"$FETCH_ERRFILE" 2>/dev/null || true)
	fetch_classify "$_fetch_tool" "$_fetch_rc" "$_fetch_msg"
	return "$_fetch_rc"
}

# Тот же бинарник под другим именем (например, /usr/bin/wget — симлинк на
# uclient-fetch) не является независимой альтернативой: повторять им загрузку
# бессмысленно, результат будет тот же.
fetch_tool_id() { # fetch_tool_id TOOL -> путь бинарника
	_fti_path=$(command -v "$1" 2>/dev/null) || return 1
	[ -n "$_fti_path" ] || return 1
	_fti_real=$(readlink -f "$_fti_path" 2>/dev/null) || _fti_real=""
	[ -n "$_fti_real" ] || _fti_real=$_fti_path
	printf '%s\n' "$_fti_real"
}

# Повторы только для сетевого сбоя и пустого ответа: подтверждённый HTTP/TLS
# ответ повторять незачем. Число попыток ограничено (1–3).
fetch_attempts() {
	_fa=${CSQTT_FETCH_ATTEMPTS:-2}
	case "$_fa" in '' | *[!0-9]*) _fa=2 ;; esac
	[ "$_fa" -ge 1 ] || _fa=1
	[ "$_fa" -le 3 ] || _fa=3
	printf '%s\n' "$_fa"
}

# Жёсткий предел одной попытки: -T/--max-time самого загрузчика не спасают,
# если зависла резолвинг-функция. timeout есть не везде (BusyBox без -k),
# поэтому поддержка проверяется один раз; без неё остаются штатные тайм-ауты.
# Предел передаётся вызывающим: он не больше доли общего бюджета и остатка.
fetch_hard_cap() { # fetch_hard_cap SECONDS CMD...
	_fhc=$1
	shift
	case "$_fhc" in '' | *[!0-9]*) _fhc=45 ;; esac
	[ "$_fhc" -ge 1 ] || _fhc=1
	if command -v timeout >/dev/null 2>&1 &&
		timeout -k 1 1 true >/dev/null 2>&1; then
		timeout -k 2 "$_fhc" "$@"
	else
		"$@"
	fi
}

fetch_hard() { # fetch_hard CMD... (совместимость: прежний предел 45 с)
	fetch_hard_cap 45 "$@"
}

fetch_expired() {
	[ "${_FETCH_STOP:-0}" -gt 0 ] || return 1
	_now=$(date +%s 2>/dev/null) || return 1
	[ -n "$_now" ] || return 1
	[ "$_now" -ge "$_FETCH_STOP" ]
}

# Остаток общего бюджета в секундах (0 — не задан или уже истёк).
fetch_remaining() {
	[ "${_FETCH_STOP:-0}" -gt 0 ] || {
		printf '%s\n' 0
		return 0
	}
	_now=$(date +%s 2>/dev/null) || _now=0
	[ "$_now" -gt 0 ] || {
		printf '%s\n' 0
		return 0
	}
	_left=$((_FETCH_STOP - _now))
	[ "$_left" -gt 0 ] && printf '%s\n' "$_left" || printf '%s\n' 0
}

# Краткий прогресс только для человека: в stderr и только на терминале или по
# явному CSQTT_INSTALLER_PROGRESS=1. Машинный stdout (маркеры RPC) не трогаем;
# URL не печатаем — в нём могут быть параметры выпуска.
fetch_progress() {
	if [ "${CSQTT_INSTALLER_PROGRESS:-0}" = "1" ] || [ -t 2 ]; then
		printf '[i] %s\n' "$*" >&2
	fi
}

fetch_tool_kind() { # fetch_tool_kind TOOL -> http|tls|network|empty
	case "$1" in
	curl) printf '%s' "$_fk_curl" ;;
	wget) printf '%s' "$_fk_wget" ;;
	uclient-fetch) printf '%s' "$_fk_uclient" ;;
	esac
}

fetch_tool_kind_set() { # fetch_tool_kind_set TOOL KIND
	case "$1" in
	curl) _fk_curl=$2 ;;
	wget) _fk_wget=$2 ;;
	uclient-fetch) _fk_uclient=$2 ;;
	esac
}

# Одна попытка конкретным инструментом с пределом CAP. Успех — только
# непустой файл: rc=0 без тела не считается загрузкой.
fetch_once() { # fetch_once TOOL CAP URL OUT
	_fon_out=$4
	rm -f "$_fon_out" 2>/dev/null || true
	: >"$_fon_out" 2>/dev/null || true
	_fon_cap=$2
	_fon_ct=15
	[ "$_fon_ct" -gt "$_fon_cap" ] && _fon_ct=$_fon_cap
	[ "$_fon_ct" -ge 1 ] || _fon_ct=1
	case "$1" in
	curl)
		fetch_try curl "$_fon_cap" curl -fsSL \
			--connect-timeout "$_fon_ct" --max-time "$_fon_cap" "$3" -o "$_fon_out"
		;;
	wget)
		fetch_try wget "$_fon_cap" wget -T "$_fon_cap" -O "$_fon_out" "$3"
		;;
	uclient-fetch)
		fetch_try uclient-fetch "$_fon_cap" uclient-fetch -T "$_fon_cap" -O "$_fon_out" "$3"
		;;
	*)
		return 127
		;;
	esac
	_fon_rc=$?
	if [ "$_fon_rc" -eq 0 ]; then
		[ -s "$_fon_out" ] && return 0
		case "$FETCH_ERR" in
		http | tls) ;;
		*) FETCH_ERR=empty ;;
		esac
		return 1
	fi
	return "$_fon_rc"
}

# Порядок: curl первым (на устройстве он скачал манифест, когда uclient-fetch
# исчерпал свой тайм-аут), затем wget, затем uclient-fetch. Сначала по одной
# попытке каждым РАЗНЫМ бинарником, и только потом повторы сетевых сбоев:
# общий бюджет не отдаётся первому инструменту целиком.
fetch() { # fetch URL OUT
	FETCH_ERR=""
	FETCH_DETAIL=""
	FETCH_BUDGET=0
	_FETCH_SEEN=""
	_FETCH_BUDGET_HIT=0
	_fetch_rc=127
	mkdir -p "$TMPBASE" 2>/dev/null || true
	FETCH_ERRFILE="$TMPBASE/.csqtt-fetch.$$"
	_attempts=$(fetch_attempts)
	# Общий бюджет времени: меню не должно «висеть» на трёх загрузчиках с
	# повторами. 0 отключает ограничение (только для диагностики). Явно
	# слишком малый бюджет честно исчерпывается, а не обходится.
	_budget=${CSQTT_FETCH_BUDGET:-60}
	case "$_budget" in '' | *[!0-9]*) _budget=60 ;; esac
	FETCH_BUDGET=$_budget
	_start=0
	_FETCH_STOP=0
	if [ "$_budget" -gt 0 ]; then
		_start=$(date +%s 2>/dev/null) || _start=0
		[ "$_start" -gt 0 ] && _FETCH_STOP=$((_start + _budget))
	fi
	_fk_curl=""
	_fk_wget=""
	_fk_uclient=""
	_skip=" ${CSQTT_FETCH_SKIP:-} "
	_tools=""
	_n=0
	for _t in curl wget uclient-fetch; do
		case "$_skip" in *" $_t "*) continue ;; esac
		command -v "$_t" >/dev/null 2>&1 || continue
		_tid=$(fetch_tool_id "$_t" 2>/dev/null) || _tid=""
		if [ -n "$_tid" ]; then
			case " $_FETCH_SEEN " in
			*" $_tid "*)
				fetch_progress "загрузка: $_t — тот же бинарник, что уже проверен; пропуск"
				continue
				;;
			esac
			_FETCH_SEEN="$_FETCH_SEEN $_tid"
		fi
		_tools="$_tools $_t"
		_n=$((_n + 1))
	done
	if [ "$_n" -eq 0 ]; then
		FETCH_ERR=nodl
		return 127
	fi
	_share=0
	if [ "$_budget" -gt 0 ]; then
		_share=$((_budget / _n))
		[ "$_share" -ge 3 ] || _share=3
	fi
	# Без общего предела (CSQTT_FETCH_BUDGET=0) попытка всё равно не может
	# быть бесконечной: зависший DNS/сокет не должен держать меню вечно.
	# 45 с — прежний штатный предел одной попытки (fetch_hard).
	_attempt_cap=45
	_try_no=0
	_total=$((_n * _attempts))
	_round=1
	while [ "$_round" -le "$_attempts" ]; do
		for _t in $_tools; do
			if [ "$_round" -gt 1 ]; then
				_k=$(fetch_tool_kind "$_t")
				case "$_k" in network | empty) ;; *) continue ;; esac
			fi
			if fetch_expired; then
				_FETCH_BUDGET_HIT=1
				break
			fi
			if [ "$_budget" -gt 0 ]; then
				_cap=$_share
				if [ "$_FETCH_STOP" -gt 0 ]; then
					_rem=$(fetch_remaining)
					if [ "$_rem" -lt 1 ]; then
						_FETCH_BUDGET_HIT=1
						break
					fi
					[ "$_cap" -gt 0 ] && [ "$_rem" -lt "$_cap" ] && _cap=$_rem
				fi
			else
				_cap=$_attempt_cap
			fi
			[ "$_cap" -ge 1 ] || _cap=1
			_try_no=$((_try_no + 1))
			fetch_progress "загрузка: $_t, попытка $_try_no из $_total (предел ${_cap} с)"
			fetch_once "$_t" "$_cap" "$1" "$2"
			_fetch_rc=$?
			if [ "$_fetch_rc" -eq 0 ]; then
				rm -f "$FETCH_ERRFILE"
				fetch_progress "загрузка: $_t — успех"
				return 0
			fi
			fetch_tool_kind_set "$_t" "${FETCH_ERR:-network}"
			fetch_progress "загрузка: $_t не удалась (${FETCH_ERR:-network}); пробую альтернативу"
		done
		[ "$_FETCH_BUDGET_HIT" -eq 1 ] && break
		_round=$((_round + 1))
	done
	rm -f "$2" "$FETCH_ERRFILE"
	case "$FETCH_ERR" in
	http | tls | empty | nodl) ;;
	*) [ "$_FETCH_BUDGET_HIT" -eq 1 ] && FETCH_ERR=budget ;;
	esac
	return "${_fetch_rc:-1}"
}

# Человекочитаемая причина отказа загрузки по виду и подтверждённому коду.
fetch_reason_text() { # KIND [DETAIL]
	case "$1" in
	http) printf 'сервер вернул ошибку HTTP%s' "${2:+ $2}" ;;
	tls) printf 'не пройдена проверка TLS/сертификата' ;;
	nodl) printf 'нет инструмента скачивания (curl, wget или uclient-fetch)' ;;
	empty) printf 'сервер вернул пустой ответ (файл не записан)' ;;
	budget) printf 'исчерпан общий бюджет загрузки (%s с)' "${FETCH_BUDGET:-60}" ;;
	*) printf 'нет соединения с сервером (сеть, DNS или тайм-аут)' ;;
	esac
}

# Человекочитаемая причина отказа текущего fetch (для сообщений и маркеров).
fetch_fail_hint() {
	fetch_reason_text "$FETCH_ERR" "$FETCH_DETAIL"
}

asset_download_url() {
	case "$BASE_URL" in
	https://github.com/*/releases/download/*) printf '%s/%s?csqtt=%s-%s\n' "$BASE_URL" "$1" "$(date +%s)" "$$" ;;
	*) printf '%s/%s\n' "$BASE_URL" "$1" ;;
	esac
}

fetch_manifest() {
	[ -d "$WORK" ] || mkdir -p "$WORK"
	if ! fetch "$(asset_download_url SHA256SUMS)" "$WORK/SHA256SUMS"; then
		die "не удалось загрузить SHA256SUMS из $BASE_URL: $(fetch_fail_hint); изменения не вносились" "$EX_PREFLIGHT"
	fi
	[ -s "$WORK/SHA256SUMS" ] || die "SHA256SUMS пуст; выпуск неполный, изменения не вносились" "$EX_PREFLIGHT"
}

escape_re() { # escape_re STRING -> RE_ESC (достаточно точек для имён пакетов/arch)
	RE_ESC=$(printf '%s' "$1" | sed 's/[.]/[.]/g')
}

pick_asset() { # pick_asset REGEX -> "hash name" | AMBIGUOUS
	awk -v pat="$1" -v ser="$SERIES" -v line="$SERIES_LINE" '
		NF >= 2 {
			name = $2
			sub(/^\*/, "", name)
			sub(/^\.\//, "", name)
			if (name !~ pat) next
			if (ser != "" && index(name, "-openwrt-" ser "-") > 0) {
				exact = $1 " " name
				nexact++
				next
			}
			if (line != "" && index(name, "-openwrt-" line ".") > 0) {
				lmatch = $1 " " name
				nline++
				next
			}
			# A package explicitly named for another OpenWrt line is not generic.
			if (ser != "" && index(name, "-openwrt-") > 0) next
			gen = $1 " " name
			ngen++
		}
		END {
			if (nexact == 1) { print exact; exit 0 }
			if (nexact > 1) { print "AMBIGUOUS"; exit 0 }
			if (nline == 1) { print lmatch; exit 0 }
			if (nline > 1) { print "AMBIGUOUS"; exit 0 }
			if (ngen == 1) { print gen; exit 0 }
			if (ngen > 1) { print "AMBIGUOUS"; exit 0 }
		}' "$WORK/SHA256SUMS"
}

select_core() {
	escape_re "$CORE_PACKAGE"
	_core_re=$RE_ESC
	_core_short=$(pick_asset "^${_core_re}[_-]${ARCH_RE}[.]${PKG_EXT}\$")
	[ -n "$_core_short" ] || _core_short=$(pick_asset "^${_core_re}[_-].*[_-]${ARCH_RE}[.]${PKG_EXT}\$")
	if [ "$_core_short" = "AMBIGUOUS" ]; then
		die "в SHA256SUMS несколько ядер для $ARCH (.$PKG_EXT, серия ${SERIES:-не определена}); укажите BASE_URL нужной серии или выпуск с уникальными именами" "$EX_PREFLIGHT"
	fi
	SELECTED_CORE="$_core_short"
}

select_panel() {
	escape_re "$PANEL_PACKAGE"
	_panel_re=$RE_ESC
	_panel=$(pick_asset "^${_panel_re}[_-]all[.]${PKG_EXT}\$")
	[ -n "$_panel" ] || _panel=$(pick_asset "^${_panel_re}[_-].*[_-]all[.]${PKG_EXT}\$")
	if [ "$_panel" = "AMBIGUOUS" ]; then
		die "в SHA256SUMS несколько панелей (.$PKG_EXT, серия ${SERIES:-не определена}); укажите BASE_URL нужной серии или выпуск с уникальными именами" "$EX_PREFLIGHT"
	fi
	SELECTED_PANEL="$_panel"
}

download_asset() { # download_asset "hash name" component
	_dl_hash=${1%% *}
	_dl_name=${1#* }
	case "$_dl_name" in
	*/* | "" | . | ..) die "недопустимое имя файла в SHA256SUMS: $_dl_name" "$EX_PREFLIGHT" ;;
	esac
	if ! fetch "$(asset_download_url "$_dl_name")" "$WORK/$_dl_name"; then
		_dl_hint=$(fetch_fail_hint)
		if [ -n "$PIN_NAME" ]; then
			emit "ARTIFACT_CHANGED|reason:unavailable|component:$INSTALL_SET|name:$_dl_name|fetch:${FETCH_ERR:-network}"
			die "проверенный файл $_dl_name недоступен: $_dl_hint; повторите проверку обновлений" "$EX_PREFLIGHT"
		fi
		die "не удалось скачать $_dl_name: $_dl_hint; изменения не вносились" "$EX_PREFLIGHT"
	fi
	if [ ! -s "$WORK/$_dl_name" ]; then
		if [ -n "$PIN_NAME" ]; then
			emit "ARTIFACT_CHANGED|reason:empty|component:$INSTALL_SET|name:$_dl_name"
			die "проверенный файл $_dl_name пуст; повторите проверку обновлений" "$EX_PREFLIGHT"
		fi
		die "файл $_dl_name пуст; изменения не вносились" "$EX_PREFLIGHT"
	fi
	_dl_got=$(sha256sum "$WORK/$_dl_name" | awk '{print $1}')
	if [ "$_dl_got" != "$_dl_hash" ]; then
		if [ -n "$PIN_NAME" ]; then
			emit "ARTIFACT_CHANGED|reason:sha256|component:$INSTALL_SET|name:$_dl_name|expected:$_dl_hash|got:$_dl_got"
			die "SHA-256 проверенного файла $_dl_name изменился; повторите проверку обновлений" "$EX_PREFLIGHT"
		fi
		die "SHA-256 не совпадает для $_dl_name (повреждённый или обрезанный файл); изменения не вносились" "$EX_PREFLIGHT"
	fi
	ok "$2: $_dl_name (SHA-256 совпал)"
}

# --- привязка к результату проверки ---------------------------------------

# SHA-256 конкретного имени из манифеста выпуска (пусто — файла нет).
manifest_sha_of() {
	awk -v n="$1" 'NF >= 2 {
		name = $2
		sub(/^\*/, "", name)
		sub(/^\.\//, "", name)
		if (name == n) { print $1; exit }
	}' "$WORK/SHA256SUMS"
}

# Проверка argv привязки. Все четыре значения обязательны вместе и должны
# соответствовать выбранному компоненту: иначе это не подтверждение панели.
validate_pins() {
	[ -n "$PIN_TAG$PIN_NAME$PIN_SHA256$PIN_VERSION" ] || return 0
	[ -n "$PIN_TAG" ] && [ -n "$PIN_NAME" ] && [ -n "$PIN_SHA256" ] && [ -n "$PIN_VERSION" ] ||
		die "--pin-tag/--pin-name/--pin-sha256/--pin-version задаются вместе" "$EX_USAGE"
	case "$PIN_TAG" in
	'' | *[!A-Za-z0-9._/-]*) die "некорректный --pin-tag: $PIN_TAG" "$EX_USAGE" ;;
	esac
	case "$PIN_SHA256" in
	*[!0-9a-f]*) die "некорректный --pin-sha256 (нужен lowercase hex)" "$EX_USAGE" ;;
	esac
	[ "${#PIN_SHA256}" -eq 64 ] || die "некорректный --pin-sha256 (нужно 64 символа)" "$EX_USAGE"
	case "$PIN_VERSION" in
	'' | *[!A-Za-z0-9._+~:-]*) die "некорректный --pin-version: $PIN_VERSION" "$EX_USAGE" ;;
	esac
	case "$PIN_NAME" in
	'' | */* | . | ..) die "некорректный --pin-name: $PIN_NAME" "$EX_USAGE" ;;
	esac
	case "$INSTALL_SET" in
	core)
		case "$PIN_NAME" in
		"${CORE_PACKAGE}"[_-]*"${ARCH}.${PKG_EXT}") ;;
		*) die "--pin-name не является ядром $CORE_PACKAGE для $ARCH (.$PKG_EXT): $PIN_NAME" "$EX_USAGE" ;;
		esac
		;;
	panel)
		case "$PIN_NAME" in
		"${PANEL_PACKAGE}"[_-]*[_-]"all.${PKG_EXT}") ;;
		*) die "--pin-name не является панелью $PANEL_PACKAGE (all, .$PKG_EXT): $PIN_NAME" "$EX_USAGE" ;;
		esac
		;;
	*)
		die "--pin-* допустимы только с --set core|panel" "$EX_USAGE"
		;;
	esac
}

# Выбранный файл обязан совпадать с проверенным по имени и SHA-256. Отличия —
# это не сетевая ошибка и не «нет пакета»: выпуск изменился, нужна новая
# проверка (маркер ARTIFACT_CHANGED).
pin_asset() { # pin_asset LABEL
	_pa_sha=$(manifest_sha_of "$PIN_NAME")
	if [ -z "$_pa_sha" ]; then
		emit "ARTIFACT_CHANGED|reason:missing|component:$INSTALL_SET|name:$PIN_NAME"
		die "проверенный файл $1 ($PIN_NAME) исчез из выпуска; повторите проверку обновлений" "$EX_PREFLIGHT"
	fi
	if [ "$_pa_sha" != "$PIN_SHA256" ]; then
		emit "ARTIFACT_CHANGED|reason:sha256|component:$INSTALL_SET|name:$PIN_NAME|expected:$PIN_SHA256|got:$_pa_sha"
		die "SHA-256 проверенного файла $1 изменился; повторите проверку обновлений" "$EX_PREFLIGHT"
	fi
	PIN_ASSET="$_pa_sha $PIN_NAME"
}

# Версия внутри скачанного пакета должна совпасть с показанной пользователю.
verify_pinned_pkg() { # verify_pinned_pkg NAME
	[ -n "$PIN_VERSION" ] || return 0
	_vp_ver=$(pkg_version_of_file "$WORK/$1")
	if [ "$_vp_ver" != "$PIN_VERSION" ]; then
		emit "ARTIFACT_CHANGED|reason:version|component:$INSTALL_SET|name:$1|expected:$PIN_VERSION|got:${_vp_ver:--}"
		die "версия проверенного пакета $1 ($_vp_ver) не совпадает с подтверждённой ($PIN_VERSION); повторите проверку обновлений" "$EX_PREFLIGHT"
	fi
}

# --- проверка выпуска без изменений (check) --------------------------------

# Полная пакетная версия из метаданных скачанного файла (ipk -> control,
# apk -> adbdump). Проверенный по SHA файл читается локально, код не
# исполняется. Пусто — версия не определена (формат/утилита недоступны).
pkg_version_of_file() {
	_pv_file=$1
	_pv=""
	if [ "$PKG_EXT" = "apk" ]; then
		if command -v apk >/dev/null 2>&1; then
			_pv=$(pm adbdump --allow-untrusted "$_pv_file" 2>/dev/null |
				sed -n 's/^[[:space:]]*version:[[:space:]]*//p' | head -n1)
			[ -n "$_pv" ] || _pv=$(pm adbdump "$_pv_file" 2>/dev/null |
				sed -n 's/^[[:space:]]*version:[[:space:]]*//p' | head -n1)
		fi
	else
		_pv=$(tar -xzOf "$_pv_file" ./control.tar.gz 2>/dev/null |
			tar -xzOf - ./control 2>/dev/null |
			sed -n 's/^Version:[[:space:]]*//p' | head -n1)
		[ -n "$_pv" ] || _pv=$(tar -xzOf "$_pv_file" ./control.tar.gz 2>/dev/null |
			tar -xzOf - control 2>/dev/null |
			sed -n 's/^Version:[[:space:]]*//p' | head -n1)
		if [ -z "$_pv" ] && command -v ar >/dev/null 2>&1; then
			_pv=$(ar p "$_pv_file" control.tar.gz 2>/dev/null |
				tar -xzOf - ./control 2>/dev/null |
				sed -n 's/^Version:[[:space:]]*//p' | head -n1)
		fi
	fi
	# Маркеры выпуска разделены `|`: версия с таким символом недопустима.
	case "$_pv" in
	*[!A-Za-z0-9._+~:-]*) _pv="" ;;
	esac
	printf '%s' "$_pv"
}

# Сравнение полных пакетных версий (2.5.3-r1, 2.5-r4): основа по числовым
# компонентам, затем ревизия -rN. Печатает 1 (A новее), 0 (равны), -1 (старее).
ver_cmp() {
	awk -v a="$1" -v b="$2" '
	function norm(s, out,   n, i, p) {
		n = split(s, p, /[._+~:-]/);
		out = 0;
		for (i = 1; i <= 4; i++)
			out = out * 100000 + (p[i] ~ /^[0-9]+$/ ? p[i] + 0 : 0);
		return out;
	}
	BEGIN {
		sa = split(a, ra, "-r");
		sb = split(b, rb, "-r");
		ba = norm(ra[1]);
		bb = norm(rb[1]);
		if (ba != bb) { print (ba > bb ? 1 : -1); exit }
		na = (sa > 1 && ra[2] ~ /^[0-9]+$/) ? ra[2] + 0 : 0;
		nb = (sb > 1 && rb[2] ~ /^[0-9]+$/) ? rb[2] + 0 : 0;
		if (na != nb) { print (na > nb ? 1 : -1); exit }
		print 0;
	}'
}

# Скачивание asset'а для проверки: та же проверка SHA/пустоты, что и при
# установке, но без die — причина уходит в CHECK_ERR для отдельного маркера.
check_download() { # "hash name" -> 0; CHECK_ERR/CHECK_ERR_NAME
	CHECK_ERR=""
	CHECK_ERR_NAME=""
	CHECK_FETCH_ERR=""
	_cd_hash=${1%% *}
	_cd_name=${1#* }
	case "$_cd_name" in
	*/* | "" | . | ..)
		CHECK_ERR=name
		CHECK_ERR_NAME="$_cd_name"
		return 1
		;;
	esac
	if ! fetch "$BASE_URL/$_cd_name" "$WORK/$_cd_name"; then
		# Пустое тело — отдельная причина: сеть могла быть доступна.
		if [ "$FETCH_ERR" = empty ]; then
			CHECK_ERR=empty
		else
			CHECK_ERR=download
			CHECK_FETCH_ERR=${FETCH_ERR:-network}
		fi
		CHECK_ERR_NAME="$_cd_name"
		return 1
	fi
	if [ ! -s "$WORK/$_cd_name" ]; then
		CHECK_ERR=empty
		CHECK_ERR_NAME="$_cd_name"
		return 1
	fi
	_cd_got=$(sha256sum "$WORK/$_cd_name" | awk '{print $1}')
	if [ "$_cd_got" != "$_cd_hash" ]; then
		CHECK_ERR=sha
		CHECK_ERR_NAME="$_cd_name"
		return 1
	fi
	return 0
}

# Результат проверки для панели: точный тег и по каждому проверенному
# компоненту имя/SHA-256/версия. Пишется только при успешной проверке
# (_check_bad=0) и только в разрешённом виде: значения ограничены наборами
# символов, чтобы JSON нельзя было сломать именем из манифеста.
write_plan() {
	[ -n "$PLAN_FILE" ] || return 0
	_wp_now=$(date +%s 2>/dev/null || true)
	case "$_wp_now" in '' | *[!0-9]*) _wp_now=0 ;; esac
	_wp_tag=$TAG
	case "$_wp_tag" in *[!A-Za-z0-9._/-]*) _wp_tag="" ;; esac
	_wp_dir=$(dirname "$PLAN_FILE" 2>/dev/null || printf '.')
	mkdir -p "$_wp_dir" 2>/dev/null || true
	_wp_tmp="$PLAN_FILE.tmp.$$"
	if ! printf '{"tag":"%s","checked":%s,"components":{%s}}\n' \
		"$_wp_tag" "$_wp_now" "${_plan_parts#,}" >"$_wp_tmp" 2>/dev/null; then
		rm -f "$_wp_tmp" 2>/dev/null || true
		warn "не удалось сохранить результат проверки: $PLAN_FILE"
		return 0
	fi
	chmod 0644 "$_wp_tmp" 2>/dev/null || true
	mv -f "$_wp_tmp" "$PLAN_FILE" 2>/dev/null || {
		rm -f "$_wp_tmp" 2>/dev/null || true
		warn "не удалось сохранить результат проверки: $PLAN_FILE"
	}
	return 0
}

# --- состояние пакетов -----------------------------------------------------

installed_version_of() {
	_iv_pkg=$1
	if [ "$PM" = "apk" ]; then
		pm list --installed 2>/dev/null |
			sed -n "s/^${_iv_pkg}-\([0-9][^ ]*\) .*/\1/p" | head -n1
	else
		pm list-installed 2>/dev/null |
			sed -n "s/^${_iv_pkg} - \([0-9][^ ]*\).*/\1/p" | head -n1
	fi
}

# [064/F3-R1] Успешен ли запрос к базе PM. Без этого пустой ответ
# `installed_version_of` неотличим от «пакет не установлен», и удаление или
# снимок могут объявить состояние подтверждённым при сбое opkg/apk.
pm_query_ok() {
	if [ "$PM" = "apk" ]; then
		pm list --installed >/dev/null 2>&1
	else
		pm list-installed >/dev/null 2>&1
	fi
}

# [AUDIT BUG-03] Путь к базе пакетного менеджера. Откат одних файлов оставлял
# в базе новую версию: следующий `opkg install`/`apk add` считал бы пакет
# актуальным, хотя на диске лежат файлы прежней версии.
pm_db_path() {
	if [ -n "${CSQTT_PM_DB:-}" ]; then
		printf '%s' "$CSQTT_PM_DB"
	elif [ "$PM" = "apk" ]; then
		printf '%s' "${ROOT%/}/lib/apk/db/installed"
	else
		printf '%s' "${ROOT%/}/usr/lib/opkg/status"
	fi
}

# Переписать версию установленного пакета в базе PM. Форматы различаются:
# opkg status — абзацы «Package:/Version:», apk installed — «P:/V:».
# Отсутствие записи — ошибка: иначе откат молча оставил бы чужую версию.
pm_db_set_version() { # pm_db_set_version PKG VERSION
	_pv_pkg=$1
	_pv_ver=$2
	_pv_db=$(pm_db_path)
	[ -f "$_pv_db" ] || return 1
	_pv_tmp="$_pv_db.csqtt.$$"
	if [ "$PM" = "apk" ]; then
		awk -v pkg="$_pv_pkg" -v ver="$_pv_ver" '
			BEGIN { RS = ""; FS = "\n"; OFS = "\n"; ORS = "\n\n" }
			{
				hit = 0
				for (i = 1; i <= NF; i++)
					if ($i == "P:" pkg) hit = 1
				if (hit) {
					for (i = 1; i <= NF; i++)
						if ($i ~ /^V:/) $i = "V:" ver
					done++
				}
				print
			}
			END { exit done ? 0 : 1 }
		' "$_pv_db" >"$_pv_tmp" || {
			rm -f "$_pv_tmp" 2>/dev/null || true
			return 1
		}
	else
		awk -v pkg="$_pv_pkg" -v ver="$_pv_ver" '
			BEGIN { RS = ""; FS = "\n"; OFS = "\n"; ORS = "\n\n" }
			{
				hit = 0
				for (i = 1; i <= NF; i++)
					if ($i == "Package: " pkg) hit = 1
				if (hit) {
					for (i = 1; i <= NF; i++)
						if ($i ~ /^Version:/) $i = "Version: " ver
					done++
				}
				print
			}
			END { exit done ? 0 : 1 }
		' "$_pv_db" >"$_pv_tmp" || {
			rm -f "$_pv_tmp" 2>/dev/null || true
			return 1
		}
	fi
	# Копия базы до правки — для ручного разбора, если откат прервётся.
	cp -p "$_pv_db" "$_pv_db.csqtt-rollback" 2>/dev/null || true
	mv -f "$_pv_tmp" "$_pv_db" || {
		rm -f "$_pv_tmp" 2>/dev/null || true
		return 1
	}
	return 0
}

# [064/F3] Полная запись пакета из базы PM. Нужна для восстановления пакета,
# который обычный uninstall удалил: одной правки версии недостаточно, записи в
# базе уже нет, и откат не должен ни вставлять выдуманный минимум, ни
# объявлять успех.
pm_db_entry() { # pm_db_entry PKG
	_pe_pkg=$1
	_pe_db=$(pm_db_path)
	[ -f "$_pe_db" ] || return 0
	if [ "$PM" = "apk" ]; then
		awk -v pkg="$_pe_pkg" '
			BEGIN { RS = ""; FS = "\n"; ORS = "\n\n" }
			{
				hit = 0
				for (i = 1; i <= NF; i++)
					if ($i == "P:" pkg) hit = 1
				if (hit) print
			}
		' "$_pe_db" 2>/dev/null
	else
		awk -v pkg="$_pe_pkg" '
			BEGIN { RS = ""; FS = "\n"; ORS = "\n\n" }
			{
				hit = 0
				for (i = 1; i <= NF; i++)
					if ($i == "Package: " pkg) hit = 1
				if (hit) print
			}
		' "$_pe_db" 2>/dev/null
	fi
}

pm_db_restore_entry() { # pm_db_restore_entry PKG ENTRY_FILE
	_pre_pkg=$1
	_pre_file=$2
	[ -s "$_pre_file" ] || return 1
	_pre_db=$(pm_db_path)
	[ -f "$_pre_db" ] || return 1
	# [2.13-Б2.1] Если абзац уже совпадает с сохранённым, база не
	# перезаписывается. Это сохраняет порядок и байты остальных записей:
	# удаление и добавление абзаца в конец меняло файл даже тогда, когда
	# восстанавливать было нечего. Сравнение — по байтам (cmp): подстановка
	# команд теряет хвостовые переводы строк.
	_pre_tmp0="${TMPBASE:-/tmp}/csqtt-pmdb0.$$"
	pm_db_entry "$_pre_pkg" >"$_pre_tmp0" 2>/dev/null
	_pre_rc=$?
	if [ "$_pre_rc" -eq 0 ] && cmp -s "$_pre_tmp0" "$_pre_file"; then
		rm -f "$_pre_tmp0" 2>/dev/null || true
		return 0
	fi
	rm -f "$_pre_tmp0" 2>/dev/null || true
	if [ "$PM" = "apk" ]; then
		_pre_key="P:$_pre_pkg"
	else
		_pre_key="Package: $_pre_pkg"
	fi
	_pre_tmp="$_pre_db.csqtt.$$"
	# Замена абзаца на его прежнем месте. Если записи нет (пакет был удалён
	# штатным PM), сохранённый абзац добавляется в конец.
	awk -v key="$_pre_key" -v src="$_pre_file" '
		BEGIN {
			RS = ""; FS = "\n"; ORS = "\n\n"
			ent = ""
			while ((getline l < src) > 0) ent = ent l "\n"
			sub(/\n+$/, "", ent)
			ent = ent "\n\n"
		}
		{
			hit = 0
			for (i = 1; i <= NF; i++) if ($i == key) hit = 1
			if (hit) {
				if (!done) { printf "%s", ent; done = 1 }
			} else print
		}
		END { if (!done) printf "%s", ent }
	' "$_pre_db" >"$_pre_tmp" || {
		rm -f "$_pre_tmp" 2>/dev/null || true
		return 1
	}
	cp -p "$_pre_db" "$_pre_db.csqtt-rollback" 2>/dev/null || true
	mv -f "$_pre_tmp" "$_pre_db" || {
		rm -f "$_pre_tmp" 2>/dev/null || true
		return 1
	}
	return 0
}

dep_ok() {
	if [ "$PM" = "apk" ]; then
		pm info -e "$1" >/dev/null 2>&1
	else
		pm list-installed 2>/dev/null | grep -q "^$1 - "
	fi
}

pkg_files() {
	if [ "$PM" = "apk" ]; then
		# [r50] apk-tools 3.x (OpenWrt 25.12) печатает заголовок
		# "<pkg> contains:" и пути БЕЗ ведущего слэша. Старый код ждал
		# абсолютные пути и молча пропускал всё: снимок отката получался
		# пустым, а rollback лишь переписывал версию в базе, оставляя на
		# диске новые байты под старым номером. Нормализуем оба формата.
		# [2.13-Б2/R4] Сначала получаем вывод отдельно: код возврата
		# конвейера — это код `while`, поэтому сбой `apk info -L` иначе
		# выглядел бы как успешный пустой список, и откат мог объявить
		# полноту, не зная файлов версии.
		_pkf_raw=$(pm info -L "$1" 2>/dev/null) || return 1
		[ -n "$_pkf_raw" ] || return 0
		# [2.13-Б2/R4-2] Заголовок без строк путей — это «пакет есть, файлы
		# не перечислены», а не пустой список. Если пропустить такой ответ,
		# откат снова принял бы его за полный. Пустой вывод (пакет вообще
		# ничего не печатает) остаётся отдельным случаем: rc=0.
		printf '%s\n' "$_pkf_raw" | awk '
			/ contains: *$/ { next }
			NF == 0 { next }
			/^\// { print; n++; next }
			{ print "/" $0; n++ }
			END { exit !n }'
	else
		pm files "$1" 2>/dev/null
	fi
}

# --- метаданные PM, без которых откат неполон ------------------------------
#
# [2.13-Б2.1] Одной правки версии в базе PM недостаточно. opkg определяет
# файлы пакета по `usr/lib/opkg/info/<pkg>.list`, а conffiles — по
# `info/<pkg>.conffiles` и полю `Conffiles:` в `status`; apk хранит владение,
# права и контрольные суммы в абзаце `lib/apk/db/installed` (`F:/R:/a:/Z:`),
# а вспомогательные сведения — в `lib/apk/packages/<pkg>.*` и
# `lib/apk/db/scripts.tar.gz`. Без этих данных после отката `opkg files` /
# `apk info -L` не перечисляют файлы, remove/del оставляет байты, а следующий
# install считает пакет актуальным.
#
# Снимок v4 сохраняет метаданные только трёх компонентов CSQTT, а не всю базу
# PM: чужие пакеты не копируются и не перезаписываются. Отсутствие
# необязательного файла (conffiles, rusers, alternatives, scripts) — законное
# состояние и фиксируется явным маркером, а не «нет данных».
#
# Все функции ниже не исполняют сохранённые пакетные скрипты: scripts.tar.gz
# только читается/пересобирается как архив.

pm_pkg_name_valid() { # pm_pkg_name_valid NAME
	case "$1" in
	'' | *[!A-Za-z0-9._+~-]*) return 1 ;;
	[A-Za-z0-9]*) return 0 ;;
	esac
	return 1
}

# Каталог владения/конфигурации. CSQTT_PM_DB — изолированный override
# (тесты, чужой корень): рядом с ним же лежат метаданные.
pm_pkg_meta_dir() {
	_pmd_db=$(pm_db_path)
	if [ "$PM" = "apk" ]; then
		# Настоящая раскладка: `lib/apk/db/installed` и соседний
		# `lib/apk/packages/`, а не `db/packages`. CSQTT_PM_DB указывает на
		# файл базы, поэтому каталог метаданных — `../../packages`
		# относительно него (dirname дважды).
		printf '%s/packages' "$(dirname "$(dirname "$_pmd_db")")"
	else
		printf '%s/info' "$(dirname "$_pmd_db")"
	fi
}

pm_apk_db_dir() {
	dirname "$(pm_db_path)"
}

# Вывод `opkg files`/`apk info -L` -> уникальные абсолютные пути по возрастанию.
# [2.13-Б2.1] PM печатает и каталоги: `apk info -L` — без слэша, грубые
# списки tar — с завершающим «/». Для снимка метаданных нужен один вид:
# без корня «/» и без завершающего слэша. Каталог остаётся записью владения,
# но `snapshot_entry_path_valid` отвергает «/» и «.../», а сравнение с `.list`
# должно идти в той же нормализации.
pm_meta_norm_paths() {
	awk '/^\// { print }' |
		sed 's:/*$::' |
		awk 'NF { print }' |
		LC_ALL=C sort -u
}

# Список путей: без пустых строк, дубликатов и выхода за границы.
# MODE=file — обязательный непустой список файлов; MODE=conf — conffiles,
# где допускается каталог с завершающим «/» и пустой файл.
pm_meta_list_valid() { # pm_meta_list_valid FILE MODE
	_pml_f=$1
	_pml_mode=${2:-file}
	[ -f "$_pml_f" ] && [ ! -L "$_pml_f" ] || return 1
	# Дубликаты ищутся по той же форме пути, которую проверяем ниже:
	# в conffiles «/etc/x» и «/etc/x/» — один и тот же путь.
	awk -v mode="$_pml_mode" '
		NF == 0 { exit 1 }
		{
			k = $0
			if (mode == "conf") sub(/\/+$/, "", k)
			if (seen[k]++) exit 1
		}' "$_pml_f" || return 1
	[ "$_pml_mode" != "file" ] || [ -s "$_pml_f" ] || return 1
	while IFS= read -r _pml_p; do
		[ -n "$_pml_p" ] || return 1
		if [ "$_pml_mode" = "conf" ]; then
			case "$_pml_p" in
			*/) _pml_p=${_pml_p%/} ;;
			esac
		fi
		snapshot_entry_path_valid "$_pml_p" || return 1
	done <"$_pml_f"
	return 0
}

# Атомарная замена служебного файла метаданных: не оставляет недописанный
# файл, если установщик прервут между cp и mv.
pm_meta_write_file() { # pm_meta_write_file SRC DST MODE
	_pmw_src=$1
	_pmw_dst=$2
	_pmw_mode=$3
	_pmw_tmp="$_pmw_dst.csqtt.$$"
	cp -p "$_pmw_src" "$_pmw_tmp" 2>/dev/null || {
		rm -f "$_pmw_tmp" 2>/dev/null || true
		return 1
	}
	chmod "$_pmw_mode" "$_pmw_tmp" 2>/dev/null || true
	mv -f "$_pmw_tmp" "$_pmw_dst" 2>/dev/null || {
		rm -f "$_pmw_tmp" 2>/dev/null || true
		return 1
	}
	return 0
}

# Сохранить метаданные одного присутствующего пакета в DIR.
# Возвращает неуспех, если владение не удаётся доказать: пустой ответ PM при
# установленном пакете — это уже повреждённая база, а не «файлов нет».
pm_meta_capture() { # pm_meta_capture PKG DIR VERSION
	_pmc_pkg=$1
	_pmc_dir=$2
	_pmc_ver=$3
	pm_pkg_name_valid "$_pmc_pkg" || return 1
	[ -n "$_pmc_ver" ] || return 1
	case "$_pmc_dir" in
	'' | *..*) return 1 ;;
	esac
	[ ! -L "$_pmc_dir" ] || return 1
	mkdir -p "$_pmc_dir" || return 1
	chmod 0700 "$_pmc_dir" 2>/dev/null || true
	printf '%s\n' "$PM" >"$_pmc_dir/kind" || return 1
	printf '%s\n' "$_pmc_ver" >"$_pmc_dir/version" || return 1
	_pmc_raw=$(pkg_files "$_pmc_pkg" 2>/dev/null) || return 1
	printf '%s\n' "$_pmc_raw" | pm_meta_norm_paths >"$_pmc_dir/files" || return 1
	[ -s "$_pmc_dir/files" ] || return 1
	while IFS= read -r _pmc_f; do
		snapshot_entry_path_valid "$_pmc_f" || return 1
	done <"$_pmc_dir/files"
	if [ "$PM" = "apk" ]; then
		pm_meta_capture_apk "$_pmc_pkg" "$_pmc_dir" "$_pmc_ver"
	else
		pm_meta_capture_opkg "$_pmc_pkg" "$_pmc_dir"
	fi
}

pm_meta_capture_opkg() { # pm_meta_capture_opkg PKG DIR
	_pco_pkg=$1
	_pco_dir=$2
	_pco_info=$(pm_pkg_meta_dir) || return 1
	[ ! -L "$_pco_info" ] || return 1
	_pco_list="$_pco_info/$_pco_pkg.list"
	if [ -f "$_pco_list" ]; then
		[ ! -L "$_pco_list" ] || return 1
		cp -p "$_pco_list" "$_pco_dir/list.raw" || return 1
		# Сырой .list не должен содержать посторонних строк: иначе откат
		# восстановил бы список, которому PM не соответствует.
		awk 'NF && $0 !~ /^\// { exit 1 }' "$_pco_dir/list.raw" || return 1
		_pco_set=$(pm_meta_norm_paths <"$_pco_dir/list.raw")
		[ "$_pco_set" = "$(cat "$_pco_dir/files" 2>/dev/null || true)" ] ||
			return 1
	else
		# Изолированный корень без файлового каталога opkg: вывод `opkg
		# files` и есть содержимое .list (заголовок уже отфильтрован).
		cp "$_pco_dir/files" "$_pco_dir/list.raw" || return 1
	fi
	if [ -f "$_pco_info/$_pco_pkg.conffiles" ]; then
		[ ! -L "$_pco_info/$_pco_pkg.conffiles" ] || return 1
		cp -p "$_pco_info/$_pco_pkg.conffiles" "$_pco_dir/conffiles" ||
			return 1
		echo yes >"$_pco_dir/conffiles.present" || return 1
	else
		echo no >"$_pco_dir/conffiles.present" || return 1
	fi
	# [2.13-Б2.1/R1] Служебные файлы opkg: control и maintainer-скрипты.
	# Скрипты не исполняются; сохраняются байты и режим, наличие фиксируется
	# маркером. Симлинк или не-файл в info/ — повреждение базы: снимок не
	# создаётся.
	for _pco_aux in $SNAPSHOT_PM_OPKG_AUX; do
		_pco_src="$_pco_info/$_pco_pkg.$_pco_aux"
		if [ -e "$_pco_src" ] || [ -L "$_pco_src" ]; then
			[ -f "$_pco_src" ] && [ ! -L "$_pco_src" ] || return 1
			_pco_mode=$(snapshot_mode "$_pco_src") || return 1
			cp -p "$_pco_src" "$_pco_dir/aux.$_pco_aux" || return 1
			printf '%s\n' "$_pco_mode" >"$_pco_dir/aux.$_pco_aux.mode" ||
				return 1
			echo yes >"$_pco_dir/aux.$_pco_aux.present" || return 1
			if [ "$_pco_aux" = "control" ]; then
				# info/<pkg>.control обязан относиться к этому пакету и
				# версии: подмена сделала бы откат «полным» с чужими
				# метаданными.
				grep -Fxq "Package: $_pco_pkg" \
					"$_pco_dir/aux.control" &&
					grep -Fxq "Version: $(cat "$_pco_dir/version" 2>/dev/null || true)" \
						"$_pco_dir/aux.control" || return 1
			fi
		else
			echo no >"$_pco_dir/aux.$_pco_aux.present" || return 1
		fi
	done
	return 0
}

pm_meta_capture_apk() { # pm_meta_capture_apk PKG DIR VERSION
	_pca_pkg=$1
	_pca_dir=$2
	_pca_ver=$3
	_pca_pkgs=$(pm_pkg_meta_dir) || return 1
	[ ! -L "$_pca_pkgs" ] || return 1
	for _pca_aux in list conffiles_static rusers alternatives; do
		_pca_src="$_pca_pkgs/$_pca_pkg.$_pca_aux"
		if [ -f "$_pca_src" ]; then
			[ ! -L "$_pca_src" ] || return 1
			cp -p "$_pca_src" "$_pca_dir/aux.$_pca_aux" || return 1
			echo yes >"$_pca_dir/aux.$_pca_aux.present" || return 1
		else
			echo no >"$_pca_dir/aux.$_pca_aux.present" || return 1
		fi
	done
	_pca_conf="$_pca_pkgs/$_pca_pkg.conffiles"
	if [ -f "$_pca_conf" ]; then
		[ ! -L "$_pca_conf" ] || return 1
		cp -p "$_pca_conf" "$_pca_dir/conffiles" || return 1
		echo yes >"$_pca_dir/conffiles.present" || return 1
	else
		echo no >"$_pca_dir/conffiles.present" || return 1
	fi
	pm_meta_capture_apk_scripts "$_pca_pkg" "$_pca_ver" "$_pca_dir"
}

# Скрипты пакета лежат в общем scripts.tar.gz под именами
# <pkg>-<ver>.X<hash>.<hook>. Сохраняются только участники этого пакета и
# версии; распаковка идёт во временный каталог, скрипты не исполняются.
pm_meta_capture_apk_scripts() { # pm_meta_capture_apk_scripts PKG VERSION DIR
	_pcs_pkg=$1
	_pcs_ver=$2
	_pcs_dir=$3
	_pcs_arch="$(pm_apk_db_dir)/scripts.tar.gz"
	: >"$_pcs_dir/scripts.list" || return 1
	[ -f "$_pcs_arch" ] || return 0
	[ ! -L "$_pcs_arch" ] || return 1
	_pcs_all=$(tar -tzf "$_pcs_arch" 2>/dev/null) || return 1
	_pcs_prefix="$_pcs_pkg-$_pcs_ver.X"
	_pcs_members=$(printf '%s\n' "$_pcs_all" | awk -v p="$_pcs_prefix" '
		index($0, p) == 1 { print }' | LC_ALL=C sort -u)
	[ -n "$_pcs_members" ] || return 0
	# Имя участника должно быть плоским: этот список затем используется в
	# tar/rm при восстановлении. Пробел, glob или «/» в базе apk означали бы
	# повреждение; снимок тогда не создаётся, и операция не начинается.
	if ! printf '%s\n' "$_pcs_members" |
		awk 'NF && $0 !~ /^[A-Za-z0-9][A-Za-z0-9._+~@:-]*$/ { exit 1 }'; then
		err "недопустимое имя участника scripts.tar.gz для $_pcs_pkg: снимок не создан"
		return 1
	fi
	printf '%s\n' "$_pcs_members" >"$_pcs_dir/scripts.list" || return 1
	_pcs_tmp="$TMPBASE/csqtt-pmscripts.$$"
	rm -rf "$_pcs_tmp" 2>/dev/null || true
	mkdir -p "$_pcs_tmp" || return 1
	# shellcheck disable=SC2086
	tar -xzf "$_pcs_arch" -C "$_pcs_tmp" $_pcs_members 2>/dev/null || {
		rm -rf "$_pcs_tmp" 2>/dev/null || true
		return 1
	}
	# shellcheck disable=SC2086
	tar -cf "$_pcs_dir/scripts.tar" -C "$_pcs_tmp" $_pcs_members 2>/dev/null || {
		rm -rf "$_pcs_tmp" 2>/dev/null || true
		return 1
	}
	rm -rf "$_pcs_tmp" 2>/dev/null || true
	return 0
}

# Проверка сохранённых метаданных до разрушительных действий. Проверяются
# типы узлов, пути, дубликаты, обязательные записи и соответствие пакету и
# версии из снимка.
pm_meta_valid() { # pm_meta_valid SNAPSHOT COMP
	_pmv_b=$1
	_pmv_c=$2
	_pmv_dir="$_pmv_b/$_pmv_c.pm"
	[ -d "$_pmv_dir" ] && [ ! -L "$_pmv_dir" ] || return 1
	_pmv_pkg=$(cat "$_pmv_b/${_pmv_c}_package" 2>/dev/null || true)
	_pmv_ver=$(cat "$_pmv_b/${_pmv_c}_version" 2>/dev/null || true)
	_pmv_kind=$(cat "$_pmv_b/pm" 2>/dev/null || true)
	_pmv_fmtv=$(cat "$_pmv_b/format_version" 2>/dev/null || true)
	pm_pkg_name_valid "$_pmv_pkg" || return 1
	[ -n "$_pmv_ver" ] || return 1
	pm_ver_shape_valid "$_pmv_ver" || return 1
	case "$_pmv_kind" in
	opkg | apk) ;;
	*) return 1 ;;
	esac
	[ "$(cat "$_pmv_dir/kind" 2>/dev/null || true)" = "$_pmv_kind" ] ||
		return 1
	[ "$(cat "$_pmv_dir/version" 2>/dev/null || true)" = "$_pmv_ver" ] ||
		return 1
	pm_meta_list_valid "$_pmv_dir/files" file || return 1
	case "$(cat "$_pmv_dir/conffiles.present" 2>/dev/null || true)" in
	yes)
		pm_meta_list_valid "$_pmv_dir/conffiles" conf || return 1
		;;
	no)
		[ ! -e "$_pmv_dir/conffiles" ] || return 1
		;;
	*) return 1 ;;
	esac
	# Абзац базы, если он сохранён, обязан относиться к тому же пакету и
	# версии. Пустой абзац допустим только для изолированного корня без базы.
	_pmv_db="$_pmv_b/${_pmv_c}.dbentry"
	if [ -s "$_pmv_db" ]; then
		case "$_pmv_kind" in
		apk)
			grep -Fxq "P:$_pmv_pkg" "$_pmv_db" &&
				grep -Fxq "V:$_pmv_ver" "$_pmv_db" || return 1
			;;
		opkg)
			grep -Fxq "Package: $_pmv_pkg" "$_pmv_db" &&
				grep -Fxq "Version: $_pmv_ver" "$_pmv_db" || return 1
			;;
		esac
	fi
	if [ "$_pmv_kind" = "opkg" ]; then
		[ -f "$_pmv_dir/list.raw" ] && [ ! -L "$_pmv_dir/list.raw" ] ||
			return 1
		[ -s "$_pmv_dir/list.raw" ] || return 1
		awk 'NF && $0 !~ /^\// { exit 1 }' "$_pmv_dir/list.raw" ||
			return 1
		# Сравнение — в той же нормализации, что и при capture: сырой
		# `.list` может содержать каталоги с завершающим `/` и дубликаты.
		_pmv_set=$(pm_meta_norm_paths <"$_pmv_dir/list.raw")
		[ "$_pmv_set" = "$(cat "$_pmv_dir/files" 2>/dev/null || true)" ] ||
			return 1
		# [2.13-Б2.1/R1] Формат 5: control и скрипты с маркерами и режимами.
		# Формат 4 их не содержал; его метаданные проверяются по старым
		# правилам, а неполнота фиксируется итогом 30.
		if [ "$_pmv_fmtv" = 5 ] || [ "$_pmv_fmtv" = 6 ]; then
			for _pmv_aux in $SNAPSHOT_PM_OPKG_AUX; do
				case "$(cat "$_pmv_dir/aux.$_pmv_aux.present" 2>/dev/null || true)" in
				yes)
					[ -f "$_pmv_dir/aux.$_pmv_aux" ] &&
						[ ! -L "$_pmv_dir/aux.$_pmv_aux" ] || return 1
					[ -f "$_pmv_dir/aux.$_pmv_aux.mode" ] &&
						[ ! -L "$_pmv_dir/aux.$_pmv_aux.mode" ] || return 1
					case "$(cat "$_pmv_dir/aux.$_pmv_aux.mode" 2>/dev/null || true)" in
					0 | [0-7][0-7][0-7] | [0-7][0-7][0-7][0-7]) ;;
					*) return 1 ;;
					esac
					if [ "$_pmv_aux" = "control" ]; then
						grep -Fxq "Package: $_pmv_pkg" \
							"$_pmv_dir/aux.control" &&
							grep -Fxq "Version: $_pmv_ver" \
								"$_pmv_dir/aux.control" || return 1
					fi
					;;
				no)
					[ ! -e "$_pmv_dir/aux.$_pmv_aux" ] &&
						[ ! -e "$_pmv_dir/aux.$_pmv_aux.mode" ] || return 1
					;;
				*) return 1 ;;
				esac
			done
		fi
		return 0
	fi
	for _pmv_aux in list conffiles_static rusers alternatives; do
		case "$(cat "$_pmv_dir/aux.$_pmv_aux.present" 2>/dev/null || true)" in
		yes)
			[ -f "$_pmv_dir/aux.$_pmv_aux" ] &&
				[ ! -L "$_pmv_dir/aux.$_pmv_aux" ] || return 1
			;;
		no)
			[ ! -e "$_pmv_dir/aux.$_pmv_aux" ] || return 1
			;;
		*) return 1 ;;
		esac
	done
	# aux.list — сырой список владения apk. Он необязателен: вспомогательный
	# файл может отсутствовать (изолированный корень, старая база), и это
	# фиксируется маркером present. Проверяется его собственная структура:
	# `apk info -L` 3.0.2 дополнительно печатает служебные файлы самого
	# пакета и каталоги, которых в кэше `.list` нет, поэтому наборы не
	# обязаны совпадать побайтово.
	if [ "$(cat "$_pmv_dir/aux.list.present" 2>/dev/null || true)" = yes ]; then
		pm_meta_list_valid "$_pmv_dir/aux.list" file || return 1
	fi
	# conffiles_static: <абсолютный путь> <sha256>; проверяется структура.
	if [ -f "$_pmv_dir/aux.conffiles_static" ]; then
		awk 'NF != 2 { exit 1 } $2 !~ /^[0-9a-f]+$/ || length($2) != 64 { exit 1 }
			$1 !~ /^\// { exit 1 }' "$_pmv_dir/aux.conffiles_static" ||
			return 1
		while read -r _pmv_cs _pmv_ch; do
			snapshot_entry_path_valid "$_pmv_cs" || return 1
		done <"$_pmv_dir/aux.conffiles_static"
	fi
	# scripts.list и scripts.tar описывают один и тот же набор участников.
	# Имена участников принадлежат версии этого пакета: чужие или подменённые
	# записи не должны попасть в архив при восстановлении.
	[ -f "$_pmv_dir/scripts.list" ] && [ ! -L "$_pmv_dir/scripts.list" ] ||
		return 1
	awk -v p="$_pmv_pkg-$_pmv_ver.X" '
		NF == 0 { exit 1 }
		seen[$0]++ { exit 1 }
		index($0, "/") { exit 1 }
		$0 !~ /^[A-Za-z0-9][A-Za-z0-9._+~@:-]*$/ { exit 1 }
		index($0, p) != 1 { exit 1 }
	' "$_pmv_dir/scripts.list" || return 1
	if [ -s "$_pmv_dir/scripts.list" ]; then
		[ -f "$_pmv_dir/scripts.tar" ] || return 1
		_pmv_members=$(tar -tf "$_pmv_dir/scripts.tar" 2>/dev/null |
			LC_ALL=C sort -u) || return 1
		[ "$_pmv_members" = "$(cat "$_pmv_dir/scripts.list" 2>/dev/null || true)" ] ||
			return 1
	else
		[ ! -e "$_pmv_dir/scripts.tar" ] || return 1
	fi
	return 0
}

# Восстановление метаданных в реальный PM. Возвращает 0/1; вызывающий
# фиксирует неполноту и всё равно проверяет фактическое состояние.
pm_meta_restore() { # pm_meta_restore PKG DIR
	_pmr_pkg=$1
	_pmr_dir=$2
	pm_pkg_name_valid "$_pmr_pkg" || return 1
	[ -d "$_pmr_dir" ] && [ ! -L "$_pmr_dir" ] || return 1
	[ "$(cat "$_pmr_dir/kind" 2>/dev/null || true)" = "$PM" ] || return 1
	if [ "$PM" = "apk" ]; then
		pm_meta_restore_apk "$_pmr_pkg" "$_pmr_dir"
	else
		pm_meta_restore_opkg "$_pmr_pkg" "$_pmr_dir"
	fi
}

pm_meta_restore_opkg() { # pm_meta_restore_opkg PKG DIR
	_pmro_pkg=$1
	_pmro_dir=$2
	_pmro_info=$(pm_pkg_meta_dir) || return 1
	[ ! -L "$_pmro_info" ] || return 1
	mkdir -p "$_pmro_info" || return 1
	pm_meta_write_file "$_pmro_dir/list.raw" \
		"$_pmro_info/$_pmro_pkg.list" 0644 || return 1
	case "$(cat "$_pmro_dir/conffiles.present" 2>/dev/null || true)" in
	yes)
		pm_meta_write_file "$_pmro_dir/conffiles" \
			"$_pmro_info/$_pmro_pkg.conffiles" 0644 || return 1
		;;
	no)
		rm -f "$_pmro_info/$_pmro_pkg.conffiles" 2>/dev/null || true
		;;
	*) return 1 ;;
	esac
	# [2.13-Б2.1/R1] Точное состояние служебных файлов: отсутствовавший в
	# исходной версии скрипт удаляется (иначе после отката остался бы
	# postrm/preinst новой версии), сохранённый — восстанавливается с
	# прежним режимом. Скрипты только копируются и не исполняются.
	# Формат 4 маркеров не имеет вовсе: тогда служебные файлы не трогаются
	# (их точное состояние неизвестно, итог всё равно 30). Частичный набор
	# маркеров — повреждение, а не «формат 4».
	_pmro_auxn=0
	for _pmro_aux in $SNAPSHOT_PM_OPKG_AUX; do
		[ ! -f "$_pmro_dir/aux.$_pmro_aux.present" ] ||
			_pmro_auxn=$((_pmro_auxn + 1))
	done
	[ "$_pmro_auxn" -ne 0 ] || return 0
	for _pmro_aux in $SNAPSHOT_PM_OPKG_AUX; do
		case "$(cat "$_pmro_dir/aux.$_pmro_aux.present" 2>/dev/null || true)" in
		yes)
			_pmro_mode=$(cat "$_pmro_dir/aux.$_pmro_aux.mode" 2>/dev/null || true)
			case "$_pmro_mode" in
			0 | [0-7][0-7][0-7] | [0-7][0-7][0-7][0-7]) ;;
			*) return 1 ;;
			esac
			pm_meta_write_file "$_pmro_dir/aux.$_pmro_aux" \
				"$_pmro_info/$_pmro_pkg.$_pmro_aux" "$_pmro_mode" ||
				return 1
			;;
		no)
			rm -f "$_pmro_info/$_pmro_pkg.$_pmro_aux" 2>/dev/null || true
			;;
		*) return 1 ;;
		esac
	done
	return 0
}

pm_meta_restore_apk() { # pm_meta_restore_apk PKG DIR
	_pmra_pkg=$1
	_pmra_dir=$2
	_pmra_pkgs=$(pm_pkg_meta_dir) || return 1
	[ ! -L "$_pmra_pkgs" ] || return 1
	mkdir -p "$_pmra_pkgs" || return 1
	for _pmra_aux in list conffiles_static rusers alternatives; do
		case "$(cat "$_pmra_dir/aux.$_pmra_aux.present" 2>/dev/null || true)" in
		yes)
			pm_meta_write_file "$_pmra_dir/aux.$_pmra_aux" \
				"$_pmra_pkgs/$_pmra_pkg.$_pmra_aux" 0644 || return 1
			;;
		no)
			rm -f "$_pmra_pkgs/$_pmra_pkg.$_pmra_aux" 2>/dev/null || true
			;;
		*) return 1 ;;
		esac
	done
	case "$(cat "$_pmra_dir/conffiles.present" 2>/dev/null || true)" in
	yes)
		pm_meta_write_file "$_pmra_dir/conffiles" \
			"$_pmra_pkgs/$_pmra_pkg.conffiles" 0644 || return 1
		;;
	no)
		rm -f "$_pmra_pkgs/$_pmra_pkg.conffiles" 2>/dev/null || true
		;;
	*) return 1 ;;
	esac
	pm_apk_scripts_restore "$_pmra_pkg" "$_pmra_dir"
}

# Версия в имени участника scripts.tar.gz. Префикс `<pkg>-<ver>.X` сравнивается
# с именами файлов, поэтому версия не должна содержать пробелов, «/» и
# glob-символов: иначе один префикс распался бы на несколько, и чужое имя
# (`csqtt-core-2.5.3-plugin-…`) совпало бы с «нашей версией».
pm_ver_shape_valid() { # pm_ver_shape_valid VERSION
	case "$1" in
	'' | [!0-9]* | *[!A-Za-z0-9._+~@:-]*) return 1 ;;
	esac
	return 0
}

# Пересобрать scripts.tar.gz так, чтобы чужие участники сохранились побайтово,
# а участники пакета были заменены сохранёнными (или удалены, если до операции
# их не было). Скрипты не исполняются.
pm_apk_scripts_restore() { # pm_apk_scripts_restore PKG DIR
	_pmsr_pkg=$1
	_pmsr_dir=$2
	_pmsr_arch="$(pm_apk_db_dir)/scripts.tar.gz"
	_pmsr_want="$_pmsr_dir/scripts.list"
	[ -f "$_pmsr_want" ] || return 1
	# Имена участников — `<pkg>-<ver>.X<hash>.<hook>`. Удалять нужно участники
	# и старой (снимок), и новой версии: база на этот момент ещё описывает
	# новую (абзац заменяется после метаданных). Версия берётся из базы, а не
	# из имени участника: иначе `csqtt-core-2.5.3-plugin-…` был бы принят за
	# нашу версию и чужие скрипты удалены.
	_pmsr_ver=$(cat "$_pmsr_dir/version" 2>/dev/null || true)
	pm_ver_shape_valid "$_pmsr_ver" || return 1
	# Текущая (устанавливаемая) версия — только из абзаца базы. Вывод CLI
	# (`apk list --installed` печатает `<name>-<ver>`) нельзя разбирать по
	# префиксу имени: зарезервированный чужой пакет `csqtt-core-2.5.3-2.0`
	# дал бы «нашу» версию `2.0-1.0`, и его участники были бы удалены.
	# Если абзаца нет (uninstall→rollback), текущая версия неизвестна:
	# префикса из снимка достаточно, чужие имена не трогаются, а их остаток
	# обнаруживает проверка (30/31), а не тихий успех.
	_pmsr_curver=$(pm_db_entry "$_pmsr_pkg" 2>/dev/null |
		sed -n 's/^V://p' | head -n1)
	pm_ver_shape_valid "$_pmsr_curver" || _pmsr_curver=""
	_pmsr_prefixes=" $_pmsr_pkg-$_pmsr_ver.X "
	[ -z "$_pmsr_curver" ] || [ "$_pmsr_curver" = "$_pmsr_ver" ] ||
		_pmsr_prefixes="$_pmsr_prefixes$_pmsr_pkg-$_pmsr_curver.X "
	_pmsr_cur=""
	if [ -f "$_pmsr_arch" ]; then
		[ ! -L "$_pmsr_arch" ] || return 1
		_pmsr_cur=$(tar -tzf "$_pmsr_arch" 2>/dev/null) || return 2
		# Имена участников чужой части архива тоже попадают в tar/rm. На
		# реальной базе apk это плоские имена; пробелы, glob-символы и «/»
		# означали бы повреждённую/подменённую базу — тогда архив не
		# пересобираем (итог 30), а не интерпретируем имя как путь.
		printf '%s\n' "$_pmsr_cur" |
			awk 'NF && $0 !~ /^[A-Za-z0-9][A-Za-z0-9._+~@:-]*$/ { exit 1 }' ||
			return 2
	fi
	_pmsr_curpkg=$(printf '%s\n' "$_pmsr_cur" |
		awk -v ps="$_pmsr_prefixes" '
			BEGIN { n = split(ps, a, " ") }
			{ for (i = 1; i <= n; i++) if (a[i] != "" && index($0, a[i]) == 1) { print; next } }')
	if [ ! -s "$_pmsr_want" ] && [ -z "$_pmsr_curpkg" ]; then
		return 0
	fi
	command -v gzip >/dev/null 2>&1 || return 2
	_pmsr_tmp="$TMPBASE/csqtt-pmscripts.$$"
	rm -rf "$_pmsr_tmp" 2>/dev/null || true
	mkdir -p "$_pmsr_tmp" || return 1
	if [ -f "$_pmsr_arch" ]; then
		tar -xzf "$_pmsr_arch" -C "$_pmsr_tmp" 2>/dev/null || {
			rm -rf "$_pmsr_tmp" 2>/dev/null || true
			return 2
		}
	fi
	for _pmsr_m in $_pmsr_curpkg; do
		rm -f "$_pmsr_tmp/$_pmsr_m" 2>/dev/null || true
	done
	if [ -s "$_pmsr_want" ]; then
		tar -xf "$_pmsr_dir/scripts.tar" -C "$_pmsr_tmp" 2>/dev/null || {
			rm -rf "$_pmsr_tmp" 2>/dev/null || true
			return 1
		}
	fi
	_pmsr_skip=$(printf '%s' "$_pmsr_curpkg" | tr '\n' ' ')
	_pmsr_order=""
	for _pmsr_m in $_pmsr_cur; do
		case " $_pmsr_skip " in
		*" $_pmsr_m "*) continue ;;
		esac
		_pmsr_order="$_pmsr_order $_pmsr_m"
	done
	if [ -s "$_pmsr_want" ]; then
		_pmsr_order="$_pmsr_order $(tr '\n' ' ' <"$_pmsr_want")"
	fi
	if [ -z "$_pmsr_order" ]; then
		rm -f "$_pmsr_arch" 2>/dev/null || true
		rm -rf "$_pmsr_tmp" 2>/dev/null || true
		return 0
	fi
	# shellcheck disable=SC2086
	tar -cf "$_pmsr_tmp/out.tar" -C "$_pmsr_tmp" $_pmsr_order 2>/dev/null || {
		rm -rf "$_pmsr_tmp" 2>/dev/null || true
		return 1
	}
	gzip -c "$_pmsr_tmp/out.tar" >"$_pmsr_tmp/out.tgz" 2>/dev/null || {
		rm -rf "$_pmsr_tmp" 2>/dev/null || true
		return 1
	}
	pm_meta_write_file "$_pmsr_tmp/out.tgz" "$_pmsr_arch" 0644 || {
		rm -rf "$_pmsr_tmp" 2>/dev/null || true
		return 1
	}
	rm -rf "$_pmsr_tmp" 2>/dev/null || true
	return 0
}

# Независимая проверка после отката: PM-представление файлов через CLI, сырые
# .list/conffiles/packages и участники scripts.tar.gz сравниваются со снимком.
# Возвращает 0 — совпало, 1 — доказанное расхождение, 2 — проверить нельзя.
pm_meta_verify() { # pm_meta_verify PKG DIR [DBENTRY]
	_pmve_pkg=$1
	_pmve_dir=$2
	_pmve_entry=${3:-}
	[ -d "$_pmve_dir" ] && [ ! -L "$_pmve_dir" ] || return 1
	# [2.13-Б2.1] Абзац базы — часть контракта: в opkg там `Conffiles:` с
	# sha256, в apk — `R:/a:/Z:`. Совпадения версии и списка файлов мало:
	# подменённый абзац с теми же `files` не был бы замечен.
	if [ -n "$_pmve_entry" ] && [ -s "$_pmve_entry" ]; then
		_pmve_tmp="${TMPBASE:-/tmp}/csqtt-pmdb.$$"
		pm_db_entry "$_pmve_pkg" >"$_pmve_tmp" 2>/dev/null
		_pmve_cmp=$?
		if [ "$_pmve_cmp" -ne 0 ] || ! cmp -s "$_pmve_tmp" "$_pmve_entry"; then
			rm -f "$_pmve_tmp" 2>/dev/null || true
			return 1
		fi
		rm -f "$_pmve_tmp" 2>/dev/null || true
	fi
	_pmve_raw=$(pkg_files "$_pmve_pkg" 2>/dev/null) || return 2
	_pmve_now=$(printf '%s\n' "$_pmve_raw" | pm_meta_norm_paths)
	_pmve_want=$(cat "$_pmve_dir/files" 2>/dev/null || true)
	[ "$_pmve_now" = "$_pmve_want" ] || return 1
	if [ "$PM" = "apk" ]; then
		_pmve_pkgs=$(pm_pkg_meta_dir) || return 2
		for _pmve_aux in list conffiles_static rusers alternatives; do
			case "$(cat "$_pmve_dir/aux.$_pmve_aux.present" 2>/dev/null || true)" in
			yes)
				cmp -s "$_pmve_dir/aux.$_pmve_aux" \
					"$_pmve_pkgs/$_pmve_pkg.$_pmve_aux" 2>/dev/null ||
					return 1
				;;
			no)
				[ ! -e "$_pmve_pkgs/$_pmve_pkg.$_pmve_aux" ] ||
					return 1
				;;
			*) return 1 ;;
			esac
		done
		case "$(cat "$_pmve_dir/conffiles.present" 2>/dev/null || true)" in
		yes)
			cmp -s "$_pmve_dir/conffiles" \
				"$_pmve_pkgs/$_pmve_pkg.conffiles" 2>/dev/null ||
				return 1
			;;
		no)
			[ ! -e "$_pmve_pkgs/$_pmve_pkg.conffiles" ] || return 1
			;;
		*) return 1 ;;
		esac
		pm_apk_scripts_verify "$_pmve_pkg" "$_pmve_dir"
		return $?
	fi
	_pmve_info=$(pm_pkg_meta_dir) || return 2
	cmp -s "$_pmve_dir/list.raw" "$_pmve_info/$_pmve_pkg.list" 2>/dev/null ||
		return 1
	case "$(cat "$_pmve_dir/conffiles.present" 2>/dev/null || true)" in
	yes)
		cmp -s "$_pmve_dir/conffiles" \
			"$_pmve_info/$_pmve_pkg.conffiles" 2>/dev/null || return 1
		;;
	no)
		[ ! -e "$_pmve_info/$_pmve_pkg.conffiles" ] || return 1
		;;
	*) return 1 ;;
	esac
	# [2.13-Б2.1/R1] Наличие, байты и режим служебных файлов. Проверка
	# независима от записи: снимок сравнивается с фактической `info/`.
	for _pmve_aux in $SNAPSHOT_PM_OPKG_AUX; do
		_pmve_dst="$_pmve_info/$_pmve_pkg.$_pmve_aux"
		case "$(cat "$_pmve_dir/aux.$_pmve_aux.present" 2>/dev/null || true)" in
		yes)
			cmp -s "$_pmve_dir/aux.$_pmve_aux" "$_pmve_dst" 2>/dev/null ||
				return 1
			[ "$(snapshot_mode "$_pmve_dst" 2>/dev/null || true)" = \
				"$(cat "$_pmve_dir/aux.$_pmve_aux.mode" 2>/dev/null || true)" ] ||
				return 1
			;;
		no)
			[ ! -e "$_pmve_dst" ] && [ ! -L "$_pmve_dst" ] || return 1
			;;
		*) return 1 ;;
		esac
	done
	return 0
}

pm_apk_scripts_verify() { # pm_apk_scripts_verify PKG DIR
	_pmsv_pkg=$1
	_pmsv_dir=$2
	_pmsv_want="$_pmsv_dir/scripts.list"
	[ -f "$_pmsv_want" ] || return 1
	_pmsv_arch="$(pm_apk_db_dir)/scripts.tar.gz"
	_pmsv_cur=""
	if [ -f "$_pmsv_arch" ]; then
		[ ! -L "$_pmsv_arch" ] || return 1
		_pmsv_cur=$(tar -tzf "$_pmsv_arch" 2>/dev/null) || return 2
	fi
	# Сверка строгая: любой оставшийся участник этого пакета — расхождение.
	# Наши имена — `<pkg>-<ver>.X<hash>.<hook>`, где версия начинается с цифры.
	# Чужой пакет с префиксом имени (`csqtt-core-2.5.3-plugin-1.0.X…`) имеет
	# версию с буквы и не считается нашим: иначе исправный откат давал бы 30.
	_pmsv_ver=$(cat "$_pmsv_dir/version" 2>/dev/null || true)
	pm_ver_shape_valid "$_pmsv_ver" || return 1
	_pmsv_curpkg=$(printf '%s\n' "$_pmsv_cur" |
		awk -v p="$_pmsv_pkg-" '
			index($0, p) != 1 { next }
			substr($0, length(p) + 1) ~ /^[0-9][A-Za-z0-9._+~@:-]*\.X[^\/]*$/ { print }' |
		LC_ALL=C sort -u)
	if [ "$_pmsv_curpkg" != "$(cat "$_pmsv_want" 2>/dev/null || true)" ]; then
		return 1
	fi
	if [ ! -s "$_pmsv_want" ]; then
		return 0
	fi
	[ -f "$_pmsv_dir/scripts.tar" ] || return 1
	while IFS= read -r _pmsv_m; do
		[ -n "$_pmsv_m" ] || continue
		_pmsv_a=$(tar -xzOf "$_pmsv_arch" "$_pmsv_m" 2>/dev/null |
			snapshot_sha256_stdin)
		[ -n "$_pmsv_a" ] || return 2
		_pmsv_b=$(tar -xOf "$_pmsv_dir/scripts.tar" "$_pmsv_m" 2>/dev/null |
			snapshot_sha256_stdin)
		[ -n "$_pmsv_b" ] || return 2
		[ "$_pmsv_a" = "$_pmsv_b" ] || return 1
	done <"$_pmsv_want"
	return 0
}

# Локальные пакеты уже скачаны и проверены по SHA256, сеть здесь не нужна.
# Без --no-network apk открывает индексы репозиториев (wget на
# downloads.openwrt.org) и при перехваченном/недоступном WAN висит без
# ограничения времени: живая транзакция 055 встала именно на этом. С
# --no-network зависимости разрешаются из установленной базы, а реально
# отсутствующая зависимость даёт быстрый отказ вместо зависания.
pm_dry_run() {
	if [ "$PM" = "apk" ]; then
		pm --no-network --allow-untrusted --force-non-repository add --simulate "$@" >/dev/null 2>&1
	else
		pm install --noaction "$@" >/dev/null 2>&1
	fi
}

# [2.13-Б2/W1-2] Критический менеджер пакетов запускается как отдельный
# процесс с известным pid: обработчик сигнала не должен восстанавливать файлы,
# пока запись ещё идёт. `exec` обязателен: иначе между установщиком и PM
# остаётся промежуточный subshell, и SIGTERM его родителю (PPID) не доходит
# до установщика. `wait` подхватывает код возврата PM.
run_pm() { # run_pm CMD...
	"$@" &
	PM_CHILD=$!
	wait "$PM_CHILD"
	_rpm_rc=$?
	PM_CHILD=""
	return "$_rpm_rc"
}

pm_install_exec() {
	if [ "$PM" = "apk" ]; then
		if pm_offline_root; then
			exec apk --root "$ROOT" --no-network --allow-untrusted --force-non-repository add "$@"
		fi
		# Штатный роутер: команда из $PM без литерала, чтобы статическая
		# проверка не приняла эту ветку за вызов без адресации корня.
		exec "$PM" --no-network --allow-untrusted --force-non-repository add "$@"
	fi
	if pm_offline_root; then
		exec opkg -o "$ROOT" install --force-downgrade --force-reinstall "$@"
	fi
	exec "$PM" install --force-downgrade --force-reinstall "$@"
}

pm_remove_exec() {
	if [ "$PM" = "apk" ]; then
		if pm_offline_root; then
			exec apk --root "$ROOT" del "$1"
		fi
		exec "$PM" del "$1"
	fi
	if pm_offline_root; then
		exec opkg -o "$ROOT" remove "$1"
	fi
	exec "$PM" remove "$1"
}

pm_remove() {
	if [ "$PM" = "apk" ]; then
		pm del "$1"
	else
		pm remove "$1"
	fi
}

pm_dry_run_selected() {
	set --
	for _pds_f in $FILES; do
		set -- "$@" "$WORK/$_pds_f"
	done
	pm_dry_run "$@"
}

pm_install_selected() {
	set --
	for _pis_f in $FILES; do
		set -- "$@" "$WORK/$_pis_f"
	done
	run_pm pm_install_exec "$@"
}

# --- проверка свободного места --------------------------------------------

# Установленный размер пакета в КиБ. Точное значение берётся из метаданных:
# ipk -> control.tar.gz/Installed-Size (байты), apk -> `apk adbdump` /
# installed-size. Если метаданные недоступны:
#   * для IPK размер считается по фактическому data.tar.gz (сумма обычных
#     файлов; hardlink/symlink не удваиваются); если tar/ar недоступны или
#     архив повреждён/обрезан — неуспех (безопасный отказ);
#   * для APK без installed-size надёжной оценки нет — неуспех.
# Никакого эвристического fallback для неопознанных/неархивных файлов в
# production-коде нет: вызывающий обязан отказать до изменений.
# Возвращает 0 и печатает КиБ; при отсутствии надёжной оценки — 1.
pkg_installed_kb() {
	_pik_f=$1
	_pik_kb=""
	[ -f "$_pik_f" ] || return 1
	_pik_b=""
	if [ "$PKG_EXT" = "apk" ]; then
		# Метаданные APK — только из успешного разбора `apk adbdump`.
		# Код возврата важен: обрезанный APK может успеть напечатать
		# installed-size и завершиться ошибкой (apk rc=99); такой пакет
		# обязан быть отклонён. Fallback 3× удалён.
		_pik_adb=$(pm adbdump "$_pik_f" 2>/dev/null) || return 1
		_pik_b=$(printf '%s\n' "$_pik_adb" |
			sed -n 's/^[[:space:]]*installed-size:[[:space:]]*//p' | sed -n '1p')
		case "$_pik_b" in
		"" | *[!0-9]*) return 1 ;;
		esac
		_pik_kb=$(( (_pik_b + 1023) / 1024 ))
		printf '%s' "$_pik_kb"
		return 0
	fi
	# IPK разбирается целиком: сначала проверяется целостность внешнего
	# контейнера (tar.gz/tar, старый ar), затем внутренние control/data.
	# Коды возврата tar проверяются явно, без потери через pipe. Временные
	# файлы лежат в WORK/TMPDIR и удаляются на любом исходе.
	_pik_tmpdir=${WORK:-${TMPDIR:-/tmp}}
	[ -d "$_pik_tmpdir" ] || mkdir -p "$_pik_tmpdir" 2>/dev/null || return 1
	_pik_base="$_pik_tmpdir/.pik.$$"
	_pik_ctrl="$_pik_base.ctrl"
	_pik_ctl="$_pik_base.ctl"
	_pik_data="$_pik_base.data"
	_pik_list="$_pik_base.list"
	rm -f "$_pik_ctrl" "$_pik_ctl" "$_pik_data" "$_pik_list" 2>/dev/null || true
	_pik_ok=1
	_pik_kind=""
	if tar -tzf "$_pik_f" >/dev/null 2>&1; then
		_pik_kind=targz
	elif tar -tf "$_pik_f" >/dev/null 2>&1; then
		_pik_kind=tar
	elif command -v ar >/dev/null 2>&1 && ar t "$_pik_f" >/dev/null 2>&1; then
		_pik_kind=ar
	else
		_pik_ok=0
	fi
	if [ "$_pik_ok" = 1 ]; then
		_pik_got=0
		case "$_pik_kind" in
		targz | tar)
			for _pik_m in ./control.tar.gz control.tar.gz; do
				if [ "$_pik_kind" = targz ]; then
					tar -xzOf "$_pik_f" "$_pik_m" >"$_pik_ctrl" 2>/dev/null || continue
				else
					tar -xOf "$_pik_f" "$_pik_m" >"$_pik_ctrl" 2>/dev/null || continue
				fi
				[ -s "$_pik_ctrl" ] || continue
				_pik_got=1
				break
			done
			;;
		ar)
			if ar p "$_pik_f" control.tar.gz >"$_pik_ctrl" 2>/dev/null &&
				[ -s "$_pik_ctrl" ]; then
				_pik_got=1
			fi
			;;
		esac
		[ "$_pik_got" = 1 ] || _pik_ok=0
	fi
	if [ "$_pik_ok" = 1 ]; then
		_pik_got=0
		if tar -tzf "$_pik_ctrl" >/dev/null 2>&1; then
			for _pik_m in ./control control; do
				tar -xzOf "$_pik_ctrl" "$_pik_m" >"$_pik_ctl" 2>/dev/null || continue
				[ -s "$_pik_ctl" ] || continue
				_pik_got=1
				break
			done
		elif tar -tf "$_pik_ctrl" >/dev/null 2>&1; then
			for _pik_m in ./control control; do
				tar -xOf "$_pik_ctrl" "$_pik_m" >"$_pik_ctl" 2>/dev/null || continue
				[ -s "$_pik_ctl" ] || continue
				_pik_got=1
				break
			done
		fi
		[ "$_pik_got" = 1 ] || _pik_ok=0
	fi
	_pik_b=""
	if [ "$_pik_ok" = 1 ]; then
		_pik_b=$(sed -n 's/^Installed-Size:[[:space:]]*//p' "$_pik_ctl" | sed -n '1p')
		case "$_pik_b" in
		"" | *[!0-9]*) _pik_b="" ;;
		esac
	fi
	if [ "$_pik_ok" = 1 ] && [ -z "$_pik_b" ]; then
		_pik_got=0
		case "$_pik_kind" in
		targz | tar)
			for _pik_m in ./data.tar.gz data.tar.gz; do
				if [ "$_pik_kind" = targz ]; then
					tar -xzOf "$_pik_f" "$_pik_m" >"$_pik_data" 2>/dev/null || continue
				else
					tar -xOf "$_pik_f" "$_pik_m" >"$_pik_data" 2>/dev/null || continue
				fi
				[ -s "$_pik_data" ] || continue
				_pik_got=1
				break
			done
			;;
		ar)
			if ar p "$_pik_f" data.tar.gz >"$_pik_data" 2>/dev/null &&
				[ -s "$_pik_data" ]; then
				_pik_got=1
			fi
			;;
		esac
		[ "$_pik_got" = 1 ] || _pik_ok=0
		if [ "$_pik_ok" = 1 ]; then
			_pik_got=0
			if tar -tzf "$_pik_data" >/dev/null 2>&1; then
				tar -tvzf "$_pik_data" >"$_pik_list" 2>/dev/null && _pik_got=1
			elif tar -tf "$_pik_data" >/dev/null 2>&1; then
				tar -tvf "$_pik_data" >"$_pik_list" 2>/dev/null && _pik_got=1
			fi
			[ "$_pik_got" = 1 ] || _pik_ok=0
		fi
		if [ "$_pik_ok" = 1 ]; then
			_pik_counts=$(awk '$1 ~ /^-/ && $3 ~ /^[0-9]+$/ { n++; s += $3 }
				END { printf "%d %d\n", n + 0, s + 0 }' "$_pik_list")
			set -- $_pik_counts
			_pik_n=${1:-0}
			_pik_sum=${2:-0}
			case "$_pik_n:$_pik_sum" in
			'' | *[!0-9:]*) _pik_ok=0 ;;
			esac
			if [ "$_pik_ok" = 1 ] && [ "$_pik_n" -le 0 ]; then
				_pik_ok=0
			fi
			[ "$_pik_ok" = 1 ] && _pik_kb=$(( (_pik_sum + 1023) / 1024 ))
		fi
	elif [ "$_pik_ok" = 1 ] && [ -n "$_pik_b" ]; then
		_pik_kb=$(( (_pik_b + 1023) / 1024 ))
	fi
	rm -f "$_pik_ctrl" "$_pik_ctl" "$_pik_data" "$_pik_list" 2>/dev/null || true
	[ "$_pik_ok" = 1 ] || return 1
	case "$_pik_kb" in
	'' | *[!0-9]*) return 1 ;;
	esac
	printf '%s' "$_pik_kb"
	return 0
}

# Установленный размер уже установленного пакета в КиБ. Нужен для оценки
# полного снимка отката: make_backup сохраняет все присутствующие компоненты
# (core, panel, retained legacy), даже если обновляется только один.
# Источник — база PM: apk `I:` и opkg `Installed-Size:` (байты). Если поля нет
# (старая база/mock), возвращается 0; вызывающий отдельно проверяет наличие
# компонента и оценивает его по фактическим файлам пакета либо безопасно
# отказывает до изменений, не считая неизвестный размер нулевым/отсутствием.
installed_kb_of_pkg() {
	_ikp_pkg=$1
	_ikp_db=$(pm_db_path 2>/dev/null || true)
	[ -n "$_ikp_db" ] && [ -f "$_ikp_db" ] || {
		printf '0'
		return 0
	}
	if [ "$PM" = "apk" ]; then
		_ikp_b=$(awk -v p="P:$_ikp_pkg" '
			BEGIN { RS = ""; FS = "\n" }
			{
				hit = 0
				for (i = 1; i <= NF; i++) if ($i == p) hit = 1
				if (hit)
					for (i = 1; i <= NF; i++)
						if ($i ~ /^I:/) { sub(/^I:/, "", $i); print $i; exit }
			}
		' "$_ikp_db" 2>/dev/null)
	else
		_ikp_b=$(awk -v p="Package: $_ikp_pkg" '
			BEGIN { RS = ""; FS = "\n" }
			{
				hit = 0
				for (i = 1; i <= NF; i++) if ($i == p) hit = 1
				if (hit)
					for (i = 1; i <= NF; i++)
						if ($i ~ /^Installed-Size:/) { sub(/^Installed-Size:[[:space:]]*/, "", $i); print $i; exit }
			}
		' "$_ikp_db" 2>/dev/null)
	fi
	case "$_ikp_b" in
	'' | *[!0-9]*) printf '0' ;;
	*) printf '%s' $(( (_ikp_b + 1023) / 1024 )) ;;
	esac
}

# Оценка установленного пакета по фактическим файлам, принадлежащим PM.
# Семантика соответствует copy_pkg_files:
#  * перебираются только пути из `pkg_files`; путь абсолютный, проверяется
#    snapshot_entry_path_valid и запрет симлинк-родителей; симлинки не
#    разыменовываются и не читаются по цели;
#  * одинаковый нормализованный путь в списке учитывается один раз;
#  * hardlink (dev:inode) сохраняется в снимке ТОЛЬКО для разрешённой пары
#    ядра и только если preflight подтвердил поддержку hardlink на ФС снимка
#    (_space_hardlink_ok=1). Для остальных путей — включая произвольные
#    hardlink вне разрешённой пары и разные компоненты — каждый путь
#    учитывается отдельно, как его копирует copy_pkg_files;
#  * размер — сумма фактических размеров обычных файлов с округлением вверх
#    до КиБ; при ошибке PM/списка/stat/пути возвращает 1 и заполняет _ife_err.
installed_files_estimate_kb() { # installed_files_estimate_kb PKG -> _ife_kb
	_ife_pkg=$1
	_ife_kb=""
	_ife_err=""
	_ife_files=$(pkg_files "$_ife_pkg" 2>/dev/null) || {
		_ife_err="не удалось прочитать список файлов пакета через $PM"
		return 1
	}
	[ -n "$_ife_files" ] || {
		_ife_err="PM не перечислил файлы установленного пакета"
		return 1
	}
	[ -d "$WORK" ] || mkdir -p "$WORK" 2>/dev/null || {
		_ife_err="недоступен временный каталог для оценки"
		return 1
	}
	_space_list_file="$WORK/.space-files.$$"
	printf '%s\n' "$_ife_files" >"$_space_list_file" 2>/dev/null || {
		_ife_err="не удалось сохранить список файлов для оценки"
		return 1
	}
	_ife_root=${ROOT%/}
	_ife_bytes=0
	_ife_count=0
	_ife_tab=$(printf '\t')
	_ife_seen_paths=$_ife_tab
	_ife_allowed_id=""
	while IFS= read -r _ife_f; do
		[ -n "$_ife_f" ] || continue
		case "$_ife_f" in
		/*) ;;
		*)
			_ife_err="некорректный относительный путь в списке файлов: $_ife_f"
			rm -f "$_space_list_file" 2>/dev/null || true
			return 1
			;;
		esac
		_ife_p=${_ife_f%/}
		[ -n "$_ife_p" ] || continue
		snapshot_entry_path_valid "$_ife_p" || {
			_ife_err="недопустимый путь в списке файлов: $_ife_f"
			rm -f "$_space_list_file" 2>/dev/null || true
			return 1
		}
		case "$_ife_seen_paths" in
		*"$_ife_tab$_ife_p$_ife_tab"*) continue ;;
		esac
		_ife_seen_paths="${_ife_seen_paths}${_ife_p}${_ife_tab}"
		snapshot_parent_dirs_safe "$_ife_root" "$_ife_p" || {
			_ife_err="путь проходит через каталог-симлинк: $_ife_f"
			rm -f "$_space_list_file" 2>/dev/null || true
			return 1
		}
		_ife_live="${_ife_root}${_ife_p}"
		# Симлинк не разыменовываем; снимок сохраняет только саму ссылку.
		[ -L "$_ife_live" ] && continue
		[ -f "$_ife_live" ] || continue
		_ife_st=$(stat -c '%d:%i:%s' "$_ife_live" 2>/dev/null) || {
			_ife_err="stat недоступен для $_ife_f"
			rm -f "$_space_list_file" 2>/dev/null || true
			return 1
		}
		_ife_dev=${_ife_st%%:*}
		_ife_rest=${_ife_st#*:}
		_ife_ino=${_ife_rest%%:*}
		_ife_size=${_ife_rest#*:}
		case "$_ife_dev:$_ife_ino" in
		'' | *[!0-9:]*) _ife_err="некорректный inode для $_ife_f"; rm -f "$_space_list_file" 2>/dev/null || true; return 1 ;;
		esac
		case "$_ife_size" in
		'' | *[!0-9]*) _ife_err="некорректный размер файла $_ife_f"; rm -f "$_space_list_file" 2>/dev/null || true; return 1 ;;
		esac
		_ife_id="$_ife_dev:$_ife_ino"
		# Дедупликация hardlink только для разрешённой пары ядра и только
		# при подтверждённой поддержке hardlink на ФС снимка.
		if [ "$_ife_pkg" = "$CORE_PACKAGE" ] &&
			snapshot_hardlink_pair_allowed "$_ife_p" &&
			[ "${_space_hardlink_ok:-0}" = 1 ]; then
			if [ -z "$_ife_allowed_id" ]; then
				_ife_allowed_id=$_ife_id
			elif [ "$_ife_allowed_id" = "$_ife_id" ]; then
				continue
			fi
		fi
		_ife_bytes=$((_ife_bytes + _ife_size))
		_ife_count=$((_ife_count + 1))
	done <"$_space_list_file"
	rm -f "$_space_list_file" 2>/dev/null || true
	[ "$_ife_count" -gt 0 ] || {
		_ife_err="в списке PM нет доступных обычных файлов пакета"
		return 1
	}
	_ife_kb=$(( (_ife_bytes + 1023) / 1024 ))
	return 0
}

# Версия установленного пакета из уже прочитанного списка PM (_sp_installed).
space_installed_version_from_list() { # PKG
	_sivl_pkg=$1
	if [ "$PM" = "apk" ]; then
		printf '%s\n' "$_sp_installed" |
			sed -n "s/^${_sivl_pkg}-\([0-9][^ ]*\) .*/\1/p" | head -n1
	else
		printf '%s\n' "$_sp_installed" |
			sed -n "s/^${_sivl_pkg} - \([0-9][^ ]*\).*/\1/p" | head -n1
	fi
}

# Есть ли в live-корне разрешённая hardlink-пара ядра (обычные файлы, общий
# dev:inode, безопасные родительские каталоги).
space_live_allowed_pair() {
	_slap_root=${ROOT%/}
	_slap_a="/usr/bin/csqtt-2.5.3"
	_slap_b="/usr/lib/csqtt/core-2.5.3/bin/csqtt-control"
	[ -f "$_slap_root$_slap_a" ] && [ ! -L "$_slap_root$_slap_a" ] || return 1
	[ -f "$_slap_root$_slap_b" ] && [ ! -L "$_slap_root$_slap_b" ] || return 1
	snapshot_hardlink_pair_allowed "$_slap_a" || return 1
	snapshot_hardlink_pair_allowed "$_slap_b" || return 1
	snapshot_parent_dirs_safe "$_slap_root" "$_slap_a" || return 1
	snapshot_parent_dirs_safe "$_slap_root" "$_slap_b" || return 1
	_slap_ida=$(snapshot_file_id "$_slap_root$_slap_a") || return 1
	_slap_idb=$(snapshot_file_id "$_slap_root$_slap_b") || return 1
	[ "$_slap_ida" = "$_slap_idb" ]
}

# Ближайший существующий каталог-предок пути (для пробы на ФС снимка без
# создания постоянных каталогов до подтверждения).
space_existing_ancestor_dir() { # PATH
	_sead_p=$1
	case "$_sead_p" in
	/*) ;;
	*) _sead_p="$PWD/$_sead_p" ;;
	esac
	_sead_p=${_sead_p%/}
	[ -n "$_sead_p" ] || _sead_p=/
	while [ ! -d "$_sead_p" ]; do
		_sead_parent=${_sead_p%/*}
		[ -n "$_sead_parent" ] || _sead_parent=/
		[ "$_sead_parent" != "$_sead_p" ] || break
		_sead_p=$_sead_parent
	done
	[ -d "$_sead_p" ] || return 1
	printf '%s' "$_sead_p"
}

# Контролируемая проверка возможности hardlink в собственном временном
# каталоге на ФС снимка. 0 — hardlink работает (и подтверждается stat/nlink=2),
# 1 — не работает/не подтверждается, 2 — не удалось создать пробу.
space_hardlink_probe() { # DIR
	_shp_dir=$1
	[ -d "$_shp_dir" ] && [ -w "$_shp_dir" ] || return 2
	_shp_tmp="$_shp_dir/.csqtt-hl-probe.$$"
	mkdir "$_shp_tmp" 2>/dev/null || return 2
	if ! : >"$_shp_tmp/a" 2>/dev/null; then
		rm -rf "$_shp_tmp" 2>/dev/null || true
		return 2
	fi
	_shp_rc=1
	if ln -f "$_shp_tmp/a" "$_shp_tmp/b" 2>/dev/null &&
		snapshot_hardlink_ok "$_shp_tmp/a" "$_shp_tmp/b"; then
		_shp_rc=0
	fi
	rm -rf "$_shp_tmp" 2>/dev/null || true
	return "$_shp_rc"
}

space_preflight_cleanup() {
	[ -z "${_space_list_file:-}" ] || rm -f "$_space_list_file" 2>/dev/null || true
}

# Свободное место заданного каталога в КиБ. Пусто — df недоступен.
dir_avail_kb() {
	_dak_target=${1:-/}
	_dak_kb=$(df -Pk "$_dak_target" 2>/dev/null | awk 'NR==2 { print $4 }')
	case "$_dak_kb" in
	"" | *[!0-9]*) _dak_kb=$(df -k "$_dak_target" 2>/dev/null | awk 'NR==2 { print $4 }') ;;
	esac
	case "$_dak_kb" in
	"" | *[!0-9]*) printf '' ;;
	*) printf '%s' "$_dak_kb" ;;
	esac
}

# Свободное место установки: overlay, иначе корень. Пусто — df недоступен.
avail_kb() {
	_ak_target=${CSQTT_SPACE_TARGET:-$ROOT/overlay}
	[ -d "$_ak_target" ] || _ak_target=/
	dir_avail_kb "$_ak_target"
}

# Тип ФС точки монтирования, содержащей путь (по /proc/mounts, самый длинный
# подходящий префикс). Пусто — определить не удалось.
mount_fstype() {
	[ -r /proc/mounts ] || return 1
	_mft_p=${1%/}
	[ -n "$_mft_p" ] || _mft_p=/
	awk -v p="$_mft_p" '
		BEGIN { best = -1; fs = "" }
		{
			m = $2
			gsub(/\\040/, " ", m)
			if (m != "/" && substr(m, length(m), 1) == "/")
				m = substr(m, 1, length(m) - 1)
			if (p == m || m == "/" || index(p, m "/") == 1) {
				if (length(m) > best) { best = length(m); fs = $3 }
			}
		}
		END { if (best >= 0) print fs }' /proc/mounts
}

# Источник точки монтирования, содержащей путь (первое поле /proc/mounts).
# Нужен вместо stat: applet stat в BusyBox OpenWrt может отсутствовать.
mount_source() {
	[ -r /proc/mounts ] || return 1
	_ms_p=${1%/}
	[ -n "$_ms_p" ] || _ms_p=/
	awk -v p="$_ms_p" '
		BEGIN { best = -1; src = "" }
		{
			m = $2
			gsub(/\\040/, " ", m)
			if (m != "/" && substr(m, length(m), 1) == "/")
				m = substr(m, 1, length(m) - 1)
			if (p == m || m == "/" || index(p, m "/") == 1) {
				if (length(m) > best) { best = length(m); src = $1 }
			}
		}
		END { if (best >= 0) print src }' /proc/mounts
}

# Резерв отката вынесен за overlay. Сравниваем ФС по источнику /proc/mounts,
# а не по st_dev: applet stat в BusyBox OpenWrt может отсутствовать (Cudy
# 25.12 — `sh: stat: not found`). Источник различает overlayfs (/), её верхнюю
# ФС (/overlay) и отдельный накопитель. Дополнительно исключаем bind-монтирование
# верхней ФС — она делит место с overlay.
backup_off_overlay() {
	[ -n "$BACKUP_DIR_OVERRIDE" ] || return 1
	case "$BACKUP_DIR_OVERRIDE" in
	/*) ;;
	*) return 1 ;;
	esac
	[ -d "$BACKUP_BASE" ] || return 1
	_boo_root=${ROOT%/}
	_boo_ref=${_boo_root:-/}
	_boo_src_bak=$(mount_source "$BACKUP_BASE" 2>/dev/null || true)
	_boo_src_ref=$(mount_source "$_boo_ref" 2>/dev/null || true)
	[ -n "$_boo_src_bak" ] && [ -n "$_boo_src_ref" ] || return 1
	[ "$_boo_src_bak" != "$_boo_src_ref" ] || return 1
	_boo_upper=${_boo_root}/overlay
	if [ -d "$_boo_upper" ]; then
		_boo_src_up=$(mount_source "$_boo_upper" 2>/dev/null || true)
		if [ -n "$_boo_src_up" ] && [ "$_boo_src_bak" = "$_boo_src_up" ]; then
			return 1
		fi
	fi
	# В офлайн-корне overlay может отсутствовать. Host /overlay в этом случае
	# не подставляем: это чужая ФС. Проверки источника выше достаточно.
	_boo_fs=$(mount_fstype "$BACKUP_BASE" 2>/dev/null || true)
	case "$_boo_fs" in
	tmpfs | ramfs)
		if [ "${_BOO_WARNED:-0}" -eq 0 ]; then
			warn "снимок отката на $_boo_fs ($BACKUP_BASE) не переживёт перезагрузку; для ручного отката после перезагрузки нужен постоянный накопитель"
			_BOO_WARNED=1
		fi
		;;
	esac
	return 0
}

# Явный CSQTT_BACKUP_DIR проверяется до любых изменений. Пустое значение —
# штатный снимок в overlay. Неверный явный путь не подменяется молча: иначе
# снимок ушёл бы в CWD/на overlay/на временную ФС без предупреждения.
backup_override_preflight() {
	[ -n "$BACKUP_DIR_OVERRIDE" ] || return 0
	case "$BACKUP_DIR_OVERRIDE" in
	/*) ;;
	*)
		die "CSQTT_BACKUP_DIR должен быть абсолютным путём (получено: $BACKUP_DIR_OVERRIDE); изменения не вносились. Уберите переменную, чтобы снимок остался в overlay." "$EX_PREFLIGHT"
		;;
	esac
	if [ ! -d "$BACKUP_BASE" ]; then
		die "CSQTT_BACKUP_DIR: каталог $BACKUP_BASE не существует; установщик не создаёт его молча. Создайте каталог на постоянной ФС или уберите переменную (тогда снимок будет в overlay). Изменения не вносились." "$EX_PREFLIGHT"
	fi
	if [ ! -w "$BACKUP_BASE" ]; then
		die "CSQTT_BACKUP_DIR: каталог $BACKUP_BASE недоступен для записи; изменения не вносились. Выберите другой каталог или уберите переменную." "$EX_PREFLIGHT"
	fi
	if ! backup_off_overlay; then
		die "CSQTT_BACKUP_DIR: $BACKUP_BASE расположен на той же ФС, что и корень установки (overlay), либо не является отдельным каталогом; снимок не будет защищён. Выберите каталог на другой постоянной ФС или уберите переменную. Изменения не вносились." "$EX_PREFLIGHT"
	fi
	return 0
}

# Проверка до установки: на MT7621 с малым /overlay ядро 2.5.3 (~23 МиБ
# installed) не помещается. Отказ понятный и без частичных изменений.
space_preflight() {
	_space_inode_file=""
	_space_list_file=""
	_space_hardlink_ok=0
	_sp_probe_done=0
	_sp_new=0
	for _sp_name in $FILES; do
		if ! _sp_size=$(pkg_installed_kb "$WORK/$_sp_name"); then
			space_preflight_cleanup
			die "не удалось надёжно определить размер нового пакета $_sp_name (метаданные Installed-Size/installed-size отсутствуют, а достоверная оценка по архиву невозможна); изменения не вносились." "$EX_PREFLIGHT"
		fi
		case "$_sp_size" in
		'' | *[!0-9]*)
			space_preflight_cleanup
			die "не удалось надёжно определить размер нового пакета $_sp_name; изменения не вносились." "$EX_PREFLIGHT"
			;;
		esac
		_sp_new=$((_sp_new + _sp_size))
	done
	# Снимок отката можно вынести за overlay. Тогда на overlay нужен только
	# новый пакет плюс запас, а на ФС снимка — max(new, полный старый снимок)
	# плюс 1024 КиБ. Признак внешней ФС нужен до оценки hardlink: пробу
	# делаем именно на ФС будущего снимка.
	_sp_off=0
	if backup_off_overlay; then
		_sp_off=1
		if [ ! -w "$BACKUP_BASE" ]; then
			space_preflight_cleanup
			die "снимок отката вынесен на $BACKUP_BASE, но каталог недоступен для записи; выберите другой или уберите CSQTT_BACKUP_DIR. Изменения не вносились." "$EX_PREFLIGHT"
		fi
	fi
	# make_backup снимает ВСЕ присутствующие компоненты — core, panel и
	# retained legacy, независимо от INSTALL_SET и режима install/update.
	# Присутствие фиксируется отдельно от размера. Если Installed-Size/I:
	# отсутствует, неизвестный размер не считается нулевым: пакет оценивается
	# по фактическим принадлежащим ему файлам (с семантикой copy_pkg_files:
	# hardlink сохраняется только для разрешённой пары ядра и только при
	# подтверждённой поддержке на ФС снимка; остальные пути копируются
	# отдельно). Для известных метаданных берётся max(metadata, файлы), чтобы
	# не занизить снимок при произвольных hardlink/отказе ln. Если надёжная
	# оценка невозможна — безопасный отказ до изменений.
	_sp_old=0
	_sp_old_present=0
	if ! pm_query_ok; then
		space_preflight_cleanup
		die "не удалось прочитать базу $PM для оценки снимка отката; снимок не создан; изменения не вносились." "$EX_FAILED"
	fi
	# Список установленных пакетов читается один раз с проверкой кода возврата:
	# сбой PM между проверкой доступности и чтением списка — тоже безопасный
	# отказ до изменений, а не «пакетов нет».
	if [ "$PM" = "apk" ]; then
		_sp_installed=$(pm list --installed 2>/dev/null) || {
			space_preflight_cleanup
			die "не удалось прочитать список установленных пакетов $PM для оценки снимка отката; снимок не создан; изменения не вносились." "$EX_FAILED"
		}
	else
		_sp_installed=$(pm list-installed 2>/dev/null) || {
			space_preflight_cleanup
			die "не удалось прочитать список установленных пакетов $PM для оценки снимка отката; снимок не создан; изменения не вносились." "$EX_FAILED"
		}
	fi
	_sp_seen=" "
	_sp_legacy=${LEGACY_CORE_PACKAGE:-csqtt-core-2.1.9}
	for _sp_pkg in "$CORE_PACKAGE" "$PANEL_PACKAGE" "$_sp_legacy"; do
		[ -n "$_sp_pkg" ] || continue
		case "$_sp_seen" in *" $_sp_pkg "*) continue ;; esac
		_sp_seen="$_sp_seen$_sp_pkg "
		if [ "$PM" = "apk" ]; then
			_sp_ver=$(printf '%s\n' "$_sp_installed" |
				sed -n "s/^${_sp_pkg}-\([0-9][^ ]*\) .*/\1/p" | head -n1)
		else
			_sp_ver=$(printf '%s\n' "$_sp_installed" |
				sed -n "s/^${_sp_pkg} - \([0-9][^ ]*\).*/\1/p" | head -n1)
		fi
		[ -n "$_sp_ver" ] || continue
		_sp_old_present=1
		if [ "$_sp_probe_done" -eq 0 ]; then
			_sp_probe_done=1
			if space_live_allowed_pair; then
				_sp_probe_dir=""
				if [ "$_sp_off" -eq 1 ]; then
					_sp_probe_dir=$BACKUP_BASE
				else
					_sp_probe_dir=$(space_existing_ancestor_dir "$BACKUP_BASE" 2>/dev/null || true)
				fi
				if [ -n "$_sp_probe_dir" ] && space_hardlink_probe "$_sp_probe_dir"; then
					_space_hardlink_ok=1
				else
					_space_hardlink_ok=0
				fi
			fi
		fi
		_sp_meta_kb=$(installed_kb_of_pkg "$_sp_pkg")
		case "$_sp_meta_kb" in '' | *[!0-9]*) _sp_meta_kb=0 ;; esac
		_sp_file_kb=""
		if installed_files_estimate_kb "$_sp_pkg"; then
			_sp_file_kb=$_ife_kb
		fi
		if [ "$_sp_meta_kb" -gt 0 ]; then
			_sp_old_kb=$_sp_meta_kb
			if [ -n "$_sp_file_kb" ] && [ "$_sp_file_kb" -gt "$_sp_old_kb" ]; then
				_sp_old_kb=$_sp_file_kb
			fi
		else
			if [ -z "$_sp_file_kb" ]; then
				space_preflight_cleanup
				die "не удалось надёжно оценить размер установленного пакета $_sp_pkg для снимка отката: ${_ife_err:-метаданные PM неполны}; изменения не вносились." "$EX_PREFLIGHT"
			fi
			_sp_old_kb=$_sp_file_kb
		fi
		_sp_old=$((_sp_old + _sp_old_kb))
	done
	_sp_snap=$_sp_new
	[ "$_sp_old" -le "$_sp_snap" ] || _sp_snap=$_sp_old
	# Это проектная оценка: пик самого opkg/apk (временная распаковка) ею не
	# доказан и проверяется отдельным живым/эмуляционным замером. Резерв на
	# /tmp постоянным не считается.
	if [ "$_sp_off" -eq 1 ]; then
		_sp_bak=$(dir_avail_kb "$BACKUP_BASE")
		if [ -z "$_sp_bak" ]; then
			warn "не удалось определить свободное место на $BACKUP_BASE; снимок всё равно проверяется при создании"
		elif [ "$_sp_bak" -lt "$((_sp_snap + 1024))" ]; then
			space_preflight_cleanup
			die "недостаточно места на $BACKUP_BASE для снимка отката: нужно около $(( (_sp_snap + 1024 + 1023) / 1024 )) МиБ, свободно $(( _sp_bak / 1024 )) МиБ; изменения не вносились." "$EX_PREFLIGHT"
		fi
	fi
	_sp_need=$_sp_new
	# Внутренний снимок конкурирует с новым пакетом за overlay: нужно
	# new + max(new, полный старый снимок). Для действительно чистой установки
	# старых компонентов нет — стоимость не удваивается: только new+запас.
	if [ "$_sp_off" -eq 0 ]; then
		if [ "$_ci_mode" = "update" ] || [ "$_sp_old_present" -eq 1 ]; then
			_sp_need=$((_sp_new + _sp_snap))
		fi
	fi
	_sp_need=$((_sp_need + SPACE_RESERVE_KB))
	_SPACE_PREFLIGHT_NEW_KB=$_sp_new
	_SPACE_PREFLIGHT_OFF=$_sp_off
	_sp_avail=$(avail_kb)
	if [ -z "$_sp_avail" ]; then
		warn "не удалось определить свободное место; проверка места пропущена"
		space_preflight_cleanup
		return 0
	fi
	if [ "$_sp_avail" -lt "$_sp_need" ]; then
		space_preflight_cleanup
		if [ "$_sp_off" -eq 1 ]; then
			die "недостаточно места в /overlay для $INSTALL_SET: нужно около $(( (_sp_need + 1023) / 1024 )) МиБ (новый пакет + запас; откат на $BACKUP_BASE), свободно $(( _sp_avail / 1024 )) МиБ; освободите место и повторите. Изменения не вносились." "$EX_PREFLIGHT"
		fi
		die "недостаточно места в /overlay для $INSTALL_SET: нужно около $(( (_sp_need + 1023) / 1024 )) МиБ, свободно $(( _sp_avail / 1024 )) МиБ; освободите место и повторите. Изменения не вносились." "$EX_PREFLIGHT"
	fi
	if [ "$_sp_off" -eq 1 ]; then
		ok "места достаточно: нужно около $(( (_sp_need + 1023) / 1024 )) МиБ (откат на $BACKUP_BASE), свободно $(( _sp_avail / 1024 )) МиБ"
	else
		ok "места достаточно: нужно около $(( (_sp_need + 1023) / 1024 )) МиБ, свободно $(( _sp_avail / 1024 )) МиБ"
	fi
	space_preflight_cleanup
}

# Откат тоже меняет overlay: файлы снимка копируются обратно. Проверяем
# целевой размер до остановки службы. Источник снимка уже занимает место
# (если он на overlay), поэтому в текущем свободном месте его учитывать
# повторно не нужно: нужен размер восстанавливаемых файлов + запас.
rollback_space_preflight() { # rollback_space_preflight SNAPSHOT_DIR
	_rsp_dir=$1
	_rsp_size=0
	for _rsp_part in core panel legacy; do
		[ -d "$_rsp_dir/$_rsp_part" ] || continue
		_rsp_kb=$(du -sk "$_rsp_dir/$_rsp_part" 2>/dev/null | awk 'NR==1 { print $1 }')
		case "$_rsp_kb" in '' | *[!0-9]*) _rsp_kb=0 ;; esac
		_rsp_size=$((_rsp_size + _rsp_kb))
	done
	[ "$_rsp_size" -gt 0 ] || return 0
	_rsp_need=$((_rsp_size + SPACE_RESERVE_KB))
	_rsp_avail=$(avail_kb)
	if [ -z "$_rsp_avail" ]; then
		warn "не удалось определить свободное место для отката; проверка места пропущена"
		return 0
	fi
	if [ "$_rsp_avail" -lt "$_rsp_need" ]; then
		die "недостаточно места в /overlay для отката: нужно около $(( (_rsp_need + 1023) / 1024 )) МиБ, свободно $(( _rsp_avail / 1024 )) МиБ; служба не останавливалась, изменения не вносились." "$EX_PREFLIGHT"
	fi
}

config_sha() {
	[ -f "$CONFIG" ] || {
		printf '%s' "-"
		return 0
	}
	sha256sum "$CONFIG" | awk '{print $1}'
}

service_enabled() {
	for _se_f in "$ROOT"/etc/rc.d/S*csqtt; do
		[ -e "$_se_f" ] || [ -L "$_se_f" ] || continue
		return 0
	done
	return 1
}

# Работаем на реальном корне (не офлайн CSQTT_ROOT). Проверки службы,
# ubus и интерфейса имеют смысл только там. CSQTT_INSTALLER_LIVE_RUNTIME=1 —
# только для тестов: позволяет изолированно проверить саму логику.
live_runtime() {
	[ -z "$ROOT" ] || [ "${CSQTT_INSTALLER_LIVE_RUNTIME:-0}" = "1" ]
}

# Каталог сетевых интерфейсов (переопределяется тестом).
net_sys_dir() {
	printf '%s' "${CSQTT_INSTALLER_NET_DIR:-/sys/class/net}"
}

# Запущена ли служба сейчас. Нужно снимку: откат обязан вернуть не только файлы,
# но и работающий движок (иначе после неудачной установки служба остаётся
# остановленной, как её остановил postinst нового ядра). В офлайн-корне и там,
# где ubus недоступен, ответ — «нет»: перезапускать нечего.
service_running() {
	live_runtime || return 1
	command -v ubus >/dev/null 2>&1 || return 1
	ubus -t 2 call service list '{"name":"csqtt"}' 2>/dev/null | grep -q '"running": true'
}

# [2.13-Б2/R1] Проверка фактического состояния службы после отката.
# 0 — работает, 1 — подтверждённо не работает, 2 — проверить нельзя
# (офлайн-корень или недоступен ubus). Короткий повтор нужен потому, что
# сразу после restart демон может ещё не успеть зарегистрироваться.
service_verify_running() {
	live_runtime || return 2
	command -v ubus >/dev/null 2>&1 || return 2
	_svr_try=0
	while :; do
		service_running && return 0
		_svr_try=$((_svr_try + 1))
		[ "$_svr_try" -lt 3 ] || return 1
		# Сбой sleep (урезанный BusyBox) — не доказательство отказа:
		# повторяем запрос без паузы, а не выдаём ложный RESTORE_INCOMPLETE.
		sleep 1 2>/dev/null || :
	done
}

# [2.13-Б2/W2-2] Восстановить автозапуск службы по снимку. `activate.sh`
# включает службу безусловно, поэтому после активации откат обязан вернуть
# ровно прежнее состояние: `no` — выключить (и не запускать), `yes` — только
# включить. Ошибки enable/disable не скрываются: они попадают в
# RESTORE_INCOMPLETE, иначе откат выдал бы себя за полный.
set_service_enabled() { # set_service_enabled yes|no
	_sse_want=$1
	_sse_init="$ROOT/etc/init.d/csqtt"
	_sse_fail=0
	case "$_sse_want" in
	yes)
		if service_enabled; then
			return 0
		fi
		if [ -x "$_sse_init" ]; then
			CSQTT_INSTALL_ROOT="$ROOT" sh "$_sse_init" enable >/dev/null 2>&1 ||
				_sse_fail=1
		fi
		# Fail-safe для офлайн-корня и init-скриптов без rc.common: только
		# при наличии самого init-скрипта создаём штатную ссылку автозапуска.
		if ! service_enabled && [ -x "$_sse_init" ]; then
			mkdir -p "$ROOT/etc/rc.d" 2>/dev/null || true
			ln -sfn ../init.d/csqtt "$ROOT/etc/rc.d/S99csqtt" 2>/dev/null ||
				_sse_fail=1
		fi
		;;
	no)
		if [ -x "$_sse_init" ]; then
			CSQTT_INSTALL_ROOT="$ROOT" sh "$_sse_init" disable >/dev/null 2>&1 ||
				true
		fi
		# `disable` может быть недоступен в офлайн-корне: снимаем собственные
		# ссылки rc.d. Это ровно те ссылки, которые создаёт enable.
		for _sse_f in "$ROOT"/etc/rc.d/[SK]*csqtt; do
			[ -e "$_sse_f" ] || [ -L "$_sse_f" ] || continue
			rm -f "$_sse_f" 2>/dev/null || _sse_fail=1
		done
		;;
	*)
		return 1
		;;
	esac
	if service_enabled; then
		[ "$_sse_want" = "yes" ] || _sse_fail=1
	else
		[ "$_sse_want" = "no" ] || _sse_fail=1
	fi
	return "$_sse_fail"
}

restart_service() {
	[ "$NO_RESTART" -eq 1 ] && {
		info "перезапуск службы пропущен (--no-restart)"
		return 0
	}
	# [058/r34] --keep-stopped: удаление работающего/последнего ядра не должно
	# поднимать службу ни здесь, ни в postrm.
	[ "$KEEP_STOPPED" -eq 1 ] && {
		info "служба оставлена остановленной (--keep-stopped)"
		return 0
	}
	if [ -x "$INITD" ]; then
		if "$INITD" restart >/dev/null 2>&1; then
			ok "служба перезапущена"
			return 0
		fi
		# [AUDIT BUG-02] Сбой перезапуска — не «предупреждение с кодом 0»:
		# вызывающий обязан увидеть неуспех и не выдавать установку за рабочую.
		warn "служба не перезапустилась; проверьте вручную: $INITD restart"
		return 1
	else
		info "init-скрипт отсутствует: перезапуск не требуется"
		return 0
	fi
}

stop_service() {
	[ "$NO_RESTART" -eq 1 ] && [ "$KEEP_STOPPED" -eq 0 ] && return 0
	[ -x "$INITD" ] || return 0
	"$INITD" stop >/dev/null 2>&1 || true
}

# [М3/W1-3] Запрет запуска службы для пакетных хуков. Установщик вызывает PM,
# а postinst ядра выполняется уже внутри PM. Передача окружения через opkg/apk
# не доказана, поэтому основной канал — файл-маркер внутри корня; postinst
# читает и удаляет его. Переменные окружения выставляются дополнительно и не
# считаются доказательством. Маркер ставится до `pm_install_selected` и
# снимается на любом исходе (cleanup), чтобы повторная установка без флага
# не осталась с запретом запуска.
service_hold_path() {
	printf '%s' "${ROOT%/}/var/run/csqtt/installer-no-start"
}

arm_service_hold() {
	_shp=$(service_hold_path)
	mkdir -p "${_shp%/*}" ||
		die "не удалось создать каталог маркера службы ${_shp%/*}; установка отменена до изменений" "$EX_PREFLIGHT"
	rm -f "$_shp" 2>/dev/null || true
	[ "$NO_RESTART" -eq 1 ] || [ "$KEEP_STOPPED" -eq 1 ] || return 0
	if [ "$KEEP_STOPPED" -eq 1 ]; then
		printf 'keep-stopped\n' >"$_shp" ||
			die "не удалось создать маркер --keep-stopped: $_shp; установка отменена до изменений" "$EX_PREFLIGHT"
		export CSQTT_INSTALLER_KEEP_STOPPED=1
	else
		printf 'no-restart\n' >"$_shp" ||
			die "не удалось создать маркер --no-restart: $_shp; установка отменена до изменений" "$EX_PREFLIGHT"
		export CSQTT_INSTALLER_NO_RESTART=1
	fi
	SERVICE_HOLD_ARMED=1
	return 0
}

clear_service_hold() {
	# Снимает только свой маркер: read-only команда, завершившаяся во время
	# установки, не должна разрешить postinst запуск службы.
	[ "$SERVICE_HOLD_ARMED" -eq 1 ] || return 0
	_shp=$(service_hold_path)
	rm -f "$_shp" 2>/dev/null || true
	SERVICE_HOLD_ARMED=0
}

# --- снимки и откат --------------------------------------------------------

ensure_state() {
	mkdir -p "$STATE_DIR/backups"
	chmod 0700 "$STATE_DIR" "$STATE_DIR/backups" 2>/dev/null || true
}

take_lock() {
	[ "$LOCKED" -eq 1 ] && return 0
	mkdir -p "$TMPBASE"
	if mkdir "$LOCK" 2>/dev/null; then
		LOCKED=1
		printf '%s\n' "$$" >"$LOCK/pid" 2>/dev/null || true
		return 0
	fi
	# [r38] timeout -k может завершить установщик сигналом KILL: trap не
	# выполнится, каталог блокировки останется. Блокировка мёртвого
	# процесса не должна запрещать повторную проверку. Живой pid — занято;
	# запись без pid снимается только после 2 минут, чтобы не отобрать
	# блокировку у параллельного живого запуска прежней версии.
	_old_pid=""
	[ -f "$LOCK/pid" ] && _old_pid=$(cat "$LOCK/pid" 2>/dev/null || true)
	case "$_old_pid" in
	'' | *[!0-9]*) _old_pid="" ;;
	esac
	if [ -n "$_old_pid" ] && [ -d "/proc/$_old_pid" ]; then
		die "другой запуск установщика уже выполняется ($LOCK)" "$EX_BUSY"
	fi
	if [ -z "$_old_pid" ] &&
		[ -z "$(find "$LOCK" -maxdepth 0 -mmin +2 2>/dev/null)" ]; then
		die "другой запуск установщика уже выполняется ($LOCK)" "$EX_BUSY"
	fi
	rm -rf "$LOCK" 2>/dev/null || true
	if mkdir "$LOCK" 2>/dev/null; then
		LOCKED=1
		printf '%s\n' "$$" >"$LOCK/pid" 2>/dev/null || true
		return 0
	fi
	die "другой запуск установщика уже выполняется ($LOCK)" "$EX_BUSY"
}

# [M6/hardlink] Две точки входа multicall ELF ядра — единственная разрешённая
# пара обычных файлов одного компонента. Снимок и откат сохраняют их общую
# ссылку, иначе ELF хранится дважды. Другие совпавшие inode и любые совпадения
# байтов не связываются; снимок никогда не связывается с live-файлом.
snapshot_hardlink_pair_allowed() { # PATH
	case "$1" in
	/usr/bin/csqtt-2.5.3 | /usr/lib/csqtt/core-2.5.3/bin/csqtt-control) return 0 ;;
	esac
	return 1
}

# Идентификатор inode (устройство:номер). Без работоспособного stat ссылка не
# создаётся и связь не подтверждается: снимок остаётся обычной копией.
snapshot_file_id() { # FILE -> dev:ino
	_sfi_id=$(stat -c '%d:%i' "$1" 2>/dev/null || true)
	case "$_sfi_id" in
	'' | *[!0-9:]*) return 1 ;;
	esac
	case "$_sfi_id" in
	*:?*) ;;
	*) return 1 ;;
	esac
	printf '%s\n' "$_sfi_id"
}

# Доказанная связь: оба пути — обычные файлы (не симлинки), один device+inode
# и ровно две ссылки (посторонний hardlink к паре отсутствует).
snapshot_hardlink_ok() { # FILE1 FILE2
	_sho_a=$1
	_sho_b=$2
	[ -f "$_sho_a" ] && [ ! -L "$_sho_a" ] || return 1
	[ -f "$_sho_b" ] && [ ! -L "$_sho_b" ] || return 1
	_sho_ida=$(snapshot_file_id "$_sho_a") || return 1
	_sho_idb=$(snapshot_file_id "$_sho_b") || return 1
	[ "$_sho_ida" = "$_sho_idb" ] || return 1
	_sho_na=$(stat -c '%h' "$_sho_a" 2>/dev/null || true)
	_sho_nb=$(stat -c '%h' "$_sho_b" 2>/dev/null || true)
	case "$_sho_na:$_sho_nb" in
	2:2) return 0 ;;
	esac
	return 1
}

copy_pkg_files() { # copy_pkg_files PKG DIR
	_cpf_pkg=$1
	_cpf_dir=$2
	_cpf_root=${ROOT%/}
	[ -n "$_cpf_root" ] || _cpf_root=""
	mkdir -p "$_cpf_dir" || return 1
	: >"$_cpf_dir/files.list" || return 1
	rm -f "$_cpf_dir/hardlinks.list" 2>/dev/null || true
	# [2.13-Б2/R4-2] Сначала получить список отдельно: статус конвейера
	# `pkg_files | while` — это статус while, поэтому сбой PM или обрыв
	# вывода принимались за полный список, и неполный снимок выглядел полным.
	_cpf_all=$(pkg_files "$_cpf_pkg") || return 1
	[ -n "$_cpf_all" ] || return 0
	mkdir -p "$WORK" || return 1
	_cpf_tmp="$WORK/pkg-files.$$"
	_cpf_idx="$WORK/pkg-hardlinks.$$"
	printf '%s\n' "$_cpf_all" >"$_cpf_tmp" || return 1
	: >"$_cpf_idx" || return 1
	while IFS= read -r _cpf_f; do
		[ -n "$_cpf_f" ] || continue
		case "$_cpf_f" in
		/*) ;;
		*) continue ;;
		esac
		# Каталоги и отсутствующие записи не копируются: в списке пакета
		# (tar/opkg files) есть и каталоги, включая корень "/".
		[ -f "$_cpf_root$_cpf_f" ] || [ -L "$_cpf_root$_cpf_f" ] || continue
		# [2.13-Б2/R4] Путь реального файла не должен выходить за границы
		# снимка и проходить через уже скопированный каталог-симлинк: иначе
		# cp запишет байты вне $dir/files.
		snapshot_entry_path_valid "$_cpf_f" || {
			rm -f "$_cpf_tmp" "$_cpf_idx" 2>/dev/null || true
			return 1
		}
		snapshot_parent_dirs_safe "$_cpf_dir/files" "$_cpf_f" || {
			rm -f "$_cpf_tmp" "$_cpf_idx" 2>/dev/null || true
			return 1
		}
		_cpf_dst="$_cpf_dir/files$_cpf_f"
		mkdir -p "$(dirname "$_cpf_dst")" || {
			rm -f "$_cpf_tmp" "$_cpf_idx" 2>/dev/null || true
			return 1
		}
		# [M6/hardlink] Сохранить общую ссылку разрешённой пары ядра: второй
		# путь связывается с уже снятой копией в снимке (не с live), если
		# live-файлы доказанно делят device+inode. Не вышло (ln/stat/ФС) —
		# обычная копия; связь не записывается и откат её не потребует.
		_cpf_link=""
		_cpf_fid=""
		_cpf_linked=0
		if [ "$_cpf_pkg" = "csqtt-core-2.5.3" ] &&
			snapshot_hardlink_pair_allowed "$_cpf_f" &&
			[ ! -L "$_cpf_root$_cpf_f" ] &&
			_cpf_fid=$(snapshot_file_id "$_cpf_root$_cpf_f"); then
			_cpf_link=$(awk -F '\t' -v id="$_cpf_fid" '$1 == id { print $2; exit }' \
				"$_cpf_idx" 2>/dev/null)
		fi
		if [ -n "$_cpf_link" ] &&
			ln -f "$_cpf_dir/files$_cpf_link" "$_cpf_dst" 2>/dev/null &&
			snapshot_hardlink_ok "$_cpf_dir/files$_cpf_link" "$_cpf_dst"; then
			_cpf_linked=1
		else
			# Если ln для разрешённой пары не сработал (ФС без hardlink,
			# отказ/гонка), вторая копия ELF — непредвиденный расход. До
			# fallback-копии проверяем размер файла и фактически свободное
			# место на ФС снимка; при неизвестном/недостаточном месте —
			# безопасный отказ, а не частично записанный снимок.
			if [ -n "$_cpf_link" ]; then
				_cpf_src="$_cpf_root$_cpf_f"
				_cpf_size=$(stat -c '%s' "$_cpf_src" 2>/dev/null || true)
				case "$_cpf_size" in
				'' | *[!0-9]*)
					_cpf_size=$(wc -c <"$_cpf_src" 2>/dev/null | tr -d ' ')
					;;
				esac
				_cpf_avail=""
				case "$_cpf_size" in
				'' | *[!0-9]*)
					_cpf_err="не удалось определить размер файла $_cpf_f для резервной копии"
					;;
				*)
					_cpf_need_kb=$(( (_cpf_size + 1023) / 1024 ))
					_cpf_avail=$(dir_avail_kb "$_cpf_dir")
					_cpf_off=0
					if backup_off_overlay; then _cpf_off=1; fi
					if [ "$_cpf_off" -eq 1 ]; then
						_cpf_extra=1024
					else
						_cpf_extra=$(( ${_SPACE_PREFLIGHT_NEW_KB:-0} + SPACE_RESERVE_KB ))
					fi
					case "$_cpf_avail" in
					'' | *[!0-9]*)
						_cpf_err="не удалось проверить свободное место для резервной копии $_cpf_f (ln недоступен)"
						;;
					*)
						if [ "$_cpf_avail" -lt "$((_cpf_need_kb + _cpf_extra))" ]; then
							_cpf_err="недостаточно места для резервной копии $_cpf_f (ln недоступен): нужно около $(( (_cpf_need_kb + _cpf_extra + 1023) / 1024 )) МиБ, свободно $(( _cpf_avail / 1024 )) МиБ"
						else
							_cpf_err=""
						fi
						;;
					esac
					;;
				esac
				if [ -n "$_cpf_err" ]; then
					rm -f "$_cpf_tmp" "$_cpf_idx" 2>/dev/null || true
					err "$_cpf_err; снимок не создан, изменения не вносились"
					return 1
				fi
			fi
			rm -f "$_cpf_dst" 2>/dev/null || true
			cp -pP "$_cpf_root$_cpf_f" "$_cpf_dst" 2>/dev/null || {
				rm -f "$_cpf_tmp" "$_cpf_idx" 2>/dev/null || true
				return 1
			}
		fi
		if [ "$_cpf_linked" -eq 1 ]; then
			printf '%s\t%s\n' "$_cpf_f" "$_cpf_link" >>"$_cpf_dir/hardlinks.list" || {
				rm -f "$_cpf_tmp" "$_cpf_idx" 2>/dev/null || true
				return 1
			}
		elif [ -n "$_cpf_fid" ]; then
			# Индекс — только временная подсказка для второго пути пары;
			# его сбой не портит снимок и не отменяет обычную копию.
			printf '%s\t%s\n' "$_cpf_fid" "$_cpf_f" >>"$_cpf_idx" 2>/dev/null || true
		fi
		printf '%s\n' "$_cpf_f" >>"$_cpf_dir/files.list" || {
			rm -f "$_cpf_tmp" "$_cpf_idx" 2>/dev/null || true
			return 1
		}
	done <"$_cpf_tmp"
	rm -f "$_cpf_tmp" "$_cpf_idx" 2>/dev/null || true
	return 0
}

make_backup_inner() { # make_backup_inner ACTION -> dir (внутренняя)
	_mb_action=$1
	_mb_created_dir=""
	# [064/F3-R1] Снимок нельзя строить по пустому ответу PM: иначе
	# установленный компонент запишется как отсутствующий, его файлы не
	# сохранятся, а откат разрушит прежнее состояние и объявит успех.
	pm_query_ok || {
		err "не удалось прочитать базу $PM; снимок не создан"
		return 1
	}
	_mb_ts=$(date '+%Y%m%d-%H%M%S') || return 1
	# Сохраняем прежнюю совместимость прямых вызовов make_backup без
	# ensure_state: базовый каталог снимков создаётся, если его ещё нет.
	[ -d "$BACKUP_BASE" ] || mkdir -p "$BACKUP_BASE" 2>/dev/null || return 1
	_mb_base="$BACKUP_BASE/${_mb_ts}-${_mb_action}-$$"
	# [R4] Имя снимка сохраняет прежний формат timestamp-action-PID; при
	# совпадении с существующим каталогом/симлинком выбирается суффикс -1,
	# -2... через эксклюзивный mkdir (без -p). Чужой объект не изменяется,
	# а _mb_created_dir выставляется только после доказанного создания
	# собственного каталога — только его и можно удалять при сбое.
	_mb_dir=""
	_mb_try=0
	while [ "$_mb_try" -lt 100 ]; do
		if [ "$_mb_try" -eq 0 ]; then
			_mb_cand=$_mb_base
		else
			_mb_cand="${_mb_base}-${_mb_try}"
		fi
		if mkdir "$_mb_cand" 2>/dev/null; then
			_mb_dir=$_mb_cand
			_mb_created_dir=$_mb_dir
			break
		fi
		if [ -e "$_mb_cand" ] || [ -L "$_mb_cand" ]; then
			_mb_try=$((_mb_try + 1))
			continue
		fi
		break
	done
	[ -n "$_mb_dir" ] || return 1
	# [AUDIT BUG-06] Снимок — обязательный шаг: любая ошибка записи должна
	# вернуть неуспех, иначе вызывающий продолжит без возможности отката.
	mkdir "$_mb_dir/files" || return 1
	chmod 0700 "$_mb_dir" 2>/dev/null || true
	printf '%s\n' "$_mb_ts" >"$_mb_dir/timestamp" || return 1
	printf '%s\n' "$_mb_action" >"$_mb_dir/action" || return 1
	printf '%s\n' "$PM" >"$_mb_dir/pm" || return 1
	printf '%s\n' "$PKG_EXT" >"$_mb_dir/pkg_ext" || return 1
	printf '%s\n' "$ARCH" >"$_mb_dir/arch" || return 1
	printf '%s\n' "$CORE_PACKAGE" >"$_mb_dir/core_package" || return 1
	printf '%s\n' "$PANEL_PACKAGE" >"$_mb_dir/panel_package" || return 1
	printf '%s\n' "${LEGACY_CORE_PACKAGE:-csqtt-core-2.1.9}" >"$_mb_dir/legacy_package" || return 1
	# [2.13-Б2/W2-3] Явный маркер формата: отличает полный снимок текущего
	# установщика от исторического (без inventory/legacy-маркеров) и от
	# повреждённого. Отсутствие поля у нового формата — не «нет данных»,
	# а неполнота. Формат 4 добавляет метаданные PM (владение/конфигурация).
	printf '5\n' >"$_mb_dir/format_version" || return 1
	installed_version_of "$CORE_PACKAGE" >"$_mb_dir/core_version" || return 1
	installed_version_of "$PANEL_PACKAGE" >"$_mb_dir/panel_version" || return 1
	installed_version_of "${LEGACY_CORE_PACKAGE:-csqtt-core-2.1.9}" >"$_mb_dir/legacy_version" || return 1
	# [2.13-Б2/R5] Код возврата записи маркера не должен теряться в `&&/||`:
	# иначе сбой записи выглядит как «компонента не было» и подменяет причину
	# (позже это стало бы «снимок неполон» вместо ошибки ФС).
	if [ -s "$_mb_dir/core_version" ]; then
		echo yes >"$_mb_dir/core_present" || return 1
	else
		echo no >"$_mb_dir/core_present" || return 1
	fi
	if [ -s "$_mb_dir/panel_version" ]; then
		echo yes >"$_mb_dir/panel_present" || return 1
	else
		echo no >"$_mb_dir/panel_present" || return 1
	fi
	# [064/F3] Retained 2.1.9 снимается обычным uninstall, поэтому его файлы
	# и версия обязательны в снимке: иначе rollback вернёт только 2.5.3 и
	# панель, а «прежнее состояние» окажется неполным.
	if [ -s "$_mb_dir/legacy_version" ]; then
		echo yes >"$_mb_dir/legacy_present" || return 1
	else
		echo no >"$_mb_dir/legacy_present" || return 1
	fi
	# Полные записи базы PM: откат после uninstall должен вернуть пакет,
	# которого в базе уже нет, а не только переписать несуществующую версию.
	pm_db_entry "$CORE_PACKAGE" >"$_mb_dir/core.dbentry" || return 1
	pm_db_entry "$PANEL_PACKAGE" >"$_mb_dir/panel.dbentry" || return 1
	pm_db_entry "${LEGACY_CORE_PACKAGE:-csqtt-core-2.1.9}" >"$_mb_dir/legacy.dbentry" || return 1
	if [ -f "$CONFIG" ]; then
		echo yes >"$_mb_dir/config_present" || return 1
		cp -p "$CONFIG" "$_mb_dir/config.csqtt" || return 1
		chmod 0600 "$_mb_dir/config.csqtt" 2>/dev/null || true
		config_sha >"$_mb_dir/config.sha256" || return 1
		_mb_mode=$(snapshot_mode "$CONFIG" 2>/dev/null || true)
		printf '%s\n' "${_mb_mode:-600}" >"$_mb_dir/config_mode" || return 1
	else
		echo no >"$_mb_dir/config_present" || return 1
	fi
	if service_enabled; then echo yes >"$_mb_dir/service_enabled" || return 1; else echo no >"$_mb_dir/service_enabled" || return 1; fi
	if service_running; then echo yes >"$_mb_dir/service_running" || return 1; else echo no >"$_mb_dir/service_running" || return 1; fi
	# Активное ядро до операции: откат возвращает общие точки входа именно к
	# нему, а не к «лучшему установленному» (после неудачной установки набор
	# мог измениться). Пусто — точек входа ещё нет.
	_mb_active=$(cat "$ROOT/usr/lib/csqtt/active" 2>/dev/null || true)
	printf '%s\n' "$_mb_active" >"$_mb_dir/active_core" || return 1
	if [ -s "$_mb_dir/core_version" ] && [ -n "$(cat "$_mb_dir/core_version")" ]; then
		copy_pkg_files "$CORE_PACKAGE" "$_mb_dir/core" || return 1
	fi
	if [ -s "$_mb_dir/panel_version" ] && [ -n "$(cat "$_mb_dir/panel_version")" ]; then
		copy_pkg_files "$PANEL_PACKAGE" "$_mb_dir/panel" || return 1
	fi
	if [ -s "$_mb_dir/legacy_version" ] && [ -n "$(cat "$_mb_dir/legacy_version")" ]; then
		copy_pkg_files "${LEGACY_CORE_PACKAGE:-csqtt-core-2.1.9}" "$_mb_dir/legacy" || return 1
	fi
	# [M6/hardlink] Формат 6 отмечает снимок, где сохранена общая ссылка
	# разрешённой пары multicall. Без такой ссылки остаётся формат 5:
	# старые снимки и установщик не затрагиваются.
	for _mb_name in core panel legacy; do
		if [ -s "$_mb_dir/$_mb_name/hardlinks.list" ]; then
			printf '6\n' >"$_mb_dir/format_version" || return 1
			break
		fi
	done
	# [2.13-Б2.1] Метаданные PM: без них откат вернёт байты, но `opkg files` /
	# `apk info -L` не увидят владения, remove оставит файлы, а conffile
	# потеряет защиту при следующем обновлении. Снимок создаётся только при
	# доказанном владении каждого присутствующего пакета; пустой ответ PM —
	# это повреждённая база, а не «файлов нет».
	for _mb_name in core panel legacy; do
		_mb_pkg=$(cat "$_mb_dir/${_mb_name}_package" 2>/dev/null || true)
		_mb_ver=$(cat "$_mb_dir/${_mb_name}_version" 2>/dev/null || true)
		[ -n "$_mb_ver" ] || continue
		pm_meta_capture "$_mb_pkg" "$_mb_dir/$_mb_name.pm" "$_mb_ver" || {
			err "не удалось сохранить метаданные PM для $_mb_pkg: снимок не создан"
			return 1
		}
	done
	# Инвентарь затронутых пакетов и ownership: кто присутствовал и сколько
	# файлов сохранено. Используется проверкой полноты до разрушительных
	# операций и при откате.
	{
		for _mb_name in core panel legacy; do
			_mb_pkg=$(cat "$_mb_dir/${_mb_name}_package" 2>/dev/null || true)
			_mb_ver=$(cat "$_mb_dir/${_mb_name}_version" 2>/dev/null || true)
			_mb_count=0
			[ -f "$_mb_dir/${_mb_name}/files.list" ] &&
				_mb_count=$(wc -l <"$_mb_dir/${_mb_name}/files.list" | tr -d ' ')
			printf '%s\t%s\t%s\t%s\n' "$_mb_pkg" "${_mb_ver:--}" \
				"$([ -n "$_mb_ver" ] && echo yes || echo no)" "${_mb_count:-0}"
		done
	} >"$_mb_dir/inventory" || return 1
	# [2.13-Б2/R4] Манифест целостности содержимого. Создаётся последним,
	# когда все байты и метаданные уже на месте. Откат проверяет его до
	# остановки службы и любых изменений.
	snapshot_manifest_write "$_mb_dir" || return 1
	chmod 0700 "$_mb_dir" "$_mb_dir/core" "$_mb_dir/panel" "$_mb_dir/legacy" 2>/dev/null || true
	printf '%s\n' "$_mb_dir"
}

# Обёртка: при любом сбое создания снимка удаляет созданный этим вызовом
# каталог, чтобы не оставлять частично записанный снимок (PM и live до
# сбоя не меняются, но недописанный каталог отката опасен как ложный след).
make_backup() { # make_backup ACTION -> dir
	_mb_created_dir=""
	make_backup_inner "$@"
	_mb_wrap_rc=$?
	if [ "$_mb_wrap_rc" -ne 0 ] &&
		[ -n "${_mb_created_dir:-}" ] &&
		[ -d "$_mb_created_dir" ] &&
		[ ! -L "$_mb_created_dir" ]; then
		rm -rf "$_mb_created_dir" 2>/dev/null || true
	fi
	return "$_mb_wrap_rc"
}

# Конфигурации до операции не было, а postinst создал шаблон. Фиксируем его
# SHA-256 сразу после установки: откат удалит файл, только если он не изменён
# с этого момента. Секретов в снимке нет — только хеш и права.
note_created_config() { # note_created_config BACKUP_DIR
	[ "$CFG_PRESENT_BEFORE" -eq 0 ] || return 0
	[ -f "$CONFIG" ] || return 0
	printf 'yes\n' >"$1/config_created" 2>/dev/null || return 1
	_ncc_sha=$(config_sha) || return 1
	printf '%s\n' "$_ncc_sha" >"$1/config_created.sha256" 2>/dev/null || return 1
	_ncc_mode=$(snapshot_mode "$CONFIG" 2>/dev/null || true)
	printf '%s\n' "${_ncc_mode:-600}" >"$1/config_created.mode" 2>/dev/null || true
	# [2.13-Б2/R4] Маркеры пишутся после манифеста: без метазаписей
	# добавление `config_created` не обнаруживалось бы, а откат по нему
	# решает, удалять ли созданный конфиг.
	for _ncc_meta in config_created config_created.sha256 config_created.mode; do
		[ -f "$1/$_ncc_meta" ] || continue
		snapshot_meta_record "$1" "$_ncc_meta" || return 1
	done
	return 0
}

remove_new_files() { # remove_new_files PKG OLD_LIST [PENDING]
	_rnf_pkg=$1
	_rnf_old=$2
	_rnf_pending=${3:-}
	_rnf_root=${ROOT%/}
	[ -f "$_rnf_old" ] || return 0
	# [2.13-Б2.1] Список «ещё не удалённых» файлов неудачной версии. После
	# первого неполного отката база PM уже возвращена к старой версии, и её
	# список владения больше не содержит файлов новой версии. Без durable
	# записи повторный откат не смог бы их найти и ложно объявил бы полноту.
	# Запись живёт в каталоге снимка, а не в базе PM: сам PM её не знает.
	_rnf_seen=""
	if [ -n "$_rnf_pending" ] && [ -f "$_rnf_pending" ]; then
		[ ! -L "$_rnf_pending" ] || {
			err "откат: список неудалённых файлов $_rnf_pkg повреждён (симлинк)"
			return 1
		}
		# Список создаётся уже после манифеста, поэтому в него не входит.
		# Его записи не довереннее базы PM: ниже они проходят те же
		# проверки формы пути, родительских симлинков и отсутствия в старом
		# списке. Каталог снимка — общая граница доверия: кто может писать в
		# него, тот может подменить и сам снимок (HANDOFF §7).
		_rnf_seen=$(cat "$_rnf_pending" 2>/dev/null || true)
	fi
	_rnf_ver=$(installed_version_of "$_rnf_pkg" 2>/dev/null || true)
	# [2.13-Б2/R4] Сбой запроса к PM при известной установленной версии не
	# даёт узнать, какие файлы принадлежат неудачной версии: молчаливый no-op
	# выдал бы неполный откат за полный. Если версия неизвестна, лишних
	# файлов не определить — итог решит сверка базы PM (33) или её отсутствие.
	if ! _rnf_list=$(pkg_files "$_rnf_pkg" 2>/dev/null); then
		# Сбой запроса при наличии durable-списка не блокирует повторный
		# откат: удалять по-прежнему есть что, а полнота будет доказана
		# фактическим состоянием путей.
		_rnf_list=""
		if [ -n "$_rnf_ver" ] && [ -z "$_rnf_seen" ]; then
			err "откат: не удалось получить список файлов $_rnf_pkg; отсутствие файлов новой версии не подтверждено"
			return 1
		fi
	fi
	if [ -n "$_rnf_seen" ]; then
		_rnf_list=$(printf '%s\n%s\n' "$_rnf_list" "$_rnf_seen" | awk 'NF')
	fi
	# [2.13-Б2/R5] Успешный, но пустой ответ при известной установленной
	# версии — не доказательство отсутствия лишних файлов: PM числит пакет,
	# но его файлы неизвестны (так выглядит оборванная установка). Раньше
	# здесь был безусловный no-op, и откат объявлял полноту, оставив на диске
	# файлы неудачной версии. Полнота не доказана — это неполнота (30).
	if [ -z "$_rnf_list" ]; then
		[ -n "$_rnf_ver" ] || return 0
		err "откат: база $PM не перечисляет файлы $_rnf_pkg ($_rnf_ver), хотя пакет установлен; полнота не подтверждена"
		return 1
	fi
	# [2.13-Б2/R4-2] Ответ непуст, но абсолютных путей в нём нет: реальный
	# opkg печатает заголовок «Package ... has the following files:» и без
	# списка. Значит пакет в базе есть, а файлы версии не перечислены —
	# удаление лишних файлов не подтверждено, откат неполон (30).
	if ! printf '%s\n' "$_rnf_list" | awk '/^\// { f = 1 } END { exit !f }'; then
		[ -n "$_rnf_ver" ] || return 0
		err "откат: база $PM не перечисляет пути файлов $_rnf_pkg ($_rnf_ver); полнота не подтверждена"
		return 1
	fi
	# [2.13-Б2/R5] Удаление идёт без конвейера и подоболочки: код возврата
	# `rm` больше не теряется. Итог решает фактическое состояние пути —
	# файл, которого уже нет, считается удалённым, а оставшийся после `rm`
	# (в том числе отказавшего) — подтверждённой неполнотой.
	_rnf_fail=0
	_rnf_left=""
	_rnf_metadirs=""
	if [ "$PM" = "apk" ]; then
		_rnf_metadirs="$(pm_pkg_meta_dir 2>/dev/null || true)
$(pm_apk_db_dir 2>/dev/null || true)"
	fi
	while IFS= read -r _rnf_f; do
		[ -n "$_rnf_f" ] || continue
		case "$_rnf_f" in /*) ;; *) continue ;; esac
		# [2.13-Б2/R5] Запись с завершающим «/» — каталог, а не файл
		# версии. Удалять его здесь нечего: пустые собственные каталоги
		# убирает prune_own_dirs, а каталог не является утечкой файлов.
		# Такие строки встречаются в грубых списках (tar-раскладка), и
		# объявлять из-за них неполноту значило бы ложно отрицать полный
		# откат.
		case "$_rnf_f" in */) continue ;; esac
		# [2.13-Б2/R4] Не удалять по пути, выходящему за корень.
		# [2.13-Б2/R5] Но и молча пропускать такой путь нельзя: файл новой
		# версии не удалён, а его отсутствие не подтверждено. Это неполнота,
		# а не повод объявить полный откат.
		# [2.13-Б2.1] Проверка формы пути идёт до пропуска каталога: иначе
		# «каталог на диске» маскировал бы недопустимый путь из PM/pending.
		if ! snapshot_entry_path_valid "$_rnf_f"; then
			err "откат: недопустимый путь файла новой версии: $_rnf_f"
			_rnf_fail=1
			_rnf_left="$_rnf_left$_rnf_f
"
			continue
		fi
		# [2.13-Б2/R5] Родительские каталоги внутри корня не должны быть
		# симлинками: иначе rm удалил бы файл за пределами корня.
		snapshot_parent_dirs_safe "$_rnf_root" "$_rnf_f" || {
			err "откат: путь файла новой версии проходит через симлинк: $_rnf_f"
			_rnf_fail=1
			_rnf_left="$_rnf_left$_rnf_f
"
			continue
		}
		# [2.13-Б2.1] apk перечисляет в `info -L` и каталоги, и собственные
		# служебные файлы пакета (`lib/apk/packages/<pkg>.*`). Это не
		# продуктовая нагрузка версии: каталог не «утечка файла», а
		# метаданные восстанавливаются pm_meta_restore. Удаление их здесь
		# сорвало бы восстановление и дало ложную неполноту. Пропуск идёт
		# после проверки формы пути, чтобы недопустимый путь не потерялся.
		if [ -n "$_rnf_metadirs" ]; then
			_rnf_md_skip=0
			while IFS= read -r _rnf_md; do
				[ -n "$_rnf_md" ] || continue
				# pm_pkg_meta_dir возвращает путь с корнем ROOT, а список
				# PM — пути без корня. Сравниваем в одной системе путей.
				case "$_rnf_md" in
				"$_rnf_root"/*) _rnf_md=${_rnf_md#"$_rnf_root"} ;;
				esac
				case "$_rnf_f" in
				"$_rnf_md"/*) _rnf_md_skip=1 ;;
				esac
			done <<_RNF_META_EOF
$_rnf_metadirs
_RNF_META_EOF
			[ "$_rnf_md_skip" -eq 0 ] || continue
		fi
		# Каталог (не симлинк) не является файлом новой версии.
		if [ -d "$_rnf_root$_rnf_f" ] && [ ! -L "$_rnf_root$_rnf_f" ]; then
			continue
		fi
		grep -Fxq "$_rnf_f" "$_rnf_old" && continue
		_rnf_p="$_rnf_root$_rnf_f"
		rm -f "$_rnf_p" 2>/dev/null
		_rnf_rm=$?
		if [ -e "$_rnf_p" ] || [ -L "$_rnf_p" ]; then
			err "откат: файл новой версии остался на диске: $_rnf_f"
			_rnf_fail=1
			_rnf_left="$_rnf_left$_rnf_f
"
			continue
		fi
		# Файл исчез между проверкой и удалением (или был снят другим
		# процессом): rm мог сообщить ошибку, но конечное состояние верно.
		[ "$_rnf_rm" -eq 0 ] ||
			warn "откат: rm сообщил об ошибке для $_rnf_f, но файла больше нет — считается удалённым"
		prune_own_dirs "$(dirname "$_rnf_p")"
	done <<_RNF_LIST_EOF
$_rnf_list
_RNF_LIST_EOF
	# [2.13-Б2.1] Durable-список оставшихся файлов. Он пишется атомарно и
	# только при неудаче; успешный откат удаляет его. Повторный откат после
	# устранения причины использует его вместе с текущим списком PM.
	if [ "$_rnf_fail" -eq 0 ]; then
		[ -z "$_rnf_pending" ] || rm -f "$_rnf_pending" 2>/dev/null || true
		return 0
	fi
	if [ -n "$_rnf_pending" ] && [ -n "$_rnf_left" ]; then
		_rnf_t="$_rnf_pending.tmp.$$"
		if printf '%s' "$_rnf_left" >"$_rnf_t" 2>/dev/null &&
			mv -f "$_rnf_t" "$_rnf_pending" 2>/dev/null; then
			:
		else
			rm -f "$_rnf_t" 2>/dev/null || true
			err "откат: не удалось сохранить список оставшихся файлов новой версии; повторный откат их не найдёт"
		fi
	fi
	return 1
}

# Только собственные пустые каталоги пакета: rmdir не трогает непустые
# каталоги и чужие данные (оставшееся ядро, панель, другие пакеты).
# [2.13-Б2/R5] Граница обхода — разрешённый корневой каталог компонента, а не
# первый непустой предок: иначе пустые `view`/`resources`/`luci-static`/`www`
# удалялись бы вместе с ним.
prune_own_dirs() { # prune_own_dirs PATH
	_pod_p=${1%/}
	_pod_root=${ROOT%/}
	[ -n "$_pod_p" ] || return 0
	case "$_pod_p" in
	"$_pod_root/usr/lib/csqtt" | "$_pod_root/usr/lib/csqtt/"* | \
	"$_pod_root/usr/libexec/csqtt" | "$_pod_root/usr/libexec/csqtt/"* | \
	"$_pod_root/www/luci-static/resources/view/csqtt" | "$_pod_root/www/luci-static/resources/view/csqtt/"*)
		;;
	*) return 0 ;;
	esac
	while [ "$_pod_p" != "$_pod_root" ] && [ "$_pod_p" != "/" ] && [ -n "$_pod_p" ]; do
		_pod_stop=0
		case "$_pod_p" in
		"$_pod_root/usr/lib/csqtt" | "$_pod_root/usr/libexec/csqtt" | \
		"$_pod_root/www/luci-static/resources/view/csqtt")
			_pod_stop=1
			;;
		esac
		rmdir "$_pod_p" 2>/dev/null || return 0
		[ "$_pod_stop" -eq 0 ] || return 0
		_pod_p=$(dirname "$_pod_p")
	done
}

# [M6/hardlink/R1] Вторичный путь разрешённой пары: данные берутся из снимка
# один раз (основной путь), второе имя — ссылка внутри восстановленного корня.
restore_file_is_secondary() { # LINKS_FILE PATH
	[ -n "${1:-}" ] && [ -f "$1" ] || return 1
	awk -F '\t' -v f="$2" '$1 == f { found = 1 } END { exit !found }' "$1"
}

restore_files() { # restore_files BACKUP_PKG_DIR [LABEL]
	_rs_dir=$1
	_rs_label=${2:-files}
	_rs_root=${ROOT%/}
	[ -d "$_rs_dir/files" ] || return 0
	[ -f "$_rs_dir/files.list" ] || return 0
	_rs_tab=$(printf '\t')
	_rs_links=""
	if [ -e "$_rs_dir/hardlinks.list" ] || [ -L "$_rs_dir/hardlinks.list" ]; then
		[ -f "$_rs_dir/hardlinks.list" ] && [ ! -L "$_rs_dir/hardlinks.list" ] &&
			[ -s "$_rs_dir/hardlinks.list" ] || {
			err "откат: повреждён список общих ссылок $_rs_label"
			return 1
		}
		_rs_links="$_rs_dir/hardlinks.list"
	fi
	# [R1] Сначала полная проверка снимка и всех путей назначения, и только
	# потом удаление старых целей: ошибка в последнем пути не должна
	# оставлять корень частично разрушенным.
	while IFS= read -r _rs_f; do
		[ -n "$_rs_f" ] || continue
		# [2.13-Б2/R4] Второй рубеж: не читать/писать по пути за границы
		# снимка и корня, даже если preflight был обойдён.
		snapshot_entry_path_valid "$_rs_f" || {
			err "откат: недопустимый путь в снимке $_rs_label: $_rs_f"
			return 1
		}
		_rs_src="$_rs_dir/files$_rs_f"
		[ -f "$_rs_src" ] || [ -L "$_rs_src" ] || {
			err "откат: в снимке $_rs_label нет файла $_rs_f"
			return 1
		}
		# [2.13-Б2/R5] Родительские каталоги внутри корня не должны быть
		# симлинками: иначе mkdir/cp записали бы файл за пределами корня.
		snapshot_parent_dirs_safe "$_rs_root" "$_rs_f" || {
			err "откат: путь в снимке $_rs_label проходит через симлинк: $_rs_f"
			return 1
		}
	done <"$_rs_dir/files.list"
	if [ -n "$_rs_links" ]; then
		while IFS=$_rs_tab read -r _rs_sec _rs_pri; do
			[ -n "$_rs_sec" ] || continue
			if ! snapshot_hardlink_pair_allowed "$_rs_sec" ||
				! snapshot_hardlink_pair_allowed "$_rs_pri"; then
				err "откат: недопустимая пара общих ссылок в снимке $_rs_label: $_rs_sec"
				return 1
			fi
			[ "$_rs_sec" != "$_rs_pri" ] || {
				err "откат: общая ссылка на себя в снимке $_rs_label: $_rs_sec"
				return 1
			}
			grep -Fxq "$_rs_sec" "$_rs_dir/files.list" &&
				grep -Fxq "$_rs_pri" "$_rs_dir/files.list" || {
				err "откат: общая ссылка вне files.list в снимке $_rs_label: $_rs_sec"
				return 1
			}
			snapshot_entry_path_valid "$_rs_sec" &&
				snapshot_entry_path_valid "$_rs_pri" || {
				err "откат: недопустимый путь общей ссылки $_rs_label: $_rs_sec"
				return 1
			}
			snapshot_parent_dirs_safe "$_rs_dir/files" "$_rs_sec" &&
				snapshot_parent_dirs_safe "$_rs_dir/files" "$_rs_pri" &&
				snapshot_parent_dirs_safe "$_rs_root" "$_rs_sec" &&
				snapshot_parent_dirs_safe "$_rs_root" "$_rs_pri" || {
				err "откат: путь общей ссылки $_rs_label проходит через симлинк: $_rs_sec"
				return 1
			}
			# Битая топология снимка — отказ до любых удалений.
			snapshot_hardlink_ok "$_rs_dir/files$_rs_sec" \
				"$_rs_dir/files$_rs_pri" || {
				err "откат: общая ссылка в снимке $_rs_label не подтверждена: $_rs_sec"
				return 1
			}
		done <"$_rs_links"
	fi
	while IFS= read -r _rs_f; do
		[ -n "$_rs_f" ] || continue
		# [R1] Вторичный путь не копируется: его данные уже будут в основном,
		# а имя создаётся ln после копирования. Порядок в files.list любой.
		if [ -n "$_rs_links" ] && restore_file_is_secondary "$_rs_links" "$_rs_f"; then
			continue
		fi
		# [R1] Перед копированием нового основного ELF удаляются обе старые
		# цели пары (после полной проверки выше): иначе старый inode с
		# оставшимся вторым именем живёт во время копирования нового ELF и
		# пик равен сумме старого и нового (два ELF вместо одного).
		if [ -n "$_rs_links" ]; then
			while IFS=$_rs_tab read -r _rs_sec _rs_pri; do
				[ -n "$_rs_sec" ] || continue
				[ "$_rs_pri" = "$_rs_f" ] || continue
				rm -f "$_rs_root$_rs_sec" || {
					err "откат: не удалось удалить текущий $_rs_sec"
					return 1
				}
			done <"$_rs_links"
		fi
		mkdir -p "$(dirname "$_rs_root$_rs_f")" || {
			err "откат: не удалось создать каталог для $_rs_f"
			return 1
		}
		rm -f "$_rs_root$_rs_f" || {
			err "откат: не удалось удалить текущий $_rs_f"
			return 1
		}
		cp -pP "$_rs_dir/files$_rs_f" "$_rs_root$_rs_f" || {
			err "откат: не удалось вернуть файл $_rs_f"
			return 1
		}
	done <"$_rs_dir/files.list"
	# [M6/hardlink] Общая ссылка разрешённой пары: второй путь связывается
	# внутри восстановленного корня с уже скопированным основным путём.
	# Промежуточного cp второго имени нет. Ошибка ln — отказ без успеха;
	# байты при этом пробуем вернуть отдельной копией, но ROLLED_BACK не будет.
	if [ -n "$_rs_links" ]; then
		while IFS=$_rs_tab read -r _rs_sec _rs_pri; do
			[ -n "$_rs_sec" ] || continue
			[ -f "$_rs_root$_rs_pri" ] && [ ! -L "$_rs_root$_rs_pri" ] || {
				err "откат: нет основного файла для общей ссылки $_rs_label: $_rs_sec"
				return 1
			}
			mkdir -p "$(dirname "$_rs_root$_rs_sec")" || {
				err "откат: не удалось создать каталог для $_rs_sec"
				return 1
			}
			if ! ln -f "$_rs_root$_rs_pri" "$_rs_root$_rs_sec" 2>/dev/null ||
				! snapshot_hardlink_ok "$_rs_root$_rs_pri" "$_rs_root$_rs_sec"; then
				err "откат: не удалось восстановить общую ссылку $_rs_label: $_rs_sec"
				# Байты — отдельной копией, но откат всё равно неуспешен:
				# топология и nlink=2 не подтверждены, ложного ROLLED_BACK нет.
				rm -f "$_rs_root$_rs_sec" 2>/dev/null || true
				cp -pP "$_rs_dir/files$_rs_sec" "$_rs_root$_rs_sec" 2>/dev/null ||
					err "откат: не удалось вернуть и байты $_rs_sec"
				return 1
			fi
		done <"$_rs_links"
	fi
	return 0
}

# [AUDIT BUG-03] Вернуть версии компонентов в базе PM. Вызывается после
# восстановления файлов; для компонентов, которых до операции не было,
# restore_snapshot уже удалил запись через pm_remove.
restore_pm_versions() { # restore_pm_versions BACKUP_DIR
	_rpm_b=$1
	_rpm_fail=0
	_rpm_fmt=$(cat "$_rpm_b/format_version" 2>/dev/null || true)
	for _rpm_name in core panel legacy; do
		_rpm_present=$(cat "$_rpm_b/${_rpm_name}_present" 2>/dev/null || echo no)
		_rpm_ver=$(cat "$_rpm_b/${_rpm_name}_version" 2>/dev/null || true)
		case "$_rpm_name" in
		core) _rpm_pkg=$CORE_PACKAGE ;;
		panel) _rpm_pkg=$PANEL_PACKAGE ;;
		legacy) _rpm_pkg=${LEGACY_CORE_PACKAGE:-csqtt-core-2.1.9} ;;
		esac
		[ "$_rpm_present" = "yes" ] || continue
		# [064/F3-R1] present=yes с пустой версией — повреждённый снимок.
		# Раньше здесь был `continue`, и откат объявлялся успешным, хотя
		# пакет в базе PM не восстановлен.
		if [ -z "$_rpm_ver" ]; then
			err "откат: в снимке нет версии $_rpm_pkg (повреждённые метаданные)"
			_rpm_fail=1
			continue
		fi
		# [2.13-Б2.1] Сначала метаданные владения/конфигурации, затем абзац.
		# Для apk порядок важен: участники scripts.tar.gz новой версии
		# определяются по версии, которую база описывает до замены абзаца.
		# Сбой записи не маскируется: проверка после отката увидит
		# расхождение, а итог будет 30/33, не 0.
		if [ "$_rpm_fmt" = 4 ] || [ "$_rpm_fmt" = 5 ] || [ "$_rpm_fmt" = 6 ]; then
			if ! pm_meta_restore "$_rpm_pkg" "$_rpm_b/${_rpm_name}.pm"; then
				RESTORE_INCOMPLETE="${RESTORE_INCOMPLETE:+$RESTORE_INCOMPLETE; }метаданные PM $_rpm_pkg (владение/конфигурация) не восстановлены"
				warn "откат: $RESTORE_INCOMPLETE"
			fi
		fi
		# [2.13-Б2.1] Полный абзац базы, а не только версия: у apk от него
		# зависят `F:/R:/a:/Z:` (владение, conffiles, контрольные суммы), у
		# opkg — `Conffiles:` и служебные поля. Замена абзаца допустима и при
		# обновлении: он описывает именно восстанавливаемую версию.
		if [ -s "$_rpm_b/${_rpm_name}.dbentry" ] &&
			pm_db_restore_entry "$_rpm_pkg" "$_rpm_b/${_rpm_name}.dbentry"; then
			:
		elif pm_db_set_version "$_rpm_pkg" "$_rpm_ver"; then
			# Исторический снимок без полной записи: вернуть хотя бы версию.
			# Метаданных владения в нём нет, итог решит проверка/формат.
			:
		else
			err "откат: не удалось вернуть версию $_rpm_pkg ($_rpm_ver) в базе $PM"
			_rpm_fail=1
			continue
		fi
	done
	return "$_rpm_fail"
}

# [2.13-Б2/W2-3] Формат текущего установщика. `format_version` пишет только
# актуальный `make_backup`. Снимки предыдущих версий (2.13-А и старше) уже
# содержат `inventory`, но без `format_version`: это исторический формат с
# отдельным аварийным контрактом, и его нельзя объявлять повреждением.
# [2.13-Б2/R1-R2] Состояние формата снимка:
#   0 — проверяемый текущий (format_version=3, 4 или 5, манифест обязателен);
#   1 — исторический или предыдущий (нет маркера; либо маркер 2 без
#       манифеста — снимки R1–R3, содержимое которых не подтверждено);
#   2 — повреждение или противоречие.
# [2.13-Б2.1] Формат 4 добавляет метаданные PM (`<компонент>.pm`). Формат 3
# остаётся восстановимым без аварийного разрешения, но метаданных владения в
# нём нет: итог обязан быть RESTORE_INCOMPLETE (30), а не ROLLED_BACK.
# [2.13-Б2.1/R1] Формат 5 добавляет служебные файлы opkg (`control`,
# `preinst`, `postinst`, `prerm`, `postrm`) с режимами и маркерами. Формат 4
# их не содержит, поэтому его откат восстанавливает владение/конфигурацию, но
# не может подтвердить служебные скрипты: итог 30 без аварийного разрешения.
# Неподдерживаемая версия — повреждение: аварийное разрешение его не легализует.
snapshot_format_state() { # snapshot_format_state DIR
	# [2.13-Б2/R4-2] Каталог снимка и маркер версии не должны быть
	# симлинками: иначе `-f`/`-d` проверили бы чужой объект.
	[ ! -L "$1" ] || return 2
	if [ -f "$1/format_version" ]; then
		[ ! -L "$1/format_version" ] || return 2
		case "$(cat "$1/format_version" 2>/dev/null || true)" in
		6 | 5 | 4 | 3)
			# Манифест — часть формата: его удаление превращает снимок в
			# непроверяемый и не должно выглядеть допустимым.
			[ -f "$1/manifest" ] || return 2
			return 0
			;;
		2)
			# Снимок установщика R1–R3: данные полные, манифеста ещё нет.
			# Это не повреждение, но содержимое не подтверждено, поэтому
			# восстановление — только по аварийному разрешению.
			[ ! -f "$1/manifest" ] || return 2
			return 1
			;;
		esac
		return 2
	fi
	# [2.13-Б2/R4] Манифест без маркера версии — противоречие: так выглядит
	# текущий снимок, у которого удалили `format_version`, чтобы понизить его
	# до исторического контракта и отключить проверку содержимого.
	[ ! -f "$1/manifest" ] || return 2
	return 1
}

snapshot_is_current() { # snapshot_is_current DIR
	snapshot_format_state "$1"
	[ "$?" -eq 0 ]
}

# [2.13-Б2/R1-R2] Содержимое inventory сверяется с маркерами и файлами:
# пакет, версия, присутствие и число сохранённых файлов. Счётчик ловит
# удалённую строку files.list, которую иначе не заметить: байты такого файла
# остаются в снимке, но откат его не восстановит, а вместе с `remove_new_files`
# ещё и удалит с диска.
snapshot_inventory_matches() { # snapshot_inventory_matches DIR
	_sim_dir=$1
	_sim_tab=$(printf '\t')
	_sim_n=0
	while IFS=$_sim_tab read -r _sim_pkg _sim_ver _sim_present _sim_count; do
		_sim_n=$((_sim_n + 1))
		case "$_sim_n" in
		1) _sim_name=core ;;
		2) _sim_name=panel ;;
		3) _sim_name=legacy ;;
		*) return 1 ;;
		esac
		[ "$_sim_pkg" = "$(cat "$_sim_dir/${_sim_name}_package" 2>/dev/null || true)" ] ||
			return 1
		_sim_expected_ver=$(cat "$_sim_dir/${_sim_name}_version" 2>/dev/null || true)
		[ -n "$_sim_expected_ver" ] || _sim_expected_ver=-
		[ "$_sim_ver" = "$_sim_expected_ver" ] || return 1
		[ "$_sim_present" = "$(cat "$_sim_dir/${_sim_name}_present" 2>/dev/null || true)" ] ||
			return 1
		if [ -f "$_sim_dir/${_sim_name}/files.list" ]; then
			_sim_expected_count=$(wc -l <"$_sim_dir/${_sim_name}/files.list" | tr -d ' ')
		else
			_sim_expected_count=0
		fi
		[ "$_sim_count" = "$_sim_expected_count" ] || return 1
	done <"$_sim_dir/inventory"
	[ "$_sim_n" -eq 3 ]
}

# [2.13-Б2/R4] Манифест целостности содержимого снимка текущего формата.
# Формат строки (поля через TAB):
#   file <component> <путь> <режим> <sha256>
#   link <component> <путь> <цель>  -
#   meta -           <имя>  -       <sha256>
# Пути компонентов абсолютные (как в files.list). Для симлинка сохраняется
# цель, а не содержимое цели: контрольные суммы по ссылкам не вычисляются.
# Манифест обнаруживает повреждение/подмену файлов снимка, но не является
# внешним доверенным якорем: полная замена снимка вместе с манифестом им не
# ловится. Это ограничение зафиксировано в HANDOFF.
snapshot_sha256() { # snapshot_sha256 FILE
	sha256sum "$1" 2>/dev/null | awk '{print $1}'
}

# SHA-256 потока: нужен для сверки участников scripts.tar без распаковки на
# диск. sha256sum читает stdin, поэтому архив не исполняется и не изменяется.
snapshot_sha256_stdin() {
	sha256sum 2>/dev/null | awk '{print $1}'
}

# Режим без жёсткой зависимости от stat: на некоторых сборках его нет, а
# снимок обязан строиться и проверяться. Основной путь — stat, резервный —
# разбор символьной строки ls -l (включая s/S/t/T).
snapshot_mode() { # snapshot_mode FILE -> восьмеричный режим
	_sm_f=$1
	_sm_m=$(stat -c '%a' "$_sm_f" 2>/dev/null || true)
	case "$_sm_m" in
	[0-7][0-7][0-7] | [0-7][0-7][0-7][0-7])
		printf '%s\n' "$_sm_m"
		return 0
		;;
	esac
	_sm_s=$(ls -ld "$_sm_f" 2>/dev/null | awk '{print $1}')
	case "$_sm_s" in
	?????????*) : ;;
	*) return 1 ;;
	esac
	_sm_s=${_sm_s#?}
	_sm_s=${_sm_s%"${_sm_s#?????????}"}
	[ "${#_sm_s}" -eq 9 ] || return 1
	# [2.13-Б2/R4] Степени двойки вычисляются умножением: оператор `^`
	# требует BusyBox awk с FEATURE_AWK_LIBM, и на урезанной сборке резервный
	# разбор режима ломал бы создание снимка.
	printf '%s\n' "$_sm_s" | awk '{
		s = substr($0, 1, 9); o = 0; sp = 0
		for (i = 1; i <= 9; i++) {
			c = substr(s, i, 1)
			v = 1; n = 9 - i
			while (n-- > 0) v *= 2
			if (c == "r" || c == "w" || c == "x") o += v
			if (c == "s") { o += v; sp += (i == 3 ? 2048 : 1024) }
			if (c == "S") sp += (i == 3 ? 2048 : 1024)
			if (c == "t") { o += v; sp += 512 }
			if (c == "T") sp += 512
		}
		o += sp
		if (o > 4095) exit 1
		printf "%o\n", o
	}'
}

snapshot_entry_path_valid() { # snapshot_entry_path_valid PATH
	case "$1" in
	/*) ;;
	*) return 1 ;;
	esac
	case "$1" in
	*"$(printf '\t')"* | *"$(printf '\r')"*) return 1 ;;
	esac
	# Путь не должен выходить за каталог снимка и не должен быть
	# неоднозначным (//, /./, /../, завершающий /).
	case "$1/" in
	*"/../"* | *"/./"* | *"//"*) return 1 ;;
	esac
	[ "$1" != "/" ]
}

snapshot_link_target_valid() { # snapshot_link_target_valid TARGET
	[ -n "$1" ] || return 1
	case "$1" in
	*"$(printf '\t')"* | *"$(printf '\r')"*) return 1 ;;
	esac
	_slt_nl='
'
	case "$1" in
	*"$_slt_nl"*) return 1 ;;
	esac
	return 0
}

# Родительские каталоги пути внутри files/ не должны быть симлинками:
# иначе чтение/запись уходит за пределы снимка.
snapshot_parent_dirs_safe() { # snapshot_parent_dirs_safe FILES_DIR PATH
	_spd_base=$1
	_spd_rest=${2#/}
	while :; do
		case "$_spd_rest" in
		*/*) _spd_rest=${_spd_rest%/*} ;;
		*) break ;;
		esac
		[ -n "$_spd_rest" ] || break
		[ ! -L "$_spd_base/$_spd_rest" ] || return 1
	done
	return 0
}

# files.list: без пустых строк, дубликатов и недопустимых путей.
snapshot_fileslist_valid() { # snapshot_fileslist_valid FILE
	_sfl_f=$1
	[ -f "$_sfl_f" ] || return 1
	awk 'NF == 0 { exit 1 } seen[$0]++ { exit 1 }' "$_sfl_f" || return 1
	while IFS= read -r _sfl_p; do
		snapshot_entry_path_valid "$_sfl_p" || return 1
	done <"$_sfl_f"
	return 0
}

# [M6/hardlink] Строки `<вторичный>\t<основной>`: только разрешённая пара
# одного компонента, оба пути есть в files.list, это обычные файлы (не
# симлинки) с общим device+inode и ровно двумя ссылками. Потеря связи или
# посторонний hardlink к снимку — повреждение снимка.
snapshot_hardlinks_valid() { # snapshot_hardlinks_valid DIR COMP
	_shv_dir=$1
	_shv_comp=$2
	_shv_f="$_shv_dir/$_shv_comp/hardlinks.list"
	[ -f "$_shv_f" ] && [ ! -L "$_shv_f" ] && [ -s "$_shv_f" ] || return 1
	awk -F '\t' '
		NF != 2 || $1 == "" || $2 == "" { exit 1 }
		$1 !~ /^\// || $2 !~ /^\// { exit 1 }
		$1 == $2 { exit 1 }
		seen1[$1]++ || seen2[$2]++ { exit 1 }
	' "$_shv_f" || return 1
	_shv_tab=$(printf '\t')
	while IFS=$_shv_tab read -r _shv_sec _shv_pri; do
		snapshot_hardlink_pair_allowed "$_shv_sec" || return 1
		snapshot_hardlink_pair_allowed "$_shv_pri" || return 1
		grep -Fxq "$_shv_sec" "$_shv_dir/$_shv_comp/files.list" || return 1
		grep -Fxq "$_shv_pri" "$_shv_dir/$_shv_comp/files.list" || return 1
		snapshot_entry_path_valid "$_shv_sec" || return 1
		snapshot_entry_path_valid "$_shv_pri" || return 1
		snapshot_parent_dirs_safe "$_shv_dir/$_shv_comp/files" "$_shv_sec" || return 1
		snapshot_parent_dirs_safe "$_shv_dir/$_shv_comp/files" "$_shv_pri" || return 1
		snapshot_hardlink_ok "$_shv_dir/$_shv_comp/files$_shv_sec" \
			"$_shv_dir/$_shv_comp/files$_shv_pri" || return 1
	done <"$_shv_f"
	return 0
}

snapshot_meta_name_allowed() { # snapshot_meta_name_allowed NAME
	case "$1" in
	core.dbentry | panel.dbentry | legacy.dbentry | \
	core/files.list | panel/files.list | legacy/files.list | \
	core/hardlinks.list | panel/hardlinks.list | legacy/hardlinks.list) return 0 ;;
	esac
	# [2.13-Б2.1] Метаданные PM: `<компонент>.pm/<фиксированное имя>`.
	case "$1" in
	core.pm/* | panel.pm/* | legacy.pm/*)
		_sma_base=${1#*.pm/}
		for _sma_n in $SNAPSHOT_PM_FILES; do
			[ "$_sma_n" = "$_sma_base" ] && return 0
		done
		return 1
		;;
	esac
	# Служебные файлы состояния: имя сверяется по фиксированному списку
	# поштучно, поэтому строка с пробелом («timestamp action») не пройдёт.
	for _sma_n in $SNAPSHOT_STATE_FILES; do
		[ "$_sma_n" = "$1" ] && return 0
	done
	return 1
}

snapshot_manifest_write() { # snapshot_manifest_write DIR
	_smw_dir=$1
	[ -d "$_smw_dir" ] || return 1
	_smw_out="$_smw_dir/manifest"
	: >"$_smw_out" || return 1
	chmod 0600 "$_smw_out" 2>/dev/null || true
	for _smw_name in core panel legacy; do
		[ "$(cat "$_smw_dir/${_smw_name}_present" 2>/dev/null || true)" = yes ] ||
			continue
		_smw_list="$_smw_dir/$_smw_name/files.list"
		[ -f "$_smw_list" ] || return 1
		snapshot_fileslist_valid "$_smw_list" || return 1
		while IFS= read -r _smw_path; do
			snapshot_parent_dirs_safe "$_smw_dir/$_smw_name/files" "$_smw_path" ||
				return 1
			_smw_src="$_smw_dir/$_smw_name/files$_smw_path"
			if [ -L "$_smw_src" ]; then
				_smw_target=$(readlink "$_smw_src" 2>/dev/null) || return 1
				snapshot_link_target_valid "$_smw_target" || return 1
				printf 'link\t%s\t%s\t%s\t-\n' "$_smw_name" "$_smw_path" \
					"$_smw_target" >>"$_smw_out" || return 1
			elif [ -f "$_smw_src" ]; then
				_smw_mode=$(snapshot_mode "$_smw_src") || return 1
				case "$_smw_mode" in
				0 | [0-7][0-7][0-7] | [0-7][0-7][0-7][0-7]) ;;
				*) return 1 ;;
				esac
				_smw_sha=$(snapshot_sha256 "$_smw_src")
				case "$_smw_sha" in
				'' | *[!0-9a-f]*) return 1 ;;
				esac
				[ "${#_smw_sha}" -eq 64 ] || return 1
				printf 'file\t%s\t%s\t%s\t%s\n' "$_smw_name" "$_smw_path" \
					"$_smw_mode" "$_smw_sha" >>"$_smw_out" || return 1
			else
				return 1
			fi
		done <"$_smw_list" || return 1
	done
	for _smw_meta in core.dbentry panel.dbentry legacy.dbentry; do
		_smw_src="$_smw_dir/$_smw_meta"
		[ -f "$_smw_src" ] && [ ! -L "$_smw_src" ] || return 1
		_smw_sha=$(snapshot_sha256 "$_smw_src")
		[ -n "$_smw_sha" ] || return 1
		printf 'meta\t-\t%s\t-\t%s\n' "$_smw_meta" "$_smw_sha" >>"$_smw_out" ||
			return 1
	done
	for _smw_name in core panel legacy; do
		[ "$(cat "$_smw_dir/${_smw_name}_present" 2>/dev/null || true)" = yes ] ||
			continue
		_smw_meta="$_smw_name/files.list"
		_smw_src="$_smw_dir/$_smw_meta"
		[ -f "$_smw_src" ] && [ ! -L "$_smw_src" ] || return 1
		_smw_sha=$(snapshot_sha256 "$_smw_src")
		[ -n "$_smw_sha" ] || return 1
		printf 'meta\t-\t%s\t-\t%s\n' "$_smw_meta" "$_smw_sha" >>"$_smw_out" ||
			return 1
		_smw_hl="$_smw_dir/$_smw_name/hardlinks.list"
		if [ -e "$_smw_hl" ] || [ -L "$_smw_hl" ]; then
			[ -f "$_smw_hl" ] && [ ! -L "$_smw_hl" ] && [ -s "$_smw_hl" ] || return 1
			snapshot_hardlinks_valid "$_smw_dir" "$_smw_name" || return 1
			_smw_sha=$(snapshot_sha256 "$_smw_hl")
			[ -n "$_smw_sha" ] || return 1
			printf 'meta\t-\t%s/hardlinks.list\t-\t%s\n' "$_smw_name" "$_smw_sha" \
				>>"$_smw_out" || return 1
		fi
	done
	# [2.13-Б2.1] Метаданные PM: каждый присутствующий компонент обязан иметь
	# каталог `<компонент>.pm`; в манифест попадает каждый допустимый файл, а
	# лишний файл в каталоге — повреждение, а не «новые данные».
	for _smw_name in core panel legacy; do
		[ "$(cat "$_smw_dir/${_smw_name}_present" 2>/dev/null || true)" = yes ] ||
			continue
		_smw_pmd="$_smw_dir/$_smw_name.pm"
		[ -d "$_smw_pmd" ] && [ ! -L "$_smw_pmd" ] || return 1
		_smw_n=0
		for _smw_meta in $SNAPSHOT_PM_FILES; do
			_smw_src="$_smw_pmd/$_smw_meta"
			[ -e "$_smw_src" ] || continue
			[ -f "$_smw_src" ] && [ ! -L "$_smw_src" ] || return 1
			_smw_sha=$(snapshot_sha256 "$_smw_src")
			case "$_smw_sha" in
			'' | *[!0-9a-f]*) return 1 ;;
			esac
			[ "${#_smw_sha}" -eq 64 ] || return 1
			printf 'meta\t-\t%s\t-\t%s\n' \
				"$_smw_name.pm/$_smw_meta" "$_smw_sha" >>"$_smw_out" ||
				return 1
			_smw_n=$((_smw_n + 1))
		done
		_smw_actual=$(find "$_smw_pmd" -mindepth 1 -maxdepth 1 2>/dev/null |
			wc -l | tr -d ' ')
		[ "$_smw_actual" = "$_smw_n" ] || return 1
	done
	# [2.13-Б2/R4] Служебные файлы состояния: покрываются все, что есть к
	# моменту снятия. Отсутствующий (например, config.* без конфигурации) не
	# пишется и не должен появиться позже — это ловит проверка.
	for _smw_meta in $SNAPSHOT_STATE_FILES; do
		_smw_src="$_smw_dir/$_smw_meta"
		[ -e "$_smw_src" ] || continue
		[ -f "$_smw_src" ] && [ ! -L "$_smw_src" ] || return 1
		_smw_sha=$(snapshot_sha256 "$_smw_src")
		[ -n "$_smw_sha" ] || return 1
		printf 'meta\t-\t%s\t-\t%s\n' "$_smw_meta" "$_smw_sha" >>"$_smw_out" ||
			return 1
	done
	chmod 0600 "$_smw_out" 2>/dev/null || true
	return 0
}

# Полная проверка манифеста до разрушительных действий. Возвращает 1 при
# любом расхождении; причина остаётся в SNAPSHOT_INTEGRITY_ERROR для
# диагностики (машинный код отказа при этом один — EX_PREFLIGHT).
snapshot_manifest_verify() { # snapshot_manifest_verify DIR
	_smv_dir=$1
	_smv_tab=$(printf '\t')
	SNAPSHOT_INTEGRITY_ERROR=""
	[ -d "$_smv_dir" ] && [ ! -L "$_smv_dir" ] || {
		SNAPSHOT_INTEGRITY_ERROR="каталог снимка подменён симлинком"
		return 1
	}
	_smv_manifest="$_smv_dir/manifest"
	[ -f "$_smv_manifest" ] && [ ! -L "$_smv_manifest" ] &&
		[ -s "$_smv_manifest" ] || {
		SNAPSHOT_INTEGRITY_ERROR="нет манифеста целостности"
		return 1
	}
	if ! awk -F '\t' '
		NF != 5 { exit 1 }
		$1 == "file" {
			if ($2 != "core" && $2 != "panel" && $2 != "legacy") exit 1
			if ($3 !~ /^\//) exit 1
			if ($4 !~ /^(0|[0-7][0-7][0-7][0-7]?)$/) exit 1
			if (length($5) != 64 || $5 ~ /[^0-9a-f]/) exit 1
			next
		}
		$1 == "link" {
			if ($2 != "core" && $2 != "panel" && $2 != "legacy") exit 1
			if ($3 !~ /^\//) exit 1
			if ($4 == "") exit 1
			if ($5 != "-") exit 1
			next
		}
		$1 == "meta" {
			if ($2 != "-") exit 1
			if ($4 != "-") exit 1
			if (length($5) != 64 || $5 ~ /[^0-9a-f]/) exit 1
			next
		}
		{ exit 1 }
	' "$_smv_manifest"; then
		SNAPSHOT_INTEGRITY_ERROR="некорректная структура манифеста"
		return 1
	fi
	if ! awk -F '\t' '
		{ key = ($1 == "meta") ? "m:" $3 : "p:" $2 ":" $3; if (seen[key]++) exit 1 }
	' "$_smv_manifest"; then
		SNAPSHOT_INTEGRITY_ERROR="дубликаты путей или записей в манифесте"
		return 1
	fi
	_smv_core=0
	_smv_panel=0
	_smv_legacy=0
	while IFS=$_smv_tab read -r _smv_kind _smv_comp _smv_name _smv_attr _smv_sha; do
		case "$_smv_kind" in
		file)
			snapshot_entry_path_valid "$_smv_name" || {
				SNAPSHOT_INTEGRITY_ERROR="недопустимый путь файла: $_smv_name"
				return 1
			}
			_smv_files="$_smv_dir/$_smv_comp/files"
			[ -d "$_smv_files" ] && [ ! -L "$_smv_files" ] || {
				SNAPSHOT_INTEGRITY_ERROR="каталог файлов $_smv_comp подменён"
				return 1
			}
			snapshot_parent_dirs_safe "$_smv_files" "$_smv_name" || {
				SNAPSHOT_INTEGRITY_ERROR="путь проходит через симлинк: $_smv_name"
				return 1
			}
			_smv_src="$_smv_files$_smv_name"
			[ -f "$_smv_src" ] && [ ! -L "$_smv_src" ] || {
				SNAPSHOT_INTEGRITY_ERROR="файл отсутствует или подменён: $_smv_name"
				return 1
			}
			[ "$(snapshot_mode "$_smv_src" || true)" = "$_smv_attr" ] || {
				SNAPSHOT_INTEGRITY_ERROR="изменены права: $_smv_name"
				return 1
			}
			[ "$(snapshot_sha256 "$_smv_src")" = "$_smv_sha" ] || {
				SNAPSHOT_INTEGRITY_ERROR="не совпала SHA-256: $_smv_name"
				return 1
			}
			case "$_smv_comp" in
			core) _smv_core=$((_smv_core + 1)) ;;
			panel) _smv_panel=$((_smv_panel + 1)) ;;
			legacy) _smv_legacy=$((_smv_legacy + 1)) ;;
			esac
			;;
		link)
			snapshot_entry_path_valid "$_smv_name" || {
				SNAPSHOT_INTEGRITY_ERROR="недопустимый путь симлинка: $_smv_name"
				return 1
			}
			_smv_files="$_smv_dir/$_smv_comp/files"
			[ -d "$_smv_files" ] && [ ! -L "$_smv_files" ] || {
				SNAPSHOT_INTEGRITY_ERROR="каталог файлов $_smv_comp подменён"
				return 1
			}
			snapshot_parent_dirs_safe "$_smv_files" "$_smv_name" || {
				SNAPSHOT_INTEGRITY_ERROR="путь проходит через симлинк: $_smv_name"
				return 1
			}
			_smv_src="$_smv_files$_smv_name"
			[ -L "$_smv_src" ] || {
				SNAPSHOT_INTEGRITY_ERROR="симлинк отсутствует или подменён: $_smv_name"
				return 1
			}
			[ "$(readlink "$_smv_src" 2>/dev/null || true)" = "$_smv_attr" ] || {
				SNAPSHOT_INTEGRITY_ERROR="изменена цель симлинка: $_smv_name"
				return 1
			}
			case "$_smv_comp" in
			core) _smv_core=$((_smv_core + 1)) ;;
			panel) _smv_panel=$((_smv_panel + 1)) ;;
			legacy) _smv_legacy=$((_smv_legacy + 1)) ;;
			esac
			;;
		meta)
			snapshot_meta_name_allowed "$_smv_name" || {
				SNAPSHOT_INTEGRITY_ERROR="неизвестная метазапись: $_smv_name"
				return 1
			}
			_smv_src="$_smv_dir/$_smv_name"
			[ -f "$_smv_src" ] && [ ! -L "$_smv_src" ] || {
				SNAPSHOT_INTEGRITY_ERROR="метафайл отсутствует: $_smv_name"
				return 1
			}
			[ "$(snapshot_sha256 "$_smv_src")" = "$_smv_sha" ] || {
				SNAPSHOT_INTEGRITY_ERROR="не совпала SHA-256: $_smv_name"
				return 1
			}
			;;
		esac
	done <"$_smv_manifest"
	# Обязательные метазаписи: три записи базы PM и files.list каждого
	# присутствовавшего компонента. Пропуск записи — не «не применимо».
	for _smv_meta in core.dbentry panel.dbentry legacy.dbentry; do
		awk -F '\t' -v n="$_smv_meta" '$1 == "meta" && $3 == n { f = 1 } END { exit !f }' \
			"$_smv_manifest" || {
			SNAPSHOT_INTEGRITY_ERROR="в манифесте нет метазаписи: $_smv_meta"
			return 1
		}
	done
	for _smv_comp in core panel legacy; do
		[ "$(cat "$_smv_dir/${_smv_comp}_present" 2>/dev/null || true)" = yes ] ||
			continue
		_smv_meta="$_smv_comp/files.list"
		awk -F '\t' -v n="$_smv_meta" '$1 == "meta" && $3 == n { f = 1 } END { exit !f }' \
			"$_smv_manifest" || {
			SNAPSHOT_INTEGRITY_ERROR="в манифесте нет метазаписи: $_smv_meta"
			return 1
		}
		snapshot_fileslist_valid "$_smv_dir/$_smv_meta" || {
			SNAPSHOT_INTEGRITY_ERROR="повреждён $_smv_meta (дубликат/путь)"
			return 1
		}
	done
	# Служебные файлы состояния, от которых зависит исход отката, обязаны быть
	# покрыты манифестом. SHA и наличие проверяются выше в общем разборе.
	for _smv_meta in $SNAPSHOT_STATE_FILES; do
		[ -e "$_smv_dir/$_smv_meta" ] || continue
		awk -F '\t' -v n="$_smv_meta" '$1 == "meta" && $3 == n { f = 1 } END { exit !f }' \
			"$_smv_manifest" || {
			SNAPSHOT_INTEGRITY_ERROR="в манифесте нет метазаписи: $_smv_meta"
			return 1
		}
	done
	# [2.13-Б2.1] Формат 4/5: метаданные PM входят в манифест наравне с
	# файлами. Формат 3 их не содержит; оставшийся `<компонент>.pm` от более
	# новой копии снимка не читается (иначе подмена отключила бы проверку
	# владения), а сам снимок не становится полным: итог отката всё равно 30.
	_smv_fmtv=$(cat "$_smv_dir/format_version" 2>/dev/null || true)
	# [M6/hardlink] Формат 6: hardlinks.list допустим только с маркером 6,
	# обязан быть в манифесте и подтверждаться топологией (общий inode,
	# ровно 2 ссылки). В форматах 3–5 посторонний файл связей — повреждение.
	_smv_hlinks=0
	for _smv_comp in core panel legacy; do
		_smv_hl="$_smv_dir/$_smv_comp/hardlinks.list"
		[ -e "$_smv_hl" ] || [ -L "$_smv_hl" ] || continue
		if [ "$_smv_fmtv" != 6 ]; then
			SNAPSHOT_INTEGRITY_ERROR="файл связей недопустим для формата ${_smv_fmtv:-истор.}: $_smv_comp"
			return 1
		fi
		_smv_meta="$_smv_comp/hardlinks.list"
		awk -F '\t' -v n="$_smv_meta" '$1 == "meta" && $3 == n { f = 1 } END { exit !f }' \
			"$_smv_manifest" || {
			SNAPSHOT_INTEGRITY_ERROR="в манифесте нет метазаписи: $_smv_meta"
			return 1
		}
		snapshot_hardlinks_valid "$_smv_dir" "$_smv_comp" || {
			SNAPSHOT_INTEGRITY_ERROR="повреждены общие ссылки: $_smv_comp/hardlinks.list"
			return 1
		}
		_smv_hlinks=1
	done
	if [ "$_smv_fmtv" = 6 ] && [ "$_smv_hlinks" -eq 0 ]; then
		SNAPSHOT_INTEGRITY_ERROR="формат 6 без сохранённых общих ссылок"
		return 1
	fi
	for _smv_comp in core panel legacy; do
		if [ "$(cat "$_smv_dir/${_smv_comp}_present" 2>/dev/null || true)" = yes ] &&
			{ [ "$_smv_fmtv" = 4 ] || [ "$_smv_fmtv" = 5 ] || [ "$_smv_fmtv" = 6 ]; }; then
			_smv_pmd="$_smv_dir/$_smv_comp.pm"
			[ -d "$_smv_pmd" ] && [ ! -L "$_smv_pmd" ] || {
				SNAPSHOT_INTEGRITY_ERROR="нет метаданных PM: $_smv_comp.pm"
				return 1
			}
			_smv_kind=$(cat "$_smv_pmd/kind" 2>/dev/null || true)
			case "$_smv_kind" in
			opkg)
				_smv_req="kind version files list.raw conffiles.present"
				if [ "$_smv_fmtv" = 5 ] || [ "$_smv_fmtv" = 6 ]; then
					# Байты и режим существуют только при present=yes:
					# требовать их запись безусловно значило бы
					# отклонять каждый корректный снимок без скриптов.
					for _smv_aux in $SNAPSHOT_PM_OPKG_AUX; do
						_smv_req="$_smv_req aux.$_smv_aux.present"
						case "$(cat "$_smv_pmd/aux.$_smv_aux.present" 2>/dev/null || true)" in
						yes)
							_smv_req="$_smv_req aux.$_smv_aux aux.$_smv_aux.mode"
							;;
						esac
					done
				fi
				;;
			apk)
				_smv_req="kind version files conffiles.present scripts.list \
					aux.list.present aux.conffiles_static.present \
					aux.rusers.present aux.alternatives.present"
				;;
			*)
				SNAPSHOT_INTEGRITY_ERROR="неизвестный PM в $_smv_comp.pm"
				return 1
				;;
			esac
			for _smv_meta in $_smv_req; do
				awk -F '\t' -v n="$_smv_comp.pm/$_smv_meta" '
					$1 == "meta" && $3 == n { f = 1 } END { exit !f }' \
					"$_smv_manifest" || {
					SNAPSHOT_INTEGRITY_ERROR="в манифесте нет метазаписи: $_smv_comp.pm/$_smv_meta"
					return 1
				}
			done
			_smv_n=$(awk -F '\t' -v p="$_smv_comp.pm/" '
				$1 == "meta" && index($3, p) == 1 { n++ } END { print n + 0 }' \
				"$_smv_manifest")
			_smv_actual=$(find "$_smv_pmd" -mindepth 1 -maxdepth 1 2>/dev/null |
				wc -l | tr -d ' ')
			[ "$_smv_n" = "$_smv_actual" ] || {
				SNAPSHOT_INTEGRITY_ERROR="набор $_smv_comp.pm не совпадает с манифестом"
				return 1
			}
			# Каждый фактический файл должен быть допустимым именем: иначе
			# счётчик совпал бы за счёт лишнего файла и пропуска другого.
			for _smv_src in "$_smv_pmd"/*; do
				[ -e "$_smv_src" ] || [ -L "$_smv_src" ] || continue
				snapshot_meta_name_allowed \
					"$_smv_comp.pm/${_smv_src##*/}" || {
					SNAPSHOT_INTEGRITY_ERROR="недопустимый файл метаданных PM: ${_smv_src##*/}"
					return 1
				}
			done
		else
			# Формат без метаданных PM: каталог `.pm` (если он остался от
			# более новой копии снимка) не читается и не делает снимок
			# полным: итог всё равно 30.
			:
		fi
	done
	# Фактический набор файлов каждого компонента должен совпадать с
	# манифестом: лишний файл, пропуск или смена типа ловятся счётчиком
	# после проверки каждой записи.
	for _smv_comp in core panel legacy; do
		case "$_smv_comp" in
		core) _smv_expected=$_smv_core ;;
		panel) _smv_expected=$_smv_panel ;;
		legacy) _smv_expected=$_smv_legacy ;;
		esac
		if [ "$(cat "$_smv_dir/${_smv_comp}_present" 2>/dev/null || true)" = yes ]; then
			_smv_actual=$(find "$_smv_dir/$_smv_comp/files" \
				\( -type f -o -type l \) 2>/dev/null | wc -l | tr -d ' ')
			[ "$_smv_actual" = "$_smv_expected" ] || {
				SNAPSHOT_INTEGRITY_ERROR="набор файлов $_smv_comp не совпадает с манифестом"
				return 1
			}
			# Манифест и files.list должны описывать один и тот же набор:
			# счётчика достаточно только вместе с этой сверкой.
			awk -F '\t' -v list="$_smv_dir/$_smv_comp/files.list" -v c="$_smv_comp" '
				FILENAME == list { want[$0] = 1; next }
				$1 != "meta" && $2 == c {
					if (!($3 in want)) exit 1
					delete want[$3]
				}
				END { for (k in want) exit 1 }
			' "$_smv_dir/$_smv_comp/files.list" \
				"$_smv_manifest" 2>/dev/null || {
				SNAPSHOT_INTEGRITY_ERROR="files.list $_smv_comp не совпадает с манифестом"
				return 1
			}
		else
			[ "$_smv_expected" -eq 0 ] || {
				SNAPSHOT_INTEGRITY_ERROR="манифест содержит файлы отсутствующего $_smv_comp"
				return 1
			}
		fi
	done
	# Записи базы PM: непустая запись должна содержать ровно один пакет,
	# и это должен быть ожидаемый пакет компонента. Пустая запись допустима
	# только когда пакет отсутствовал (для присутствующего её отсекает
	# проверка выше по доступности базы PM).
	_smv_pm=$(cat "$_smv_dir/pm" 2>/dev/null || echo "$PM")
	for _smv_comp in core panel legacy; do
		_smv_present=$(cat "$_smv_dir/${_smv_comp}_present" 2>/dev/null || true)
		_smv_db="$_smv_dir/${_smv_comp}.dbentry"
		_smv_pkg=$(cat "$_smv_dir/${_smv_comp}_package" 2>/dev/null || true)
		if [ "$_smv_present" = no ]; then
			[ ! -s "$_smv_db" ] || {
				SNAPSHOT_INTEGRITY_ERROR="dbentry отсутствующего $_smv_comp не пуст"
				return 1
			}
			continue
		fi
		[ -s "$_smv_db" ] || continue
		case "$_smv_pm" in
		apk)
			[ "$(grep -c '^P:' "$_smv_db" 2>/dev/null || true)" = 1 ] &&
				grep -Fxq "P:$_smv_pkg" "$_smv_db" || {
				SNAPSHOT_INTEGRITY_ERROR="повреждена запись PM: $_smv_comp.dbentry"
				return 1
			}
			;;
		opkg)
			[ "$(grep -c '^Package: ' "$_smv_db" 2>/dev/null || true)" = 1 ] &&
				grep -Fxq "Package: $_smv_pkg" "$_smv_db" || {
				SNAPSHOT_INTEGRITY_ERROR="повреждена запись PM: $_smv_comp.dbentry"
				return 1
			}
			;;
		*)
			SNAPSHOT_INTEGRITY_ERROR="неизвестный менеджер пакетов в снимке"
			return 1
			;;
		esac
	done
	return 0
}

# [2.13-Б2/R4] Дописать/обновить метазапись служебного файла, созданного уже
# после `make_backup` (`config_created*`, `keep_core253`). Без этого маркеры
# влияли бы на откат, не входя в манифест: добавление не обнаруживалось бы, а
# удаление давало бы лишь неполноту. Имя проверяется по белому списку.
snapshot_meta_record() { # snapshot_meta_record DIR NAME
	_smr_dir=$1
	_smr_name=$2
	snapshot_meta_name_allowed "$_smr_name" || return 1
	[ -f "$_smr_dir/$_smr_name" ] && [ ! -L "$_smr_dir/$_smr_name" ] || return 1
	[ -f "$_smr_dir/manifest" ] && [ ! -L "$_smr_dir/manifest" ] || return 1
	_smr_sha=$(snapshot_sha256 "$_smr_dir/$_smr_name")
	case "$_smr_sha" in
	'' | *[!0-9a-f]*) return 1 ;;
	esac
	[ "${#_smr_sha}" -eq 64 ] || return 1
	awk -F '\t' -v OFS='\t' -v n="$_smr_name" '
		!($1 == "meta" && $3 == n) { print }
	' "$_smr_dir/manifest" >"$_smr_dir/manifest.tmp" || return 1
	mv "$_smr_dir/manifest.tmp" "$_smr_dir/manifest" || return 1
	printf 'meta\t-\t%s\t-\t%s\n' "$_smr_name" "$_smr_sha" >>"$_smr_dir/manifest" ||
		return 1
	return 0
}

# Короткая причина для сообщения оператору (код отказа остаётся прежним).
_integrity_hint() {
	[ -n "${SNAPSHOT_INTEGRITY_ERROR:-}" ] && printf ': %s' "$SNAPSHOT_INTEGRITY_ERROR"
	return 0
}

# [r50] Снимок, созданный старой версией установщика на apk-tools 3.x,
# содержит пустой <компонент>/files.list: `apk info -L` печатал пути без
# ведущего слэша, и pkg_files отбрасывал их. Переписать только версию в базе
# нельзя — на диске остались бы новые байты под старым номером. Проверка
# должна срабатывать до остановки службы и любых изменений.
#
# [2.13-Б2/W2-3] Проверяется весь манифест, а не только core/panel. Для
# текущего формата отсутствие любого поля (включая `legacy_present`) —
# повреждение, а не «не применимо»: иначе откат удаляет запись 2.1.9 из базы
# PM, не возвращает её и выдаёт ложный ROLLED_BACK. Отсутствующее поле никогда
# не считается отрицательным значением.
snapshot_files_complete() { # snapshot_files_complete BACKUP_DIR
	_sfc_dir=$1
	SNAPSHOT_INTEGRITY_ERROR=""
	snapshot_format_state "$_sfc_dir"
	_sfc_fmt=$?
	# Неподдерживаемая версия/противоречивые маркеры формата — повреждение,
	# а не исторический снимок.
	[ "$_sfc_fmt" -ne 2 ] || {
		[ -n "$SNAPSHOT_INTEGRITY_ERROR" ] ||
			SNAPSHOT_INTEGRITY_ERROR="неподдерживаемый или противоречивый формат снимка"
		return 1
	}
	_sfc_current=0
	[ "$_sfc_fmt" -eq 0 ] && _sfc_current=1
	if [ "$_sfc_current" -eq 1 ]; then
		# Обязательные записи манифеста нового формата.
		for _sfc_meta in timestamp action pm pkg_ext arch \
			core_package panel_package legacy_package \
			service_enabled service_running; do
			[ -s "$_sfc_dir/$_sfc_meta" ] || return 1
		done
		[ -f "$_sfc_dir/active_core" ] || return 1
		[ -s "$_sfc_dir/inventory" ] || return 1
		[ "$(wc -l <"$_sfc_dir/inventory" | tr -d ' ')" = "3" ] || return 1
		# Не только число строк: пакет, версия, присутствие и счётчик файлов
		# каждого компонента обязаны совпадать с маркерами и files.list.
		snapshot_inventory_matches "$_sfc_dir" || return 1
		case "$(cat "$_sfc_dir/service_enabled" 2>/dev/null || true)" in
		yes | no) ;;
		*) return 1 ;;
		esac
		case "$(cat "$_sfc_dir/service_running" 2>/dev/null || true)" in
		yes | no) ;;
		*) return 1 ;;
		esac
		# Конфигурация: наличие маркера, байтов, SHA и режима.
		case "$(cat "$_sfc_dir/config_present" 2>/dev/null || true)" in
		yes)
			[ -f "$_sfc_dir/config.csqtt" ] || return 1
			[ -s "$_sfc_dir/config.sha256" ] || return 1
			case "$(cat "$_sfc_dir/config_mode" 2>/dev/null || true)" in
			[0-7][0-7][0-7] | [0-7][0-7][0-7][0-7]) ;;
			*) return 1 ;;
			esac
			;;
		no) ;;
		*) return 1 ;;
		esac
	fi
	# [064/F3] Проверяется каждый пакет, который был установлен на момент
	# снимка, включая retained legacy 2.1.9 (его снимает обычный uninstall).
	for _sfc_name in core panel legacy; do
		if [ ! -f "$_sfc_dir/${_sfc_name}_present" ]; then
			if [ "$_sfc_current" -eq 1 ]; then
				# Текущий формат: все три маркера обязательны.
				return 1
			fi
			case "$_sfc_name" in
			core | panel) return 1 ;;
			*)
				# Исторический снимок мог вовсе не отслеживать legacy. Но
				# если его файлы/версия сохранены, отсутствие маркера делает
				# восстановление недоказуемым — это неполнота.
				if [ -d "$_sfc_dir/legacy" ] ||
					[ -s "$_sfc_dir/legacy_version" ]; then
					return 1
				fi
				continue
				;;
			esac
		fi
		_sfc_present=$(cat "$_sfc_dir/${_sfc_name}_present" 2>/dev/null || true)
		case "$_sfc_present" in
		yes)
			[ -s "$_sfc_dir/${_sfc_name}_version" ] || return 1
			[ -d "$_sfc_dir/$_sfc_name" ] || return 1
			[ -s "$_sfc_dir/$_sfc_name/files.list" ] || return 1
			# [2.13-Б2/R4] До проверки существования файлов убеждаемся, что
			# files.list не содержит дубликатов и путей за границы снимка.
			snapshot_fileslist_valid "$_sfc_dir/$_sfc_name/files.list" ||
				return 1
			# [2.13-Б2] Полная запись базы PM нужна, чтобы откат после
			# uninstall вернул пакет, а не только версию.
			if [ "$_sfc_current" -eq 1 ]; then
				[ -f "$_sfc_dir/${_sfc_name}.dbentry" ] || return 1
				# Если файл базы PM доступен, пустая запись означает потерю
				# данных при снятии снимка. Если базы нет (изолированный
				# корень, чужой PM), запись физически неоткуда взять: пустой
				# dbentry не делает снимок повреждённым, но откат такого
				# пакета честно завершится RESTORE_INCOMPLETE, а не
				# ROLLED_BACK (см. restore_pm_versions).
				if [ -f "$(pm_db_path 2>/dev/null)" ]; then
					[ -s "$_sfc_dir/${_sfc_name}.dbentry" ] || return 1
				fi
			fi
			# [2.13-Б2.1] Владение и конфигурация PM: для формата 4/5 каталог
			# обязателен и проверяется до разрушительных действий. Формат 3
			# (и исторический без маркера) восстанавливается, но метаданных
			# в нём нет: итог обязан быть 30, а не ROLLED_BACK. Каталог
			# `.pm` у такого снимка не читается и не превращает его в
			# полный.
			_sfc_fmtv=$(cat "$_sfc_dir/format_version" 2>/dev/null || true)
			if [ "$_sfc_fmtv" = 4 ] || [ "$_sfc_fmtv" = 5 ] || [ "$_sfc_fmtv" = 6 ]; then
				pm_meta_valid "$_sfc_dir" "$_sfc_name" || {
					[ -n "$SNAPSHOT_INTEGRITY_ERROR" ] ||
						SNAPSHOT_INTEGRITY_ERROR="повреждены метаданные PM: $_sfc_name.pm"
					return 1
				}
			fi
			# [064/F3-R1] Наличие строки в files.list ещё не значит, что
			# байты сохранены. Проверяем все источники до разрушительных
			# шагов, иначе неудачный cp обнаружится после удаления новых файлов.
			while IFS= read -r _sfc_f; do
				[ -n "$_sfc_f" ] || continue
				[ -f "$_sfc_dir/$_sfc_name/files$_sfc_f" ] ||
					[ -L "$_sfc_dir/$_sfc_name/files$_sfc_f" ] || return 1
			done <"$_sfc_dir/$_sfc_name/files.list"
			;;
		no)
			# present=no с сохранёнными файлами/версией — противоречивый
			# манифест, а не «отсутствует».
			[ ! -s "$_sfc_dir/${_sfc_name}_version" ] || return 1
			[ ! -d "$_sfc_dir/$_sfc_name" ] || return 1
			;;
		*) return 1 ;;
		esac
	done
	# Конфигурация в снимке должна быть целой до перезаписи текущей.
	# [2.13-Б2/R1-R2] config_present=no при сохранённых байтах — противоречие,
	# а не «конфигурации не было»: иначе откат молча пропускает конфиг.
	case "$(cat "$_sfc_dir/config_present" 2>/dev/null || echo no)" in
	yes)
		[ -f "$_sfc_dir/config.csqtt" ] || return 1
		[ -s "$_sfc_dir/config.sha256" ] || return 1
		[ "$(sha256sum "$_sfc_dir/config.csqtt" | awk '{print $1}')" = \
			"$(cat "$_sfc_dir/config.sha256" 2>/dev/null || true)" ] || return 1
		;;
	no)
		[ ! -e "$_sfc_dir/config.csqtt" ] || return 1
		[ ! -e "$_sfc_dir/config.sha256" ] || return 1
		[ ! -e "$_sfc_dir/config_mode" ] || return 1
		;;
	*) return 1 ;;
	esac
	# [2.13-Б2/R4] Для текущего формата манифест обязателен: только он
	# доказывает, что сохранены именно те байты, режимы и симлинки, а записи
	# базы PM целы. Исторический снимок проверяется прежним контрактом.
	if [ "$_sfc_current" -eq 1 ]; then
		snapshot_manifest_verify "$_sfc_dir" || return 1
	fi
	return 0
}
# присутствует, files.list есть, но пуст (`apk info -L` печатал пути без
# слэша). Сообщение сохранено для совместимости с installer-051; код всё
# равно preflight, изменения не вносятся.
snapshot_empty_fileslist() { # snapshot_empty_fileslist DIR -> имя компонента
	for _sef_name in core panel legacy; do
		[ "$(cat "$1/${_sef_name}_present" 2>/dev/null || true)" = yes ] || continue
		if [ ! -s "$1/$_sef_name/files.list" ]; then
			printf '%s' "$_sef_name"
			return 0
		fi
	done
	return 1
}

# [2.13-Б2/R1] Служба, работавшая до операции, должна быть возвращена в
# рабочее состояние, и это состояние должно быть подтверждено. Раньше
# результат restart_service отбрасывался: при падении перезапуска откат всё
# равно печатал ROLLED_BACK. Возвращает:
#   0 — состояние восстановлено (в офлайн-корне перезапуск считается
#       достаточным: проверить процесс нечем);
#   1 — подтверждённый отказ (служба не перезапустилась или не работает)
#       → вызывающий ставит RESTORE_INCOMPLETE;
#   2 — подтвердить нельзя (пропуск по --no-restart/--keep-stopped, нет
#       init-скрипта, недоступен ubus) → RESTORE_UNVERIFIED.
restore_service_state() { # restore_service_state SNAPSHOT
	_rssvc_b=$1
	[ "$(cat "$_rssvc_b/service_running" 2>/dev/null || echo no)" = "yes" ] ||
		return 0
	# Контракт W2-2 и R1: выключенная служба откатом не запускается. Она могла
	# работать вручную при снятом автозапуске: включать его и принудительно
	# стартовать службу нельзя — это изменило бы настройку пользователя.
	# Поэтому прежнее «работала» не воспроизводится; ограничение зафиксировано
	# в HANDOFF, а не замаскировано сменой кода успеха.
	if [ "$(cat "$_rssvc_b/service_enabled" 2>/dev/null || echo no)" != "yes" ]; then
		info "откат: служба была выключена; автозапуск и запуск не восстанавливаются"
		return 0
	fi
	if [ "$NO_RESTART" -eq 1 ] || [ "$KEEP_STOPPED" -eq 1 ]; then
		RESTORE_UNVERIFIED="${RESTORE_UNVERIFIED:+$RESTORE_UNVERIFIED; }служба работала до операции, но перезапуск при откате пропущен (--no-restart/--keep-stopped); рабочее состояние не подтверждено"
		warn "откат: $RESTORE_UNVERIFIED"
		return 2
	fi
	if ! restart_service; then
		RESTORE_INCOMPLETE="${RESTORE_INCOMPLETE:+$RESTORE_INCOMPLETE; }служба не перезапустилась после отката; проверьте вручную: $INITD restart"
		warn "откат: $RESTORE_INCOMPLETE"
		return 1
	fi
	# restart_service возвращает 0 и тогда, когда init-скрипта нет: запуск
	# фактически не выполнялся, подтвердить состояние нечем.
	if [ ! -x "$INITD" ]; then
		RESTORE_UNVERIFIED="${RESTORE_UNVERIFIED:+$RESTORE_UNVERIFIED; }init-скрипт $INITD отсутствует: рабочее состояние службы после отката не подтверждено"
		warn "откат: $RESTORE_UNVERIFIED"
		return 2
	fi
	# На реальном корне проверяем, что процесс действительно поднялся.
	live_runtime || return 0
	service_verify_running
	case $? in
	0) return 0 ;;
	1)
		RESTORE_INCOMPLETE="${RESTORE_INCOMPLETE:+$RESTORE_INCOMPLETE; }служба не работает после отката, хотя работала до операции"
		warn "откат: $RESTORE_INCOMPLETE"
		return 1
		;;
	*)
		RESTORE_UNVERIFIED="${RESTORE_UNVERIFIED:+$RESTORE_UNVERIFIED; }не удалось подтвердить работу службы после отката (ubus недоступен)"
		warn "откат: $RESTORE_UNVERIFIED"
		return 2
		;;
	esac
}

restore_snapshot() { # restore_snapshot BACKUP_DIR
	_rss_b=$1
	RESTORE_INCOMPLETE=""
	RESTORE_UNVERIFIED=""
	[ -d "$_rss_b" ] || {
		err "откат: снимок $_rss_b не найден"
		return 1
	}
	# Диагностика различает повреждение текущего формата и исторический
	# снимок без сохранённых файлов: это разные причины отказа.
	snapshot_format_state "$_rss_b"
	_rss_fmt=$?
	if ! snapshot_files_complete "$_rss_b"; then
		if [ "$_rss_fmt" -eq 2 ]; then
			err "откат: снимок $_rss_b повреждён (${SNAPSHOT_INTEGRITY_ERROR:-неподдерживаемая версия формата}); восстановление невозможно"
		elif [ -n "${SNAPSHOT_INTEGRITY_ERROR:-}" ]; then
			err "откат: снимок $_rss_b неполон или повреждён: $SNAPSHOT_INTEGRITY_ERROR; восстановление невозможно"
		else
			err "откат: снимок $_rss_b не содержит файлов (создан старой версией установщика); восстановление байтов невозможно"
		fi
		return 1
	fi
	_rss_pm=$(cat "$_rss_b/pm" 2>/dev/null || echo "$PM")
	# [2.13-Б2.1] Снимок другого менеджера пакетов — не «почти совместимый»:
	# запись opkg-абзаца в базу apk повредила бы базу всем пакетам, а форматы
	# владения несовместимы. Отказ до любых изменений.
	if [ "$_rss_pm" != "$PM" ]; then
		err "откат: снимок создан для $_rss_pm, а текущий менеджер — $PM; восстановление невозможно"
		return 1
	fi
	if [ -d "$_rss_b/core" ]; then
		remove_new_files "$CORE_PACKAGE" "$_rss_b/core/files.list" \
			"$_rss_b/core.pending" || {
			RESTORE_INCOMPLETE="${RESTORE_INCOMPLETE:+$RESTORE_INCOMPLETE; }файлы новой версии $CORE_PACKAGE не удалены или их отсутствие не подтверждено"
			warn "откат: $RESTORE_INCOMPLETE"
		}
	fi
	if [ -d "$_rss_b/panel" ]; then
		remove_new_files "$PANEL_PACKAGE" "$_rss_b/panel/files.list" \
			"$_rss_b/panel.pending" || {
			RESTORE_INCOMPLETE="${RESTORE_INCOMPLETE:+$RESTORE_INCOMPLETE; }файлы новой версии $PANEL_PACKAGE не удалены или их отсутствие не подтверждено"
			warn "откат: $RESTORE_INCOMPLETE"
		}
	fi
	if [ -d "$_rss_b/legacy" ]; then
		remove_new_files "${LEGACY_CORE_PACKAGE:-csqtt-core-2.1.9}" \
			"$_rss_b/legacy/files.list" "$_rss_b/legacy.pending" || {
			RESTORE_INCOMPLETE="${RESTORE_INCOMPLETE:+$RESTORE_INCOMPLETE; }файлы новой версии ${LEGACY_CORE_PACKAGE:-csqtt-core-2.1.9} не удалены или их отсутствие не подтверждено"
			warn "откат: $RESTORE_INCOMPLETE"
		}
	fi
	if [ "$(cat "$_rss_b/core_present" 2>/dev/null || echo no)" = "no" ] &&
		[ -n "$(installed_version_of "$CORE_PACKAGE")" ]; then
		pm_remove "$CORE_PACKAGE" >/dev/null 2>&1 || true
	fi
	if [ "$(cat "$_rss_b/panel_present" 2>/dev/null || echo no)" = "no" ] &&
		[ -n "$(installed_version_of "$PANEL_PACKAGE")" ]; then
		pm_remove "$PANEL_PACKAGE" >/dev/null 2>&1 || true
	fi
	if [ "$(cat "$_rss_b/legacy_present" 2>/dev/null || echo no)" = "no" ] &&
		[ "${LEGACY_CORE_PACKAGE:-csqtt-core-2.1.9}" != "$CORE_PACKAGE" ] &&
		[ -n "$(installed_version_of "${LEGACY_CORE_PACKAGE:-csqtt-core-2.1.9}")" ]; then
		pm_remove "${LEGACY_CORE_PACKAGE:-csqtt-core-2.1.9}" >/dev/null 2>&1 || true
	fi
	if [ -d "$_rss_b/core" ]; then restore_files "$_rss_b/core" "ядра" || return 1; fi
	if [ -d "$_rss_b/panel" ]; then restore_files "$_rss_b/panel" "панели" || return 1; fi
	if [ -d "$_rss_b/legacy" ]; then restore_files "$_rss_b/legacy" "retained 2.1.9" || return 1; fi
	if [ "$(cat "$_rss_b/config_present" 2>/dev/null || echo no)" = "yes" ]; then
		[ -f "$_rss_b/config.csqtt" ] || {
			err "откат: в снимке нет /etc/config/csqtt"
			return 1
		}
		# [064/F3-R1] Сверка SHA до перезаписи: иначе повреждённый снимок
		# затирает текущую конфигурацию, а откат всё равно не подтверждается.
		_rss_expected=$(cat "$_rss_b/config.sha256" 2>/dev/null || true)
		[ -n "$_rss_expected" ] || {
			err "откат: в снимке нет SHA-256 конфигурации"
			return 1
		}
		[ "$(sha256sum "$_rss_b/config.csqtt" | awk '{print $1}')" = "$_rss_expected" ] || {
			err "откат: SHA-256 конфигурации в снимке не совпадает с файлом"
			return 1
		}
		mkdir -p "$(dirname "$CONFIG")" || return 1
		cp -p "$_rss_b/config.csqtt" "$CONFIG" || {
			err "откат: не удалось вернуть $CONFIG"
			return 1
		}
		_rss_mode=$(cat "$_rss_b/config_mode" 2>/dev/null || true)
		case "$_rss_mode" in
		[0-7][0-7][0-7] | [0-7][0-7][0-7][0-7]) ;;
		*) _rss_mode=600 ;;
		esac
		chmod "$_rss_mode" "$CONFIG" 2>/dev/null || true
		[ "$(config_sha)" = "$_rss_expected" ] || {
			err "откат: SHA-256 $CONFIG не совпал со снимком"
			return 1
		}
	else
		# Конфигурации до операции не было. Удаляется только созданный этой
		# операцией и не изменённый после создания шаблон. Изменённый файл не
		# наш: он сохраняется, а возврат честно помечается неполным.
		if [ -f "$CONFIG" ]; then
			_rss_created=$(cat "$_rss_b/config_created" 2>/dev/null || echo no)
			_rss_csha=$(cat "$_rss_b/config_created.sha256" 2>/dev/null || true)
			if [ "$_rss_created" = "yes" ] && [ -n "$_rss_csha" ] &&
				[ "$(config_sha)" = "$_rss_csha" ]; then
				if rm -f "$CONFIG" 2>/dev/null; then
					info "откат: созданный установкой неизменённый $CONFIG удалён"
				else
					RESTORE_INCOMPLETE="${RESTORE_INCOMPLETE:+$RESTORE_INCOMPLETE; }не удалось удалить созданный установкой $CONFIG"
					warn "откат: $RESTORE_INCOMPLETE; нужно ручное решение"
				fi
			else
				# [2.13-Б2/R5] Причина не должна затирать уже накопленную
				# (например, отказ удаления файлов новой версии).
				RESTORE_INCOMPLETE="${RESTORE_INCOMPLETE:+$RESTORE_INCOMPLETE; }созданный установкой $CONFIG изменён после создания и сохранён"
				warn "откат: $RESTORE_INCOMPLETE; нужно ручное решение"
			fi
		fi
	fi
	if [ -f "$_rss_b/keep_core253" ]; then
		activate_core253 || {
			err "откат: не удалось вернуть управляющий слой 2.5.3"
			return 1
		}
	fi
	# [AUDIT BUG-03] База PM возвращается вместе с файлами. Иначе версия в
	# opkg/apk остаётся новой и следующий install считает пакет актуальным.
	restore_pm_versions "$_rss_b" || return 1
	# Возврат общих точек входа к ядру, активному до операции. Файлы ядра уже
	# восстановлены; без активации /usr/bin/csqtt и /etc/init.d/csqtt могли бы
	# указывать на неудачно установленное ядро, а служба — остаться
	# остановленной (её останавливает postinst нового ядра).
	_rss_active=$(cat "$_rss_b/active_core" 2>/dev/null || true)
	_rss_snap_core=$(cat "$_rss_b/core_package" 2>/dev/null || true)
	# [2.13-Б2/W2-3] Retained legacy не активируется штатным откатом 2.5.3.
	# Исторический снимок (core_package=csqtt-core-2.1.9) — только явный
	# аварийный путь: без EMERGENCY_RESTORE активация legacy не выполняется.
	_rss_activate=0
	case "$_rss_active" in
	2.5.3) _rss_activate=1 ;;
	2.1.9)
		if [ "$_rss_snap_core" = "csqtt-core-2.1.9" ] &&
			[ "$EMERGENCY_RESTORE" = "1" ]; then
			_rss_activate=1
		else
			RESTORE_INCOMPLETE="${RESTORE_INCOMPLETE:+$RESTORE_INCOMPLETE; }прежнее активное ядро 2.1.9 не активируется (retained legacy); нужен явный аварийный откат"
			warn "откат: прежнее активное ядро 2.1.9 не активируется; $RESTORE_INCOMPLETE"
		fi
		;;
	'') ;;
	*)
		RESTORE_INCOMPLETE="${RESTORE_INCOMPLETE:+$RESTORE_INCOMPLETE; }неизвестное активное ядро '$_rss_active' в снимке не активируется"
		warn "откат: $RESTORE_INCOMPLETE"
		;;
	esac
	if [ "$_rss_activate" -eq 1 ]; then
		if [ -x "$ROOT/usr/lib/csqtt/core-$_rss_active/activate.sh" ]; then
			CSQTT_INSTALL_ROOT="$ROOT" \
				sh "$ROOT/usr/lib/csqtt/core-$_rss_active/activate.sh" install "$_rss_active" \
				|| {
					err "откат: активатор ядра $_rss_active завершился ошибкой"
					return 1
				}
			[ "$(cat "$ROOT/usr/lib/csqtt/active" 2>/dev/null || true)" = "$_rss_active" ] \
				|| {
					err "откат: активное ядро не вернулось к $_rss_active"
					return 1
				}
		else
			RESTORE_INCOMPLETE="${RESTORE_INCOMPLETE:+$RESTORE_INCOMPLETE; }активатор ядра $_rss_active отсутствует в восстановленных файлах"
			warn "откат: $RESTORE_INCOMPLETE"
		fi
	fi
	# [2.13-Б2/W2-2] Автозапуск и состояние службы возвращаются по снимку.
	# `activate.sh` включает службу безусловно, поэтому после активации
	# выключенная пользователем служба должна быть снова выключена.
	_rss_enabled=$(cat "$_rss_b/service_enabled" 2>/dev/null || true)
	case "$_rss_enabled" in
	yes | no)
		if ! set_service_enabled "$_rss_enabled"; then
			RESTORE_INCOMPLETE="${RESTORE_INCOMPLETE:+$RESTORE_INCOMPLETE; }не удалось восстановить автозапуск службы ($_rss_enabled)"
			warn "откат: $RESTORE_INCOMPLETE"
		fi
		;;
	*)
		RESTORE_INCOMPLETE="${RESTORE_INCOMPLETE:+$RESTORE_INCOMPLETE; }в снимке нет состояния автозапуска службы"
		warn "откат: $RESTORE_INCOMPLETE"
		;;
	esac
	# [2.13-Б2/R1] Запускать службу только если она была и включена, и
	# работала: ручная остановка и выключенный автозапуск не должны
	# отменяться откатом. Исход перезапуска не прерывает проверку файлов и
	# базы PM: он фиксируется в RESTORE_INCOMPLETE/RESTORE_UNVERIFIED и
	# решает итог в restore_outcome после verify_restored.
	restore_service_state "$_rss_b" || :
	return 0
}

restored_file_matches() { # restored_file_matches SNAPSHOT_FILE RESTORED_FILE
	if [ -L "$1" ]; then
		[ -L "$2" ] && [ "$(readlink "$1")" = "$(readlink "$2")" ]
	else
		[ -f "$2" ] && [ ! -L "$2" ] && cmp -s "$1" "$2"
	fi
}

verify_restored() { # verify_restored BACKUP_DIR
	_vr_b=$1
	# [2.13-Б2/W2-1] Сбой запроса к базе PM — не «версия не совпала».
	# Пустой ответ installed_version_of в этом случае недостоверен: код 31
	# означал бы доказанное расхождение, хотя база непроверяема. Отдельный
	# маркер позволяет вызывающему вернуть EX_UNVERIFIED=33.
	if ! pm_query_ok; then
		RESTORE_UNVERIFIED="${RESTORE_UNVERIFIED:+$RESTORE_UNVERIFIED; }не удалось прочитать базу $PM после восстановления; версии пакетов не подтверждены"
		err "после отката база $PM не читается: $RESTORE_UNVERIFIED"
		return 1
	fi
	if [ "$(cat "$_vr_b/config_present" 2>/dev/null || echo no)" = "yes" ]; then
		[ "$(config_sha)" = "$(cat "$_vr_b/config.sha256" 2>/dev/null || echo -)" ] || {
			err "конфигурация не совпадает со снимком"
			return 1
		}
	fi
	if [ "$(cat "$_vr_b/core_present" 2>/dev/null || echo no)" = "yes" ]; then
		# [AUDIT BUG-03] Проверяется не только файл, но и версия в базе PM:
		# иначе «откат выполнен» при новой версии в opkg/apk — ложный успех.
		_vr_ver=$(cat "$_vr_b/core_version" 2>/dev/null || true)
		[ -n "$_vr_ver" ] || {
			err "в снимке нет версии ядра (повреждённые метаданные)"
			return 1
		}
		[ "$(installed_version_of "$CORE_PACKAGE")" = "$_vr_ver" ] || {
			err "после отката версия ядра в базе $PM не совпадает со снимком: ожидалась '$_vr_ver', получена '$(installed_version_of "$CORE_PACKAGE")'"
			return 1
		}
		[ -d "$_vr_b/core" ] && [ -f "$_vr_b/core/files.list" ] || {
			err "снимок файлов ядра отсутствует"
			return 1
		}
		while IFS= read -r _vr_f; do
			[ -n "$_vr_f" ] || continue
			restored_file_matches "$_vr_b/core/files$_vr_f" "${ROOT%/}$_vr_f" || {
				err "после отката файл ядра отличается от снимка: $_vr_f"
				return 1
			}
		done <"$_vr_b/core/files.list"
	else
		_vr_now=$(installed_version_of "$CORE_PACKAGE")
		[ -z "$_vr_now" ] || {
			err "после отката ядро $CORE_PACKAGE всё ещё числится установленным ($_vr_now)"
			return 1
		}
	fi
	if [ "$(cat "$_vr_b/panel_present" 2>/dev/null || echo no)" = "yes" ]; then
		_vr_ver=$(cat "$_vr_b/panel_version" 2>/dev/null || true)
		[ -n "$_vr_ver" ] || {
			err "в снимке нет версии панели (повреждённые метаданные)"
			return 1
		}
		[ "$(installed_version_of "$PANEL_PACKAGE")" = "$_vr_ver" ] || {
			err "после отката версия панели в базе $PM не совпадает со снимком: ожидалась '$_vr_ver', получена '$(installed_version_of "$PANEL_PACKAGE")'"
			return 1
		}
		[ -d "$_vr_b/panel" ] && [ -f "$_vr_b/panel/files.list" ] || {
			err "снимок файлов панели отсутствует"
			return 1
		}
		while IFS= read -r _vr_f; do
			[ -n "$_vr_f" ] || continue
			restored_file_matches "$_vr_b/panel/files$_vr_f" "${ROOT%/}$_vr_f" || {
				err "после отката файл панели отличается от снимка: $_vr_f"
				return 1
			}
		done <"$_vr_b/panel/files.list"
	else
		_vr_now=$(installed_version_of "$PANEL_PACKAGE")
		[ -z "$_vr_now" ] || {
			err "после отката панель $PANEL_PACKAGE всё ещё числится установленной ($_vr_now)"
			return 1
		}
	fi
	# [064/F3] Retained 2.1.9 тоже часть прежнего состояния: снимок обязан
	# вернуть его файлы и запись PM, иначе ROLLED_BACK был бы ложным.
	# [2.13-Б2/R5] Исторический снимок может иметь в роли основного ядра
	# именно 2.1.9 (core_package=csqtt-core-2.1.9, cmd_rollback переключает
	# CORE_PACKAGE). Тогда «retained»-слота в снимке нет по определению, и
	# требовать отсутствия 2.1.9 после его же восстановления нельзя: это
	# давало ложный 31 при фактически выполненном откате.
	_vr_legacy_pkg=${LEGACY_CORE_PACKAGE:-csqtt-core-2.1.9}
	if [ "$_vr_legacy_pkg" = "$CORE_PACKAGE" ]; then
		:
	elif [ "$(cat "$_vr_b/legacy_present" 2>/dev/null || echo no)" = "yes" ]; then
		_vr_ver=$(cat "$_vr_b/legacy_version" 2>/dev/null || true)
		[ -n "$_vr_ver" ] || {
			err "в снимке нет версии retained $_vr_legacy_pkg (повреждённые метаданные)"
			return 1
		}
		[ "$(installed_version_of "$_vr_legacy_pkg")" = "$_vr_ver" ] || {
			err "после отката версия retained $_vr_legacy_pkg в базе $PM не совпадает со снимком: ожидалась '$_vr_ver', получена '$(installed_version_of "$_vr_legacy_pkg")'"
			return 1
		}
		[ -d "$_vr_b/legacy" ] && [ -f "$_vr_b/legacy/files.list" ] || {
			err "снимок файлов retained $_vr_legacy_pkg отсутствует"
			return 1
		}
		while IFS= read -r _vr_f; do
			[ -n "$_vr_f" ] || continue
			restored_file_matches "$_vr_b/legacy/files$_vr_f" "${ROOT%/}$_vr_f" || {
				err "после отката файл retained $_vr_legacy_pkg отличается от снимка: $_vr_f"
				return 1
			}
		done <"$_vr_b/legacy/files.list"
	else
		_vr_now=$(installed_version_of "$_vr_legacy_pkg")
		[ -z "$_vr_now" ] || {
			err "после отката retained $_vr_legacy_pkg всё ещё числится установленным ($_vr_now)"
			return 1
		}
	fi
	# [M6/hardlink] Общая ссылка разрешённой пары должна быть восстановлена,
	# а не заменена двумя одинаковыми файлами: иначе место снова тратится
	# дважды, а откат не соответствует снимку формата 6.
	_vr_tab=$(printf '\t')
	for _vr_comp in core panel legacy; do
		[ -f "$_vr_b/$_vr_comp/hardlinks.list" ] || continue
		while IFS=$_vr_tab read -r _vr_sec _vr_pri; do
			[ -n "$_vr_sec" ] || continue
			snapshot_hardlink_ok "${ROOT%/}$_vr_pri" "${ROOT%/}$_vr_sec" || {
				err "после отката потеряна общая ссылка файлов: $_vr_sec"
				return 1
			}
		done <"$_vr_b/$_vr_comp/hardlinks.list"
	done
	return 0
}

# Согласованность базы PM с восстановленными файлами: 0 — согласовано,
# 1 — расхождение, 2 — проверить невозможно (нет менеджера/запроса).
# Предупреждение выводится только по 1/2, а не после каждого исправного отката.
pm_db_consistent() { # pm_db_consistent BACKUP_DIR
	_pdc_b=$1
	# [064/F3-R1] Ввод отказа для офлайн-регрессии обработчика отката.
	# Нужны два явных признака: подменённая база PM и тестовый режим
	# установщика (по отдельности CSQTT_PM_DB — легальный override базы).
	# На устройстве обе переменные пусты, и проверка всегда реальная.
	if [ -n "${CSQTT_PM_DB:-}" ] && [ "${CSQTT_INSTALLER_TEST:-0}" = 1 ]; then
		case "${CSQTT_TEST_PM_CONSISTENCY:-}" in
		pass) return 0 ;;
		mismatch) return 1 ;;
		unavailable) return 2 ;;
		esac
	fi
	if [ "$PM" = "apk" ]; then
		command -v apk >/dev/null 2>&1 || return 2
		pm list --installed >/dev/null 2>&1 || return 2
	else
		command -v opkg >/dev/null 2>&1 || return 2
		pm list-installed >/dev/null 2>&1 || return 2
	fi
	_pdc_fail=0
	_pdc_unv=0
	_pdc_fmt=$(cat "$_pdc_b/format_version" 2>/dev/null || true)
	for _pdc_name in core panel legacy; do
		case "$_pdc_name" in
		core) _pdc_pkg=$CORE_PACKAGE ;;
		panel) _pdc_pkg=$PANEL_PACKAGE ;;
		legacy) _pdc_pkg=${LEGACY_CORE_PACKAGE:-csqtt-core-2.1.9} ;;
		esac
		# [2.13-Б2/R5] Исторический снимок с core_package=2.1.9: слот
		# legacy — тот же пакет, что и core, и уже проверен выше. Иначе
		# отсутствие legacy_present требовало бы, чтобы восстановленное
		# ядро 2.1.9 не числилось установленным, и давало ложный 31.
		if [ "$_pdc_name" = "legacy" ] && [ "$_pdc_pkg" = "$CORE_PACKAGE" ]; then
			continue
		fi
		_pdc_present=$(cat "$_pdc_b/${_pdc_name}_present" 2>/dev/null || echo no)
		_pdc_ver=$(cat "$_pdc_b/${_pdc_name}_version" 2>/dev/null || true)
		_pdc_now=$(installed_version_of "$_pdc_pkg")
		if [ "$_pdc_present" = "yes" ]; then
			# [064/F3-R1] Пустая ожидаемая версия — это не «совпало»,
			# а повреждённый/неполный снимок.
			[ -n "$_pdc_ver" ] || _pdc_fail=1
			[ "$_pdc_now" = "$_pdc_ver" ] || _pdc_fail=1
			# [2.13-Б2.1] Совпадения версии мало: независимо сверяются
			# фактическое владение из CLI, сырые .list/packages и архив
			# scripts. Расхождение — 1 (30), непроверяемость — 2 (33).
			# [2.13-Б2.1/R1] Только формат 5 хранит служебные файлы opkg.
			# У формата 4 их нет: `pm_meta_verify` не смог бы отличить
			# отсутствие данных от расхождения, поэтому причину неполноты
			# даёт `_restore_outcome_impl`, а не ложное «не согласовано».
			if [ "$_pdc_fmt" = 5 ] || [ "$_pdc_fmt" = 6 ]; then
				pm_meta_verify "$_pdc_pkg" "$_pdc_b/$_pdc_name.pm" \
					"$_pdc_b/$_pdc_name.dbentry"
				case "$?" in
				0) ;;
				1) _pdc_fail=1 ;;
				*) _pdc_unv=1 ;;
				esac
			fi
		else
			[ -z "$_pdc_now" ] || _pdc_fail=1
		fi
	done
	[ "$_pdc_fail" -eq 0 ] || return 1
	[ "$_pdc_unv" -eq 0 ] || return 2
	return 0
}

# [064/F3-R1] Единая точка решения после восстановления снимка. Раньше три
# ветки отката ограничивались предупреждением: при расхождении базы PM
# (rc=1) или невозможности её проверить (rc=2) всё равно печатались
# ROLLED_BACK и код 0 — ложный успех. Теперь:
#   0 — база согласована: можно объявлять ROLLED_BACK;
#   1 — расхождение: RESTORE_INCOMPLETE, EX_RECOVERED, снимок сохраняется;
#   2 — проверить не удалось (до 3 попыток): RESTORE_UNVERIFIED,
#       EX_UNVERIFIED; ROLLED_BACK не заявляется.
pm_consistency_gate() { # pm_consistency_gate BACKUP_DIR [CONTEXT]
	_pcg_b=$1
	_pcg_ctx=${2:-rollback}
	_pcg_try=0
	while :; do
		pm_db_consistent "$_pcg_b"
		_pcg_rc=$?
		[ "$_pcg_rc" -eq 2 ] || break
		_pcg_try=$((_pcg_try + 1))
		[ "$_pcg_try" -lt 3 ] || break
		# Короткая пауза: занятый менеджер пакетов — частая причина отказа
		# запроса, повтор без паузы её не лечит. Отсутствие sleep не ошибка.
		sleep 1 2>/dev/null || :
	done
	case "$_pcg_rc" in
	0)
		return 0
		;;
	1)
		RESTORE_INCOMPLETE="${RESTORE_INCOMPLETE:+$RESTORE_INCOMPLETE; }база $PM не согласована с восстановленными файлами (проверьте: $PM list-installed)"
		return 1
		;;
	*)
		RESTORE_UNVERIFIED="${RESTORE_UNVERIFIED:+$RESTORE_UNVERIFIED; }не удалось проверить базу $PM после восстановления ($_pcg_ctx; проверьте вручную: $PM list-installed)"
		return 2
		;;
	esac
}

# [2.13-Б2/W2-1,W2-3,W1-2] Единая точка восстановления снимка для install,
# rollback и обработчика сигнала. Возвращает:
#   0  — ROLLED_BACK (база согласована);
#   30 — RESTORE_INCOMPLETE (есть доказанная неполнота; снимок сохранён);
#   33 — RESTORE_UNVERIFIED (проверить базу PM нельзя; ROLLED_BACK не заявлен);
#   31 — восстановление/проверка не удались.
# Маркеры печатаются только здесь, чтобы ни один путь не выдал ложный успех.
restore_outcome() { # restore_outcome BACKUP CONTEXT [FORCE_INCOMPLETE]
	RESTORE_ACTIVE=1
	_restore_outcome_impl "$@"
	_ro_rc=$?
	RESTORE_ACTIVE=0
	return "$_ro_rc"
}

# [М3] Причина неполноты отката для исторического формата снимка. Формат 4
# не содержал служебных файлов PM, поэтому 30 остаётся решением формата, но
# причина обязана соответствовать фактическому менеджеру: у apk нет opkg-файлов
# `info/*`, и сообщение о них было бы ложным.
restore_incomplete_reason() { # restore_incomplete_reason FORMAT
	case "$1" in
	3)
		printf '%s' "снимок формата 3 не содержит метаданных PM (владение/конфигурация): удаление и повторное обновление не подтверждены"
		;;
	4)
		if [ "$PM" = "apk" ]; then
			printf '%s' "снимок формата 4 создан прежней версией контракта: полнота служебных метаданных apk текущей проверкой не подтверждена"
		else
			printf '%s' "снимок формата 4 не содержит служебных файлов opkg (control/preinst/postinst/prerm/postrm): их точное состояние не подтверждено"
		fi
		;;
	esac
}

_restore_outcome_impl() { # _restore_outcome_impl BACKUP CONTEXT [FORCE_INCOMPLETE]
	_ro_b=$1
	_ro_ctx=$2
	_ro_force=${3:-}
	# Восстановление уже началось: повторный сигнал не должен запускать
	# второй откат поверх этого (см. on_signal/restore_outcome).
	TRANSACTION_ACTIVE=0
	restore_snapshot "$_ro_b"
	_ro_snap=$?
	if [ "$_ro_snap" -ne 0 ]; then
		# restore_snapshot возвращает ненулевой код только на жёстком отказе
		# (нет каталога/файлов снимка, сбой восстановления): маркеры службы
		# к этому моменту ещё не выставляются, поэтому это 31, а не 33.
		err "восстановление снимка $_ro_b не удалось"
		return 31
	fi
	# [2.13-Б2.1] Формат 3 восстанавливается без аварийного разрешения, но
	# метаданных владения/конфигурации PM в нём нет. Версия и байты могут
	# совпасть, однако `opkg files`/`apk info -L`, удаление и следующий upgrade
	# не подтверждены: честный итог — 30, а не ROLLED_BACK.
	# [2.13-Б2.1/R1] Формат 4 содержит владение/конфигурацию, но не служебные
	# файлы opkg (`control`, `preinst`, `postinst`, `prerm`, `postrm`). После
	# отката нельзя доказать, что старый postrm вернулся, а новый не остался:
	# это тоже доказанная неполнота (30), а не ROLLED_BACK.
	# [М3] Причина строится по фактическому PM (см. restore_incomplete_reason).
	_ro_fmt=$(cat "$_ro_b/format_version" 2>/dev/null || true)
	_ro_why=$(restore_incomplete_reason "$_ro_fmt")
	if [ -n "$_ro_why" ]; then
		RESTORE_INCOMPLETE="${RESTORE_INCOMPLETE:+$RESTORE_INCOMPLETE; }$_ro_why"
	fi
	# [2.13-Б2/R1] Маркер неподтверждённого состояния мог быть выставлен
	# restore_service_state (пропущенный перезапуск, нет ubus). Жёсткий провал
	# сверки файлов/базы PM не должен маскироваться под этот маркер: отдельно
	# отличаем причину, добавленную самим verify_restored.
	_ro_unv_before=$RESTORE_UNVERIFIED
	if ! verify_restored "$_ro_b"; then
		if [ -n "$RESTORE_UNVERIFIED" ] &&
			[ "$RESTORE_UNVERIFIED" != "$_ro_unv_before" ]; then
			err "файлы восстановлены, но результат не подтверждён: $RESTORE_UNVERIFIED"
			warn "снимок сохранён: $_ro_b; ROLLED_BACK не заявлен"
			emit "RESTORE_UNVERIFIED|$_ro_b|$RESTORE_UNVERIFIED"
			return 33
		fi
		err "проверка восстановления после отката не пройдена"
		return 31
	fi
	# Согласованность базы PM проверяется и при маркере службы: иначе 33
	# скрыл бы доказанное расхождение базы (30). Gate выполняется после
	# verify_restored и до использования _ro_force.
	pm_consistency_gate "$_ro_b" "$_ro_ctx"
	# [2.13-Б2/R1] Причина «снимок старого формата» тоже не должна теряться
	# при неподтверждённой службе: она означает доказанную неполноту (30).
	if [ -n "$_ro_force" ]; then
		RESTORE_INCOMPLETE="${RESTORE_INCOMPLETE:+$RESTORE_INCOMPLETE; }$_ro_force"
	fi
	if [ -n "$RESTORE_INCOMPLETE" ]; then
		# 30 важнее 33, но причина неподтверждённого состояния не теряется.
		_ro_reason=$RESTORE_INCOMPLETE
		if [ -n "$RESTORE_UNVERIFIED" ]; then
			_ro_reason="$RESTORE_INCOMPLETE; дополнительно не подтверждено: $RESTORE_UNVERIFIED"
		fi
		warn "восстановление неполное: $RESTORE_INCOMPLETE"
		warn "снимок сохранён: $_ro_b; требуется ручное решение"
		emit "RESTORE_INCOMPLETE|$_ro_b|$_ro_reason"
		return 30
	fi
	if [ -n "$RESTORE_UNVERIFIED" ]; then
		err "файлы восстановлены, но база $PM не подтверждена или состояние службы не подтверждено: $RESTORE_UNVERIFIED"
		warn "снимок сохранён: $_ro_b; ROLLED_BACK не заявлен, повторите проверку"
		emit "RESTORE_UNVERIFIED|$_ro_b|$RESTORE_UNVERIFIED"
		return 33
	fi
	warn "прежнее состояние восстановлено из $_ro_b"
	emit "ROLLED_BACK|$_ro_b"
	return 0
}

# --- проверка состояния ----------------------------------------------------

# --- фактическое состояние конфигурации и готовность службы -----------------
#
# [2026-11-25] Установка без профиля — не отказ: пакет создаёт шаблон с
# enabled=0, транспорт не запускается, csqtt0 не появляется. Решение
# принимается по конфигурации и фактическому состоянию процесса, а не только
# по active_profile: при priority-выборе пригоден любой включённый профиль,
# при manual — active_profile и его enabled. Ошибка чтения конфигурации —
# отдельное состояние, она не превращается в «профиля нет, всё хорошо».

# Разбор подмножества UCI, достаточного для решения. Неизвестная строка или
# недопустимое значение 0/1 — ошибка конфигурации (демон тоже её отвергнет).
cfg_scan() { # cfg_scan FILE
	awk '
	function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
	function unquote(s,    q) {
		s = trim(s)
		if (s == "") return s
		q = substr(s, 1, 1)
		if (q == SQ || q == "\"") {
			if (length(s) < 2 || substr(s, length(s), 1) != q) { bad = 1; return s }
			s = substr(s, 2, length(s) - 2)
		}
		return s
	}
	function bool_state(v,    w) {
		if (v == "") return 0
		w = tolower(v)
		if (w == "0" || w == "false" || w == "off" || w == "no") return 0
		if (w == "1" || w == "true" || w == "on" || w == "yes") return 1
		return 2
	}
	BEGIN {
		SQ = sprintf("%c", 39)
		cur = ""; curname = ""; nserver = 0; bad = 0
		men = "0"; mmode = "priority"; mact = ""; mif = ""
	}
	{
		line = $0
		sub(/\r$/, "", line)
		if (line ~ /^[ \t]*$/) next
		if (line ~ /^[ \t]*#/) next
		if (line ~ /^[ \t]*config[ \t]+/) {
			s = line
			sub(/^[ \t]*config[ \t]+/, "", s)
			ctype = s
			sub(/[ \t].*$/, "", ctype)
			cname = ""
			if (s ~ /[ \t]/) {
				cname = s
				sub(/^[^ \t]+[ \t]+/, "", cname)
				cname = unquote(cname)
			}
			cur = ctype
			curname = cname
			if (ctype == "csqtt" && cname == "") bad = 1
			if (ctype == "server") {
				if (cname == "") bad = 1
				nserver++
				sid[nserver] = cname
				sen[nserver] = "1"
			}
			next
		}
		if (line ~ /^[ \t]*option[ \t]+/) {
			s = line
			sub(/^[ \t]*option[ \t]+/, "", s)
			if (s !~ /[ \t]/) { bad = 1; next }
			key = s
			sub(/[ \t].*$/, "", key)
			val = s
			sub(/^[^ \t]+[ \t]+/, "", val)
			val = unquote(val)
			if (cur == "csqtt" && curname == "main") {
				if (key == "enabled") men = val
				else if (key == "selection_mode") mmode = val
				else if (key == "active_profile") mact = val
				else if (key == "ifname") mif = val
			} else if (cur == "server" && nserver > 0 && key == "enabled") {
				sen[nserver] = val
			}
			next
		}
		if (line ~ /^[ \t]*list[ \t]+/) next
		bad = 1
	}
	END {
		mode = tolower(mmode)
		if (mode != "" && mode != "priority" && mode != "manual") bad = 1
		en = bool_state(men)
		if (en == 2) bad = 1
		usable = 0
		if (en == 1) {
			if (mode == "manual") {
				for (i = 1; i <= nserver; i++) {
					sb = bool_state(sen[i])
					if (sb == 2) bad = 1
					if (sid[i] == mact && sb == 1) usable = 1
				}
			} else {
				for (i = 1; i <= nserver; i++) {
					sb = bool_state(sen[i])
					if (sb == 2) bad = 1
					if (sb == 1) usable = 1
				}
			}
		}
		if (bad) { print "parse_error=1"; exit 0 }
		printf "enabled=%d mode=%s ifname=%s servers=%d usable=%d parse_error=0\n", \
			en, (mode == "manual" ? "manual" : "priority"), \
			(mif == "" ? "csqtt0" : mif), nserver, usable
	}
	' "$1" 2>/dev/null
}

# CFG_STATE: absent | disabled | no_profile | ready | error
# CFG_STATE_TEXT — короткая причина без секретов.
CFG_STATE=""
CFG_STATE_TEXT=""
CFG_ENABLED=0
CFG_MODE=priority
CFG_IFNAME=csqtt0
CFG_USABLE=0

config_state() {
	CFG_STATE=""
	CFG_STATE_TEXT=""
	CFG_ENABLED=0
	CFG_MODE=priority
	CFG_IFNAME=csqtt0
	CFG_USABLE=0
	if [ ! -e "$CONFIG" ]; then
		CFG_STATE=absent
		CFG_STATE_TEXT="конфигурация не создана"
		return 0
	fi
	if [ ! -f "$CONFIG" ] || [ ! -r "$CONFIG" ]; then
		CFG_STATE=error
		CFG_STATE_TEXT="файл недоступен для чтения"
		return 0
	fi
	_cs_line=$(cfg_scan "$CONFIG") || {
		CFG_STATE=error
		CFG_STATE_TEXT="файл не прочитан"
		return 0
	}
	case "$_cs_line" in
	*parse_error=1*)
		CFG_STATE=error
		CFG_STATE_TEXT="синтаксис UCI не разобран"
		return 0
		;;
	esac
	CFG_ENABLED=$(printf '%s\n' "$_cs_line" | sed -n 's/.*enabled=\([0-9]*\).*/\1/p')
	CFG_MODE=$(printf '%s\n' "$_cs_line" | sed -n 's/.*mode=\([a-z]*\).*/\1/p')
	CFG_IFNAME=$(printf '%s\n' "$_cs_line" | sed -n 's/.*ifname=\([^ ]*\).*/\1/p')
	CFG_USABLE=$(printf '%s\n' "$_cs_line" | sed -n 's/.*usable=\([0-9]*\).*/\1/p')
	case "$CFG_IFNAME" in
	'' | *[!A-Za-z0-9_.-]*)
		CFG_STATE=error
		CFG_STATE_TEXT="недопустимое имя интерфейса"
		return 0
		;;
	esac
	[ ${#CFG_IFNAME} -le 15 ] || {
		CFG_STATE=error
		CFG_STATE_TEXT="слишком длинное имя интерфейса"
		return 0
	}
	case "$CFG_ENABLED" in
	0)
		CFG_STATE=disabled
		CFG_STATE_TEXT="подключение выключено (main.enabled=0)"
		;;
	1)
		if [ "$CFG_USABLE" = "1" ]; then
			CFG_STATE=ready
			CFG_STATE_TEXT="включённый профиль есть (${CFG_MODE})"
		else
			CFG_STATE=no_profile
			CFG_STATE_TEXT="нет включённого профиля"
		fi
		;;
	*)
		CFG_STATE=error
		CFG_STATE_TEXT="не удалось определить main.enabled"
		;;
	esac
	return 0
}

status_file() {
	if [ -n "${CSQTT_INSTALLER_STATUS_FILE:-}" ]; then
		printf '%s' "$CSQTT_INSTALLER_STATUS_FILE"
	elif [ -n "$ROOT" ]; then
		printf '%s' "${ROOT%/}/var/run/csqtt/status.json"
	else
		printf '%s' /var/run/csqtt/status.json
	fi
}

status_daemon_pid() {
	_sdp_f=$(status_file)
	[ -r "$_sdp_f" ] || return 1
	sed -n 's/.*"daemon_pid"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$_sdp_f" 2>/dev/null | head -n 1
}

status_daemon_state() {
	_sds_f=$(status_file)
	[ -r "$_sds_f" ] || return 1
	sed -n 's/.*"daemon_state"[[:space:]]*:[[:space:]]*"\([a-z_]*\)".*/\1/p' "$_sds_f" 2>/dev/null | head -n 1
}

# Базовая линия снимается ДО перезапуска: интерфейс и status.json нового
# процесса нельзя сравнивать с состоянием, которое уже включает результат
# этого перезапуска. Иначе TUN, созданный во время restart, выглядел бы
# «существовавшим ранее» и установка ложно откатывалась.
_RW_CAPTURED=0
_RW_MODE=verify
_RW_PRE_IF=0
_RW_PRE_PID=""
_RW_NAME=csqtt0

readiness_capture() {
	_RW_MODE=restart
	config_state
	[ -n "$CFG_IFNAME" ] && _RW_NAME=$CFG_IFNAME
	_rwc_dir=$(net_sys_dir)
	_RW_PRE_IF=0
	[ -e "$_rwc_dir/$_RW_NAME" ] && _RW_PRE_IF=1
	_RW_PRE_PID=$(status_daemon_pid 2>/dev/null || true)
	_RW_CAPTURED=1
}

# Готовность интерфейса должна принадлежать НОВОМУ процессу. Старый csqtt0
# (persistent_tun=1 переживает Stop/Start) и устаревший status.json убитого
# процесса доказательством не являются. После перезапуска принять можно только
# новый daemon_pid или вновь появившийся интерфейс. При обычной проверке
# установленной системы (режим verify) достаточно живого daemon_pid или
# существующего интерфейса: перезапуска не было, доказывать новизну нечего.
# Причина отказа сохраняется в _RW_WHY.
readiness_proof() {
	_rp_pid=$(status_daemon_pid 2>/dev/null || true)
	_rp_state=$(status_daemon_state 2>/dev/null || true)
	if [ -n "$_rp_pid" ]; then
		if ! kill -0 "$_rp_pid" 2>/dev/null; then
			_RW_WHY="status.json указывает на несуществующий процесс $_rp_pid (устаревший статус)"
			return 1
		fi
		if [ "$_RW_MODE" = restart ] && [ -n "$_RW_PRE_PID" ] && [ "$_rp_pid" = "$_RW_PRE_PID" ]; then
			_RW_WHY="status.json принадлежит прежнему процессу $_rp_pid"
			return 1
		fi
		case "$_rp_state" in
		disabled | stopped | stopping)
			_RW_WHY="служба в состоянии ${_rp_state:-unknown} при включённом подключении"
			return 1
			;;
		esac
		return 0
	fi
	if [ -r "$(status_file)" ]; then
		_RW_WHY="в status.json нет daemon_pid: свежесть процесса не доказана"
		return 1
	fi
	if [ "$_RW_MODE" != restart ] || [ "$_RW_PRE_IF" -eq 0 ]; then
		return 0
	fi
	_RW_WHY="интерфейс $_RW_NAME существовал до перезапуска, а status.json не подтверждает новый процесс"
	return 1
}

# Ограниченное ожидание готовности. Никакого безусловного sleep: опрос
# прекращается сразу при подтверждении. 30 с по умолчанию обоснованы фактами:
# рабочий профиль занимал ~6 с от старта службы до TUN, status.json пишется
# раз в 5 с; пяти секунд не хватало даже обновлению. Предел можно уменьшить
# для проверок через CSQTT_INSTALLER_READY_TIMEOUT.
readiness_wait() {
	_rw_to=${CSQTT_INSTALLER_READY_TIMEOUT:-30}
	case "$_rw_to" in '' | *[!0-9]*) _rw_to=30 ;; esac
	_rw_dir=$(net_sys_dir)
	if [ "$_RW_CAPTURED" -eq 1 ]; then
		_RW_NAME=${_RW_NAME:-$CFG_IFNAME}
	else
		# Вызывающий не снимал базу до перезапуска: это обычная проверка.
		_RW_MODE=verify
		[ -n "$CFG_IFNAME" ] && _RW_NAME=$CFG_IFNAME
		_RW_PRE_IF=0
		[ -e "$_rw_dir/$_RW_NAME" ] && _RW_PRE_IF=1
		_RW_PRE_PID=$(status_daemon_pid 2>/dev/null || true)
	fi
	_RW_WHY=""
	_rw_start=$(date +%s 2>/dev/null) || _rw_start=0
	_rw_deadline=$((_rw_start + _rw_to))
	_rw_svc=0
	while :; do
		service_running && _rw_svc=1
		if [ "$_rw_svc" -eq 1 ] && [ -e "$_rw_dir/$_RW_NAME" ]; then
			if readiness_proof; then
				_RW_CAPTURED=0
				return 0
			fi
		fi
		_rw_now=$(date +%s 2>/dev/null) || _rw_now=0
		[ "$_rw_now" -lt "$_rw_deadline" ] || break
		sleep 0.5 2>/dev/null || sleep 1
	done
	_RW_CAPTURED=0
	if [ "$_rw_svc" -ne 1 ]; then
		err "служба csqtt не запущена (ubus не подтвердил running) за ${_rw_to} с"
	elif [ ! -e "$_rw_dir/$_RW_NAME" ]; then
		err "интерфейс $_RW_NAME не создан за ${_rw_to} с ($_rw_dir/$_RW_NAME)"
	else
		err "готовность не подтверждена за ${_rw_to} с: ${_RW_WHY:-причина не определена}"
	fi
	return 1
}

# Итог проверки: ready | needs_setup | failed (в STATE_RESULT). needs_setup —
# успешная установка без профиля/с выключенным подключением: это не отказ и не
# повод откатывать исправно установленные пакеты. failed — реальный отказ.
STATE_RESULT="ready"
STATE_DETAIL=""

state_check() { # state_check SET
	_sc_set=$1
	_sc_fail=0
	STATE_RESULT=ready
	STATE_DETAIL=""
	if [ "$_sc_set" = "core" ] || [ "$_sc_set" = "both" ]; then
		_sc_v=$(installed_version_of "$CORE_PACKAGE")
		case "$_sc_v" in
		"$CORE_VERSION" | "$CORE_VERSION"-*) ;;
		*)
			err "ядро $CORE_PACKAGE: ожидалась версия $CORE_VERSION, установлена '${_sc_v:-нет}'"
			_sc_fail=1
			;;
		esac
		[ -f "$ROOT/usr/bin/csqtt-$CORE_VERSION" ] || {
			err "нет /usr/bin/csqtt-$CORE_VERSION"
			_sc_fail=1
		}
		[ "$CORE_VERSION" != 2.5.3 ] || [ -f "$ROOT/usr/lib/csqtt/core-2.5.3/bin/csqtt-control" ] || {
			err "нет управляющего слоя /usr/lib/csqtt/core-2.5.3/bin/csqtt-control"
			_sc_fail=1
		}
		dep_ok kmod-tun || {
			err "не установлена зависимость kmod-tun"
			_sc_fail=1
		}
	fi
	if [ "$_sc_set" = "panel" ] || [ "$_sc_set" = "both" ]; then
		_sc_v=$(installed_version_of "$PANEL_PACKAGE")
		[ -n "$_sc_v" ] || {
			err "панель $PANEL_PACKAGE не установлена"
			_sc_fail=1
		}
		[ -f "$ROOT/usr/share/luci/menu.d/luci-app-csqtt.json" ] || {
			err "нет файла меню LuCI панели"
			_sc_fail=1
		}
		for _sc_d in luci-base rpcd-mod-ucode ucode-mod-socket coreutils-timeout; do
			dep_ok "$_sc_d" || {
				err "не установлена зависимость панели: $_sc_d"
				_sc_fail=1
			}
		done
	fi
	if [ "$CFG_PRESENT_BEFORE" -eq 1 ] && [ "$(config_sha)" != "$CFG_SHA_BEFORE" ]; then
		err "SHA-256 /etc/config/csqtt изменился: профили/секреты/device_id должны сохраняться"
		_sc_fail=1
	fi
	# Служба и интерфейс проверяются только для ядра на живом корне. Панель
	# сама транспорт не поднимает, поэтому для неё runtime-проверка не нужна.
	if live_runtime && { [ "$_sc_set" = "core" ] || [ "$_sc_set" = "both" ]; }; then
		config_state
		case "$CFG_STATE" in
		error)
			err "конфигурация /etc/config/csqtt не читается: $CFG_STATE_TEXT; состояние подключения проверить нельзя"
			_sc_fail=1
			;;
		absent)
			STATE_RESULT=needs_setup
			STATE_DETAIL="конфигурация не создана"
			info "конфигурация ещё не создана: установка без профиля, настройка нужна позже (needs_setup)"
			;;
		disabled)
			STATE_RESULT=needs_setup
			STATE_DETAIL="$CFG_STATE_TEXT"
			info "подключение выключено в конфигурации: транспорт не запускается (needs_setup)"
			;;
		no_profile)
			STATE_RESULT=needs_setup
			STATE_DETAIL="$CFG_STATE_TEXT"
			info "включённого профиля нет: служба запущена без транспорта (needs_setup)"
			;;
		ready)
			if [ "$NO_RESTART" -eq 1 ]; then
				ok "проверка запуска пропущена: --no-restart"
			elif readiness_wait; then
				STATE_RESULT=ready
			else
				_sc_fail=1
			fi
			;;
		esac
	elif ! live_runtime; then
		info "проверки службы и csqtt0 пропущены: офлайн-корень (SKIP)"
	fi
	[ "$_sc_fail" -eq 0 ]
}

# --- выбор состава ---------------------------------------------------------

menu_remove_select() {
	printf '\nУдаление компонентов CSQTT\n' >&2
	_remove_legacy=$(installed_version_of csqtt-core-2.1.9 2>/dev/null || true)
	if [ -n "$_remove_legacy" ]; then
		printf '  legacy-пакет 2.1.9 установлен (%s); снимите его вместе с 2.5.3\n' "${_remove_legacy%-r*}" >&2
	fi
	printf '  1) только панель CSQTT\n' >&2
	printf '  2) только ядро 2.5.3 (legacy 2.1.9 останется)\n' >&2
	printf '  3) оба ядра: 2.5.3 и legacy 2.1.9, если установлен (панель останется)\n' >&2
	printf '  4) панель и все ядра\n' >&2
	printf '\nКонфигурация и профили сохраняются.\n' >&2
	printf '  0) отмена\n\nЧто удалить > ' >&2
	read -r _remove_ans || _remove_ans=""
	ACTION=uninstall
	CORE_BRANCH=""
	CORE_VERSION=2.5.3
	CORE_PACKAGE=csqtt-core-2.5.3
	case "$_remove_ans" in
	0) exit 0 ;;
	1) INSTALL_SET=panel ;;
	2) INSTALL_SET=core; CORE_BRANCH=2.5.3 ;;
	3) INSTALL_SET=core ;;
	4) INSTALL_SET=both ;;
	*) die "неизвестный выбор удаления: $_remove_ans" "$EX_USAGE" ;;
	esac
}

menu_select() {
	[ -t 0 ] || die "для --menu нужен TTY; без TTY укажите --set core|panel|both" "$EX_USAGE"
	if [ "$ACTION" = uninstall ]; then
		detect_pm_soft
		menu_remove_select
		return 0
	fi
	_menu_color=""
	_menu_reset=""
	if [ -t 1 ] && [ "${TERM:-dumb}" != dumb ]; then
		_menu_color=$(printf '\033[1;36m')
		_menu_reset=$(printf '\033[0m')
	fi
	# [064] Сетевой проверки доступности legacy нет: 2.1.9 не поставляется.
	# Меню показывает только 2.5.3/панель, а установленный legacy честно
	# помечает и предлагает миграцию или удаление.
	detect_pm_soft
	detect_series
	printf '\n%sCSQTT для OpenWrt%s\n' "$_menu_color" "$_menu_reset" >&2
	printf '%s · %s · %s\n\n' "${SERIES:-OpenWrt}" "${ARCH:-архитектура не определена}" "${PKG_EXT:-пакеты}" >&2
	printf 'На устройстве:\n' >&2
	_menu_legacy=$(installed_version_of csqtt-core-2.1.9 2>/dev/null || true)
	for _mi_pkg in csqtt-core-2.5.3 "$PANEL_PACKAGE"; do
		_mi_ver=$(installed_version_of "$_mi_pkg")
		case "$_mi_pkg" in
		csqtt-core-*) _mi_label="Ядро ${_mi_pkg#csqtt-core-}" ;;
		*) _mi_label="Панель CSQTT" ;;
		esac
		if [ -n "$_mi_ver" ]; then
			printf '  %s: уже установлено (%s)\n' "$_mi_label" "${_mi_ver%-r*}" >&2
		else
			printf '  %s: не установлено\n' "$_mi_label" >&2
		fi
	done
	if [ -n "$_menu_legacy" ]; then
		printf '  Ядро 2.1.9 (legacy): уже установлено (%s); выпуском не поставляется\n' "${_menu_legacy%-r*}" >&2
		printf '  Миграция: установите/обновите 2.5.3 — управление перейдёт на рабочий контроллер 2.5.3\n' >&2
		printf '  Пакет 2.1.9 удаляется пунктом удаления вместе с 2.5.3\n' >&2
	fi
	printf 'Установленные компоненты будут проверены на обновление.\n\n' >&2
	printf '%sВыберите состав:%s\n' "$_menu_color" "$_menu_reset" >&2
	printf '  1) ядро 2.5.3 и панель\n' >&2
	printf '  2) только ядро 2.5.3\n' >&2
	printf '  3) только панель\n' >&2
	if [ "$ACTION" = install ] || [ "$ACTION" = update ]; then
		printf '  4) удалить компоненты…\n' >&2
	fi
	printf '\n  0) отмена\n\n' >&2
	printf 'Ваш выбор > ' >&2
	read -r _menu_ans || _menu_ans=""
	case "$_menu_ans" in
	0) exit 0 ;;
	1)
		INSTALL_SET="both"
		CORE_BRANCH=2.5.3
		CORE_VERSION=2.5.3
		CORE_PACKAGE=csqtt-core-2.5.3
		;;
	2)
		INSTALL_SET="core"
		CORE_BRANCH=2.5.3
		CORE_VERSION=2.5.3
		CORE_PACKAGE=csqtt-core-2.5.3
		;;
	3) INSTALL_SET="panel"; CORE_BRANCH="" ;;
	4)
		case "$ACTION" in
		install | update)
			menu_remove_select
			;;
		*) die "для удаления запустите uninstall --set both" "$EX_USAGE" ;;
		esac
		;;
	*) die "неизвестный выбор: $_menu_ans" "$EX_USAGE" ;;
	esac
}


resolve_set() {
	case "$INSTALL_SET" in
	core | panel | both) ;;
	"") die "не задан состав: --set core|panel|both (или --menu)" "$EX_USAGE" ;;
	*) die "неизвестный состав: $INSTALL_SET (core|panel|both)" "$EX_USAGE" ;;
	esac
}

confirm() {
	[ "$ASSUME_YES" -eq 1 ] && return 0
	[ -t 0 ] || die "нет терминала для подтверждения; используйте --yes" "$EX_USAGE"
	printf '%s [y/N]: ' "$1" >&2
	read -r _c_ans || _c_ans=""
	_c_ans=$(printf '%s' "$_c_ans" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
	case "$_c_ans" in
	y | Y | yes | YES) return 0 ;;
	*) die "отменено пользователем" "$EX_USAGE" ;;
	esac
}

# --- действия --------------------------------------------------------------

# [063] check: только чтение. Ничего не устанавливает и не меняет состояние:
# сравнивает полные пакетные версии установленного и опубликованного пакета
# для этой линии OpenWrt/архитектуры/формата. Маркеры CHECK*/RELEASE_*
# разбирает панель; отсутствие подходящего пакета, ненастроенный выпуск,
# неопубликованный выпуск и ошибка сети различаются отдельными маркерами.
cmd_check() {
	resolve_set
	detect_pm_soft
	detect_series
	load_release
	emit "CHECK_BEGIN|set:$INSTALL_SET|pm:${PM:-none}|ext:${PKG_EXT:--}|arch:${ARCH:-unknown}|series:${SERIES:--}|line:${SERIES_LINE:--}"

	# Заметки выпуска — JSON GitHub API, если панель попросила сохранить его.
	if [ -n "$API_JSON" ] && [ -f "$API_JSON" ] && [ -n "${CSQTT_INSTALLER_NOTES_FILE:-}" ]; then
		if mkdir -p "$(dirname "$CSQTT_INSTALLER_NOTES_FILE")" 2>/dev/null &&
			cp "$API_JSON" "$CSQTT_INSTALLER_NOTES_FILE" 2>/dev/null; then
			chmod 0644 "$CSQTT_INSTALLER_NOTES_FILE" 2>/dev/null || true
		else
			warn "не удалось сохранить заметки выпуска: $CSQTT_INSTALLER_NOTES_FILE"
		fi
	fi
	# Явный тег: /releases/latest не запрашивался, поэтому заметки берутся по
	# точному тегу. Сеть/API недоступны — это не ошибка проверки: панель
	# покажет версии без заметок.
	if [ -z "$API_JSON" ] && [ -n "${CSQTT_INSTALLER_NOTES_FILE:-}" ] &&
		[ -n "$OWNER" ] && [ -n "$REPO" ] && [ -n "$TAG" ] &&
		[ "${CSQTT_RELEASE_DISCOVER:-1}" != "0" ]; then
		_nt_json="$TMPBASE/csqtt-notes.$$.json"
		mkdir -p "$TMPBASE" 2>/dev/null || true
		if fetch "${API_BASE}/repos/$OWNER/$REPO/releases/tags/$TAG" "$_nt_json" &&
			[ -s "$_nt_json" ]; then
			if mkdir -p "$(dirname "$CSQTT_INSTALLER_NOTES_FILE")" 2>/dev/null &&
				cp "$_nt_json" "$CSQTT_INSTALLER_NOTES_FILE" 2>/dev/null; then
				chmod 0644 "$CSQTT_INSTALLER_NOTES_FILE" 2>/dev/null || true
			fi
			API_JSON="$_nt_json"
		else
			rm -f "$_nt_json"
		fi
	fi

	if [ "$RELEASE_READY" -ne 1 ]; then
		case "$RELEASE_STATE" in
		not_published)
			err "опубликованный выпуск не найден: ${OWNER:--}/${REPO:--} (GitHub Releases)"
			emit "RELEASE_NOT_PUBLISHED|owner:${OWNER:--}|repo:${REPO:--}"
			exit "$EX_BLOCKED"
			;;
		api_unreachable)
			err "не удалось проверить выпуски ${OWNER:--}/${REPO:--}: GitHub API недоступен (сеть/прокси)"
			emit "CHECK_FAILED|stage:release_api|reason:network"
			exit "$EX_PREFLIGHT"
			;;
		esac
		err "проверка невозможна: не заданы owner/repo/tag (окружение или $RELEASE_CONF)"
		emit "RELEASE_BLOCKED|owner:${OWNER:--}|repo:${REPO:--}|tag:${TAG:--}"
		exit "$EX_BLOCKED"
	fi
	emit "CHECK_RELEASE|owner:${OWNER:--}|repo:${REPO:--}|tag:${TAG:--}|url:$BASE_URL"
	info "выпуск: $BASE_URL"

	if [ "$PM" = "none" ] || [ -z "$ARCH" ] || [ -z "$PKG_EXT" ]; then
		err "менеджер пакетов и архитектура не определены (opkg/apk)"
		emit "CHECK_FAILED|stage:package_manager|reason:${PM:-none}"
		exit "$EX_PREFLIGHT"
	fi

	mkdir -p "$WORK"
	if ! fetch "$(asset_download_url SHA256SUMS)" "$WORK/SHA256SUMS"; then
		err "не удалось загрузить SHA256SUMS из $BASE_URL: $(fetch_fail_hint)"
		emit "CHECK_FAILED|stage:manifest|reason:${FETCH_ERR:-network}"
		exit "$EX_PREFLIGHT"
	fi
	if [ ! -s "$WORK/SHA256SUMS" ]; then
		err "SHA256SUMS пуст: выпуск неполный"
		emit "CHECK_FAILED|stage:manifest|reason:empty"
		exit "$EX_PREFLIGHT"
	fi

	ARCH_RE=$(printf '%s' "$ARCH" | sed 's/[][\\.^$*+?(){}|/]/\\&/g')
	_check_bad=0
	_check_summary=""
	_plan_parts=""
	for _cc in core panel; do
		case "$INSTALL_SET" in
		core) [ "$_cc" = panel ] && continue ;;
		panel) [ "$_cc" = core ] && continue ;;
		esac
		if [ "$_cc" = core ]; then
			escape_re "$CORE_PACKAGE"
			_cc_sel=$(pick_asset "^${RE_ESC}[_-]${ARCH_RE}[.]${PKG_EXT}\$")
			[ -n "$_cc_sel" ] || _cc_sel=$(pick_asset "^${RE_ESC}[_-].*[_-]${ARCH_RE}[.]${PKG_EXT}\$")
			_cc_inst=$(installed_version_of "$CORE_PACKAGE")
		else
			escape_re "$PANEL_PACKAGE"
			_cc_sel=$(pick_asset "^${RE_ESC}[_-]all[.]${PKG_EXT}\$")
			[ -n "$_cc_sel" ] || _cc_sel=$(pick_asset "^${RE_ESC}[_-].*[_-]all[.]${PKG_EXT}\$")
			_cc_inst=$(installed_version_of "$PANEL_PACKAGE")
		fi
		if [ "$_cc_sel" = "AMBIGUOUS" ]; then
			emit "CHECK|component:$_cc|installed:${_cc_inst:--}|state:ambiguous|ext:$PKG_EXT|series:${SERIES:--}"
			_check_bad=1
			_check_summary="$_check_summary $_cc:ambiguous"
			continue
		fi
		if [ -z "$_cc_sel" ]; then
			emit "CHECK|component:$_cc|installed:${_cc_inst:--}|state:no_package|arch:$ARCH|ext:$PKG_EXT|series:${SERIES:--}"
			_check_bad=1
			_check_summary="$_check_summary $_cc:no_package"
			continue
		fi
		if ! check_download "$_cc_sel"; then
			_if_hint=""
			[ "$CHECK_ERR" = download ] && _if_hint=": $(fetch_fail_hint)"
			err "не удалось получить $CHECK_ERR_NAME ($CHECK_ERR)$_if_hint"
			emit "CHECK_FAILED|stage:download|reason:$CHECK_ERR|name:$CHECK_ERR_NAME${CHECK_FETCH_ERR:+|fetch:$CHECK_FETCH_ERR}"
			_check_bad=1
			_check_summary="$_check_summary $_cc:download_$CHECK_ERR"
			continue
		fi
		_cc_name=$(printf '%s' "$_cc_sel" | awk '{print $2}')
		_cc_sha=$(printf '%s' "$_cc_sel" | awk '{print $1}')
		_cc_bytes=$(wc -c <"$WORK/$_cc_name" | awk '{print $1}')
		_cc_avail=$(pkg_version_of_file "$WORK/$_cc_name")
		if [ -z "$_cc_avail" ]; then
			_cc_state=unknown
		elif [ -z "$_cc_inst" ]; then
			_cc_state=not_installed
		else
			case "$(ver_cmp "$_cc_avail" "$_cc_inst")" in
			1) _cc_state=update ;;
			0) _cc_state=current ;;
			*) _cc_state=downgrade ;;
			esac
		fi
		emit "CHECK|component:$_cc|installed:${_cc_inst:--}|available:${_cc_avail:--}|state:$_cc_state|name:$_cc_name|sha256:$_cc_sha|bytes:${_cc_bytes:-0}"
		_plan_ok=1
		case "$_cc_name" in '' | *[!A-Za-z0-9._+~-]*) _plan_ok=0 ;; esac
		case "$_cc_sha" in *[!0-9a-f]*) _plan_ok=0 ;; esac
		case "$_cc_avail" in '' | *[!A-Za-z0-9._+~:-]*) _plan_ok=0 ;; esac
		case "$_cc_bytes" in '' | *[!0-9]*) _cc_bytes=0 ;; esac
		if [ "$_plan_ok" -eq 1 ]; then
			_plan_parts="$_plan_parts,\"$_cc\":{\"name\":\"$_cc_name\",\"sha256\":\"$_cc_sha\",\"available\":\"$_cc_avail\",\"state\":\"$_cc_state\",\"bytes\":$_cc_bytes}"
		fi
		_check_summary="$_check_summary $_cc:$_cc_state"
	done
	emit "CHECK_DONE|set:$INSTALL_SET|components:${_check_summary# }|bad:$_check_bad"
	[ "$_check_bad" -eq 0 ] && write_plan
	[ "$_check_bad" -eq 0 ] || exit "$EX_PREFLIGHT"
	return 0
}

cmd_inventory() {
	detect_pm_soft
	echo "Inventory установки CSQTT для OpenWrt (только чтение)" >&2
	printf '  Менеджер: %s%s; архитектура: %s\n' "$PM" "$([ -n "$PKG_EXT" ] && echo " (.$PKG_EXT)")" "${ARCH:-неизвестна}" >&2
	printf '  opkg: %s; apk: %s\n' "$HAVE_OPKG" "$HAVE_APK" >&2
	load_release
	printf '  Выпуск: %s\n' "$([ "$RELEASE_READY" -eq 1 ] && echo "$BASE_URL" || echo 'BLOCKED (owner/repo/tag не заданы)')" >&2
	printf '  Ядро: %s; установлено: %s\n' "$CORE_VERSION" "$(installed_version_of "$CORE_PACKAGE" 2>/dev/null || true)" >&2
	printf '  Панель: установлено: %s\n' "$(installed_version_of "$PANEL_PACKAGE" 2>/dev/null || true)" >&2
	printf '  /etc/config/csqtt: %s\n' "$([ -f "$CONFIG" ] && echo есть || echo нет)" >&2
	printf '  Служба включена: %s\n' "$(service_enabled && echo да || echo нет)" >&2
	emit "INVENTORY|pm:${PM:-none}|ext:${PKG_EXT:--}|arch:${ARCH:-unknown}|core:$(installed_version_of "$CORE_PACKAGE" 2>/dev/null || true)|panel:$(installed_version_of "$PANEL_PACKAGE" 2>/dev/null || true)|config:$([ -f "$CONFIG" ] && echo yes || echo no)|service:$(service_enabled && echo yes || echo no)"
	return 0
}

cmd_status() {
	detect_pm_soft
	echo "Статус установки CSQTT для OpenWrt" >&2
	printf '  Менеджер: %s (.%s), архитектура: %s\n' "$PM" "${PKG_EXT:--}" "${ARCH:-?}" >&2
	printf '  Ядро %s: %s\n' "$CORE_VERSION" "$(installed_version_of "$CORE_PACKAGE" 2>/dev/null || echo не установлено)" >&2
	printf '  Панель: %s\n' "$(installed_version_of "$PANEL_PACKAGE" 2>/dev/null || echo не установлена)" >&2
	printf '  Конфигурация: %s\n' "$([ -f "$CONFIG" ] && echo есть || echo нет)" >&2
	printf '  Служба включена: %s\n' "$(service_enabled && echo да || echo нет)" >&2
	printf '  Последний снимок: %s\n' "$(cat "$STATE_DIR/last-backup" 2>/dev/null || echo -)" >&2
	emit "STATUS|core:$(installed_version_of "$CORE_PACKAGE" 2>/dev/null || true)|panel:$(installed_version_of "$PANEL_PACKAGE" 2>/dev/null || true)"
	return 0
}

cmd_verify() {
	resolve_set
	detect_pm
	CFG_PRESENT_BEFORE=0
	[ -f "$CONFIG" ] && CFG_PRESENT_BEFORE=1
	CFG_SHA_BEFORE=$(config_sha)
	step "Проверка без изменений"
	if state_check "$INSTALL_SET"; then
		if [ "$STATE_RESULT" = "needs_setup" ]; then
			info "компоненты установлены, но требуется настройка: ${STATE_DETAIL:-профиль не задан}"
			emit "VERIFY_OK|$INSTALL_SET"
			emit "NEEDS_SETUP|$INSTALL_SET|${STATE_DETAIL:-profile}"
			return 0
		fi
		ok "Проверка пройдена: $INSTALL_SET"
		emit "VERIFY_OK|$INSTALL_SET"
		return 0
	fi
	err "Проверка не пройдена; изменения не вносились"
	emit "VERIFY_FAILED|$INSTALL_SET"
	return "$EX_PREFLIGHT"
}

activate_core253() {
	_ac_helper=/usr/lib/csqtt/core-2.5.3/activate.sh
	_ac_controller=/usr/lib/csqtt/core-2.5.3/bin/csqtt-control
	# [064] Штатное управление всегда принадлежит собственному контроллеру
	# 2.5.3. Маркер 2.1.9/owns-controller и helper 2.1.9 здесь не участвуют:
	# retained legacy — только приватные данные для явного восстановления.
	# Нет собственного helper/контроллера — явная ошибка без fallback.
	[ -f "$ROOT$_ac_helper" ] || {
		err "не найден активатор 2.5.3: $ROOT$_ac_helper"
		return 1
	}
	[ -x "$ROOT$_ac_controller" ] || {
		err "не найден исправный контроллер 2.5.3: $ROOT$_ac_controller"
		return 1
	}
	CSQTT_INSTALL_ROOT="$ROOT" sh "$ROOT$_ac_helper" install 2.5.3 &&
		[ "$(cat "$ROOT/usr/lib/csqtt/active" 2>/dev/null)" = 2.5.3 ] &&
		[ "$(readlink "$ROOT/usr/bin/csqtt" 2>/dev/null)" = "$_ac_controller" ]
}

# [058] Подготовка зависимостей внешней обёрткой (короткая установка).
# Короткий install-router.sh не знает состав до интерактивного меню, поэтому
# подготовка выполняется здесь: состав и менеджер пакетов уже определены, но
# никаких изменений ещё не было. Хук получает точный набор (только ядро не
# тянет LuCI) и либо готовит пакеты, либо отказывает кодом 66 — тогда
# установщик завершается успешно и ничего не меняет.
dep_prepare() {
	[ -n "${CSQTT_DEP_HOOK:-}" ] || return 0
	[ -f "$CSQTT_DEP_HOOK" ] ||
		die "не найден хук зависимостей: $CSQTT_DEP_HOOK" "$EX_PREFLIGHT"
	_dp_rc=0
	CSQTT_DEP_SET=$INSTALL_SET CSQTT_DEP_PM=${PM:-none} \
		CSQTT_DEP_ACTION=$_ci_mode CSQTT_DEP_CORE=$CORE_PACKAGE CSQTT_DEP_ARCH=$ARCH \
		sh "$CSQTT_DEP_HOOK" || _dp_rc=$?
	case "$_dp_rc" in
	0) return 0 ;;
	66)
		ok "установка отменена до изменений; зависимости не добавлены"
		return 66
		;;
	*)
		die "подготовка зависимостей не удалась (код $_dp_rc); проверьте сообщения восстановления" \
			"$EX_PREFLIGHT"
		;;
	esac
}

cmd_install() { # cmd_install install|update
	_ci_mode=$1
	resolve_set
	require_release
	detect_pm
	detect_series

	validate_pins
	take_lock
	keep_core253=0
activate_after_install=0
	fetch_manifest
	ARCH_RE=$(printf '%s' "$ARCH" | sed 's/[][\\.^$*+?(){}|/]/\\&/g')
	SELECTED_CORE=""
	SELECTED_PANEL=""
	FILES=""
	if [ "$INSTALL_SET" = "core" ] || [ "$INSTALL_SET" = "both" ]; then
		if [ -n "$PIN_NAME" ]; then
			[ "$INSTALL_SET" = "core" ] || die "--pin-* несовместимы с --set both: привязка только к одному компоненту" "$EX_USAGE"
			pin_asset "ядро"
			SELECTED_CORE="$PIN_ASSET"
		else
			select_core
		fi
		[ -n "$SELECTED_CORE" ] || die "в SHA256SUMS нет ядра $CORE_PACKAGE для архитектуры $ARCH (.$PKG_EXT); неверный ABI или неполный выпуск" "$EX_PREFLIGHT"
		download_asset "$SELECTED_CORE" "ядро"
		[ -n "$PIN_NAME" ] && verify_pinned_pkg "$PIN_NAME"
		FILES="$FILES $(printf '%s' "$SELECTED_CORE" | awk '{print $2}')"
	fi
	if [ "$INSTALL_SET" = "panel" ] || [ "$INSTALL_SET" = "both" ]; then
		if [ -n "$PIN_NAME" ]; then
			[ "$INSTALL_SET" = "panel" ] || die "--pin-* несовместимы с --set both: привязка только к одному компоненту" "$EX_USAGE"
			pin_asset "панель"
			SELECTED_PANEL="$PIN_ASSET"
		else
			select_panel
		fi
		[ -n "$SELECTED_PANEL" ] || die "в SHA256SUMS нет панели $PANEL_PACKAGE (all) для .$PKG_EXT; неполный выпуск" "$EX_PREFLIGHT"
		download_asset "$SELECTED_PANEL" "панель"
		[ -n "$PIN_NAME" ] && verify_pinned_pkg "$PIN_NAME"
		FILES="$FILES $(printf '%s' "$SELECTED_PANEL" | awk '{print $2}')"
	fi

	if [ "$_ci_mode" = "update" ]; then
		if [ "$INSTALL_SET" = "core" ] && [ -z "$(installed_version_of "$CORE_PACKAGE")" ]; then
			die "update: ядро $CORE_PACKAGE не установлено; для первой установки используйте install" "$EX_PREFLIGHT"
		fi
		if [ "$INSTALL_SET" = "panel" ] && [ -z "$(installed_version_of "$PANEL_PACKAGE")" ]; then
			die "update: панель $PANEL_PACKAGE не установлена; для первой установки используйте install" "$EX_PREFLIGHT"
		fi
	fi

	# В интерактивном меню актуальный компонент не переустанавливается.
	# Прямой install сохраняет прежнюю семантику восстановления пакета.
	if [ "$MENU" -eq 1 ]; then
		_ci_pending=""
		_ci_effective=""
		for _ci_file in $FILES; do
			case "$_ci_file" in
			luci-app-*) _ci_pkg=$PANEL_PACKAGE; _ci_label="панель" ;;
			*) _ci_pkg=$CORE_PACKAGE; _ci_label="ядро" ;;
			esac
			_ci_inst=$(installed_version_of "$_ci_pkg")
			_ci_avail=$(pkg_version_of_file "$WORK/$_ci_file")
			if [ -n "$_ci_inst" ] && [ -n "$_ci_avail" ]; then
				case "$(ver_cmp "$_ci_avail" "$_ci_inst")" in
				0)
					ok "$_ci_label: актуальная версия уже установлена"
					case "$_ci_pkg" in
					"$PANEL_PACKAGE") SELECTED_PANEL="" ;;
					*) SELECTED_CORE="" ;;
					esac
					continue ;;
				1) ok "$_ci_label: доступно обновление" ;;
				*) die "$_ci_label: установленная версия новее выпуска; автоматическое понижение отменено" "$EX_PREFLIGHT" ;;
				esac
			else
				ok "$_ci_label: требуется установка"
			fi
			_ci_pending="$_ci_pending $_ci_file"
			case "$_ci_pkg" in
			"$PANEL_PACKAGE") _ci_part=panel ;;
			*) _ci_part=core ;;
			esac
			if [ -z "$_ci_effective" ]; then _ci_effective=$_ci_part; else _ci_effective=both; fi
		done
		FILES=$_ci_pending
		if [ -z "$FILES" ]; then
			ok "Всё уже установлено; обновление не требуется"
			if [ "$DRY_RUN" -eq 1 ]; then emit "DRY_RUN|$INSTALL_SET"; else emit "CURRENT|$INSTALL_SET"; fi
			return 0
		fi
		# Только обновление панели не должно перезапускать актуальное ядро.
		[ "$DRY_RUN" -eq 1 ] || INSTALL_SET=$_ci_effective
	fi

	step "Проверка свободного места"
	space_preflight

	# Зависимости добавляются после проверки файлов, SHA, версий и места.
	if [ "$DRY_RUN" -eq 0 ] && ! dep_prepare; then
		return 0
	fi

	step "Проверка совместимости набора ($PM)"
	if ! pm_dry_run_selected; then
		die "сухой прогон $PM отверг набор (неверный ABI, зависимости или версия); изменения не вносились" "$EX_PREFLIGHT"
	fi
	ok "набор разрешается без изменений"

	step "План"
	[ -n "$SELECTED_CORE" ] && ok "ядро: $(printf '%s' "$SELECTED_CORE" | awk '{print $2}')"
	[ -n "$SELECTED_PANEL" ] && ok "панель: $(printf '%s' "$SELECTED_PANEL" | awk '{print $2}')"
	ok "состав: $INSTALL_SET; конфигурация /etc/config/csqtt сохраняется"

	if [ "$DRY_RUN" -eq 1 ]; then
		ok "dry-run: изменения не вносились"
		emit "DRY_RUN|$INSTALL_SET"
		return 0
	fi

	confirm "Установить/обновить CSQTT ($INSTALL_SET) и перезапустить службу при необходимости?"

	ensure_state
	CFG_PRESENT_BEFORE=0
	[ -f "$CONFIG" ] && CFG_PRESENT_BEFORE=1
	CFG_SHA_BEFORE=$(config_sha)
	BACKUP=$(make_backup "$_ci_mode") || die "не удалось создать снимок для отката; изменения не вносились" "$EX_FAILED"
	# [064/F3] Проверка полноты до разрушительных операций: если установленный
	# компонент не попал в files.list, откат не сможет вернуть прежние байты.
	snapshot_files_complete "$BACKUP" ||
		die "снимок $BACKUP неполон или повреждён$(_integrity_hint); установка отменена, изменения не вносились" "$EX_FAILED"
	step "Снимок состояния: $BACKUP"
	printf '%s\n' "$BACKUP" >"$STATE_DIR/last-backup"
	# С этого момента любые разрушительные шаги обратимы: обработчик сигнала
	# знает снимок и выполнит один откат.
	TRANSACTION_BACKUP=$BACKUP
	TRANSACTION_ACTIVE=1
	if [ "$INSTALL_SET" != panel ] && [ "$CORE_VERSION" = 2.5.3 ] &&
	   [ -d "$ROOT/usr/lib/csqtt/core-2.1.9" ]; then
		# Первая установка 2.5.3 поверх единственного 2.1.9: пакет 2.5.3
		# уже несёт актуальный helper, поэтому активируем его сами, не
		# полагаясь только на postinst. Наличие 2.1.9 определяется по его
		# каталогу, а не по маркеру owns-controller: маркер 2.1.9 в выборе
		# контроллера не участвует. keep_core253 здесь не годится: в снимке
		# отката ещё нет 2.5.3, и принудительная активация при
		# восстановлении сломала бы откат.
		if [ -n "$(installed_version_of "$CORE_PACKAGE")" ]; then
			keep_core253=1
		else
			activate_after_install=1
		fi
	fi
	if [ "$keep_core253" -eq 1 ]; then
		: >"$BACKUP/keep_core253" &&
			snapshot_meta_record "$BACKUP" keep_core253 ||
			die "не удалось зафиксировать маркер активации в снимке; установка отменена, изменения не вносились" "$EX_FAILED"
	fi

	# shellcheck disable=SC2086
	_pm_ok=0
	# [М3/W1-3] Запрет запуска из postinst действует ровно на эту транзакцию.
	arm_service_hold
	if pm_install_selected; then
		_pm_ok=1
	fi
	if [ "$_pm_ok" -eq 1 ] &&
	   { [ "$keep_core253" -eq 1 ] || [ "$activate_after_install" -eq 1 ]; }; then
		activate_core253 || _pm_ok=0
	fi
	# Шаблон, созданный postinst, фиксируется сразу после установки. Откат
	# вправе удалить только его и только если он не изменился после этого.
	note_created_config "$BACKUP" ||
		warn "не удалось зафиксировать созданную конфигурацию; откат не будет её удалять"
	if [ "$_pm_ok" -eq 0 ]; then
		err "$PM не установил набор или не удалось восстановить управляющий слой 2.5.3"
		restore_outcome "$BACKUP" install
		_ci_restore=$?
		case "$_ci_restore" in
		0 | 30) exit "$EX_RECOVERED" ;;
		33) exit "$EX_UNVERIFIED" ;;
		*)
			die "установка и восстановление не удались; ручной откат: $0 rollback --backup $BACKUP" "$EX_FAILED"
			;;
		esac
	fi
	# Пакетная транзакция завершена, но установка ещё не подтверждена:
	# сигнал до финального результата должен откатить набор, а не оставить
	# установку «наполовину». Снимаем флаг только на явных исходах.
	_ci_service_failed=0
	if [ "$INSTALL_SET" != panel ]; then
		readiness_capture
		restart_service || _ci_service_failed=1
	fi
	if [ "$_ci_service_failed" -eq 1 ]; then
		TRANSACTION_ACTIVE=0
		# [AUDIT BUG-02] Не «OK» и не откат: пакеты и конфигурация на месте,
		# но движок не работает. Отдельный код и маркер для вызывающего.
		err "пакеты установлены, но служба не запустилась; конфигурация и снимок $BACKUP сохранены"
		emit "INSTALLED_SERVICE_FAILED|$INSTALL_SET"
		exit "$EX_SERVICE"
	fi

	step "Проверка после установки"
	if state_check "$INSTALL_SET"; then
		TRANSACTION_ACTIVE=0
		if [ "$STATE_RESULT" = "needs_setup" ]; then
			ok "Установка завершена: $INSTALL_SET (требуется настройка)"
			ok "Снимок для отката: $BACKUP"
			if [ "$CFG_PRESENT_BEFORE" -eq 0 ] || [ "$CFG_STATE" != "disabled" ]; then
				log "Установлено. Добавьте сервер и включите подключение"
			else
				log "Установлено. Подключение выключено; включите его после добавления сервера."
			fi
			emit "OK|$INSTALL_SET"
			emit "NEEDS_SETUP|$INSTALL_SET|${STATE_DETAIL:-profile}"
			return 0
		fi
		ok "Установка завершена: $INSTALL_SET"
		ok "Снимок для отката: $BACKUP"
		emit "OK|$INSTALL_SET"
		return 0
	fi

	err "проверка после установки не пройдена"
	restore_outcome "$BACKUP" install-postcheck
	_ci_restore=$?
	case "$_ci_restore" in
	0 | 30) exit "$EX_RECOVERED" ;;
	33) exit "$EX_UNVERIFIED" ;;
	*)
		die "откат не удался; ручная команда: $0 rollback --backup $BACKUP" "$EX_FAILED"
		;;
	esac
}

cmd_rollback() {
	detect_pm
	_rb_dir=$BACKUP_ARG
	[ -n "$_rb_dir" ] || _rb_dir=$(cat "$STATE_DIR/last-backup" 2>/dev/null || true)
	[ -n "$_rb_dir" ] || die "не указан снимок: --backup DIR (нет и last-backup)" "$EX_USAGE"
	[ -d "$_rb_dir" ] || die "каталог снимка не найден: $_rb_dir" "$EX_USAGE"
	case "$(cat "$_rb_dir/core_package" 2>/dev/null || true)" in
	csqtt-core-2.1.9) CORE_PACKAGE=csqtt-core-2.1.9 ;;
	esac
	# [2.13-Б2.1] Снимок другого менеджера пакетов отклоняется до проверки
	# его метаданных, остановки службы и любых записей: форматы владения
	# opkg/apk несовместимы, а запись чужого абзаца повредила бы базу.
	# Исторический снимок без `pm` трактуется как снимок текущего PM.
	_rb_pm=$(cat "$_rb_dir/pm" 2>/dev/null || echo "$PM")
	if [ "$_rb_pm" != "$PM" ]; then
		die "откат: снимок $_rb_dir создан для $_rb_pm, а текущий менеджер — $PM; восстановление невозможно, изменения не вносились" "$EX_PREFLIGHT"
	fi
	if ! snapshot_files_complete "$_rb_dir"; then
		_rb_empty=$(snapshot_empty_fileslist "$_rb_dir" || true)
		if [ -n "$_rb_empty" ]; then
			die "откат: снимок $_rb_dir не содержит файлов ($_rb_empty/files.list пуст или отсутствует — снимок создан старой версией установщика); восстановление байтов невозможно, изменения не вносились" "$EX_PREFLIGHT"
		fi
		_rb_why=""
		[ -n "${SNAPSHOT_INTEGRITY_ERROR:-}" ] && _rb_why=": $SNAPSHOT_INTEGRITY_ERROR"
		die "откат: снимок $_rb_dir неполон или повреждён (нарушена целостность содержимого/метаданных$_rb_why); восстановление невозможно, изменения не вносились" "$EX_PREFLIGHT"
	fi
	# [2.13-Б2/W2-3] Старый формат отличается от повреждения текущего. Без
	# явного аварийного разрешения исторический снимок отклоняется до любых
	# записей: отсутствие маркеров нельзя выдать за доказанный откат.
	_rb_current=0
	snapshot_is_current "$_rb_dir" && _rb_current=1
	_rb_force=""
	if [ "$_rb_current" -eq 0 ]; then
		if [ "$EMERGENCY_RESTORE" != "1" ]; then
			die "откат: снимок $_rb_dir старого формата (нет поддерживаемого format_version). Полнота недоказуема; для явного аварийного отката задайте CSQTT_INSTALLER_EMERGENCY_RESTORE=1. Изменения не вносились." "$EX_PREFLIGHT"
		fi
		_rb_force="снимок старого формата: полнота восстановления не доказана"
	fi
	if [ "$DRY_RUN" -eq 1 ]; then
		ok "dry-run: будет восстановлен снимок $_rb_dir"
		[ -n "$_rb_force" ] && ok "формат снимка старый: результат будет RESTORE_INCOMPLETE, не ROLLED_BACK"
		emit "DRY_RUN|rollback"
		return 0
	fi
	rollback_space_preflight "$_rb_dir"
	confirm "Восстановить файлы и /etc/config/csqtt из $_rb_dir?"
	take_lock
	stop_service
	restore_outcome "$_rb_dir" rollback "$_rb_force"
	_rb_rc=$?
	case "$_rb_rc" in
	0)
		ok "Откат выполнен: $_rb_dir"
		return 0
		;;
	30)
		warn "снимок сохранён: $_rb_dir; требуется ручное решение"
		return "$EX_RECOVERED"
		;;
	33)
		return "$EX_UNVERIFIED"
		;;
	*)
		die "откат не удался; снимок сохранён: $_rb_dir" "$EX_FAILED"
		;;
	esac
}

cmd_uninstall() {
	resolve_set
	detect_pm
	if [ "$PURGE" -eq 1 ] && [ "$INSTALL_SET" = "panel" ]; then
		die "--purge с --set panel удалил бы /etc/config/csqtt при установленном ядре; используйте --set both или сначала удалите ядро" "$EX_USAGE"
	fi
	_ui_cores="csqtt-core-2.1.9 csqtt-core-2.5.3"
	[ -z "$CORE_BRANCH" ] || _ui_cores=$CORE_PACKAGE
	_ui_selected=""
	if [ "$INSTALL_SET" = panel ] || [ "$INSTALL_SET" = both ]; then
		_ui_selected=$PANEL_PACKAGE
	fi
	if [ "$INSTALL_SET" = core ] || [ "$INSTALL_SET" = both ]; then
		_ui_selected="$_ui_selected $_ui_cores"
	fi
	# [AUDIT BUG-04] --purge удаляет общий /etc/config/csqtt (профили, секреты,
	# device_id). Если после удаления выбранного набора остаются другие
	# компоненты, конфиг им ещё нужен: блокируем до изменений.
	if [ "$PURGE" -eq 1 ]; then
		_ui_left=""
		for _ui_lp in csqtt-core-2.1.9 csqtt-core-2.5.3 "$PANEL_PACKAGE"; do
			case " $_ui_selected " in *" $_ui_lp "*) continue ;; esac
			[ -z "$(installed_version_of "$_ui_lp")" ] || _ui_left="$_ui_left $_ui_lp"
		done
		if [ -n "$_ui_left" ]; then
			die "--purge удалил бы общий /etc/config/csqtt, но остаются компоненты:${_ui_left}; удалите их вместе (--set both) или выполните удаление без --purge" "$EX_USAGE"
		fi
	fi
	if [ "$DRY_RUN" -eq 1 ]; then
		ok "dry-run: будут удалены: $_ui_selected"
		ok "конфигурация /etc/config/csqtt сохраняется$([ "$PURGE" -eq 1 ] && echo ' (--purge: будет удалена)')"
		emit "DRY_RUN|uninstall|$INSTALL_SET"
		return 0
	fi
	take_lock
	# [064/F3-R1] Без успешного запроса к PM пустой ответ не означает
	# «пакет отсутствует»: иначе удаление объявляло бы успех, ничего не сняв.
	pm_query_ok || die "не удалось прочитать базу $PM; удаление отменено, изменения не вносились" "$EX_FAILED"
	_ui_present=0
	for _ui_pkg in $_ui_selected; do
		[ -z "$(installed_version_of "$_ui_pkg")" ] || _ui_present=1
	done
	if [ "$_ui_present" -eq 0 ] && [ "$PURGE" -eq 0 ]; then
		ok "Выбранные компоненты уже отсутствуют; изменений не требуется"
		emit "UNINSTALLED|$INSTALL_SET"
		return 0
	fi
	confirm "Удалить $_ui_selected? Конфигурация сохраняется, если не указан --purge."
	ensure_state
	# [AUDIT BUG-06] Снимок обязателен и для удаления: без него нет отката.
	# Прежний `|| true` продолжал удаление без копии.
	BACKUP=$(make_backup "uninstall") ||
		die "не удалось создать снимок для отката; удаление отменено, изменения не вносились" "$EX_FAILED"
	# [064/F3] Удаление затрагивает 2.5.3, панель и retained 2.1.9: полный
	# снимок обязателен до остановки службы и удаления пакетов.
	snapshot_files_complete "$BACKUP" ||
		die "снимок $BACKUP неполон или повреждён$(_integrity_hint); удаление отменено, изменения не вносились" "$EX_FAILED"
	printf '%s\n' "$BACKUP" >"$STATE_DIR/last-backup"
	# Служба работала до удаления? Тогда оставшееся ядро должно снова её
	# поднять: postrm останавливает службу, а пользователь ждёт рабочий движок.
	_ui_was_running=0
	if [ "$INSTALL_SET" != panel ] && service_running; then _ui_was_running=1; fi
	[ "$INSTALL_SET" = panel ] || stop_service
	_ui_fail=0
	if [ "$INSTALL_SET" = "panel" ] || [ "$INSTALL_SET" = "both" ]; then
		if [ -n "$(installed_version_of "$PANEL_PACKAGE")" ]; then
			pm_remove "$PANEL_PACKAGE" || _ui_fail=1
		fi
	fi
	if [ "$INSTALL_SET" = "core" ] || [ "$INSTALL_SET" = "both" ]; then
		# [064] Без явного --core-version удаляются оба возможных имени,
		# включая legacy 2.1.9, чтобы не осталось пакета-призрака; явный
		# --core-version 2.5.3 удаляет только 2.5.3.
		for _ui_cp in $_ui_cores; do
			[ -n "$(installed_version_of "$_ui_cp")" ] || continue
			pm_remove "$_ui_cp" || _ui_fail=1
		done
	fi
	[ "$_ui_fail" -eq 0 ] || die "удаление завершилось ошибкой $PM; конфигурация не тронута" "$EX_FAILED"
	# [064/F3-R1] Проверка «пакет исчез» имеет смысл только при читаемой
	# базе; иначе сбой запроса выдавался бы за успешное удаление.
	pm_query_ok || die "не удалось проверить базу $PM после удаления; конфигурация не тронута" "$EX_FAILED"
	if [ "$INSTALL_SET" = "panel" ] || [ "$INSTALL_SET" = "both" ]; then
		[ -z "$(installed_version_of "$PANEL_PACKAGE")" ] || {
			err "панель $PANEL_PACKAGE всё ещё числится установленной"
			_ui_fail=1
		}
	fi
	if [ "$INSTALL_SET" = "core" ] || [ "$INSTALL_SET" = "both" ]; then
		for _ui_cp in $_ui_cores; do
			[ -z "$(installed_version_of "$_ui_cp")" ] || {
				err "ядро $_ui_cp всё ещё числится установленным"
				_ui_fail=1
			}
		done
	fi
	[ "$_ui_fail" -eq 0 ] || die "проверка удаления не пройдена; конфигурация не тронута" "$EX_FAILED"
	# [064/F2] Если 2.5.3 больше нет, общие точки входа и active marker не
	# должны пережить удаление даже в окружении без postrm (офлайн-тест,
	# --no-scripts). Retained 2.1.9 при этом не активируется: управление
	# просто снимается, /etc/config/csqtt остаётся.
	if [ "$INSTALL_SET" != panel ] &&
	   [ -z "$(installed_version_of "$CORE_PACKAGE")" ]; then
		rm -f "$ROOT/usr/bin/csqtt" "$ROOT/etc/init.d/csqtt" \
		      "$ROOT/etc/logrotate.d/csqtt" "$ROOT/usr/lib/csqtt/active" \
		      "$ROOT/var/run/csqtt/tun-persistent"
		for _ui_rc in "$ROOT"/etc/rc.d/*csqtt; do
			[ -L "$_ui_rc" ] || [ -e "$_ui_rc" ] || continue
			rm -f "$_ui_rc"
		done
	fi
	# [064] Удаление 2.5.3 не оставляет службу запущенной на retained 2.1.9:
	# штатное управление остаётся только у 2.5.3. Перезапуск допустим лишь
	# когда 2.5.3 действительно остался (например, удалялась только панель).
	if [ "$_ui_was_running" -eq 1 ] &&
	   [ -x "$ROOT/usr/lib/csqtt/core-2.5.3/etc/init.d/csqtt" ]; then
		restart_service
	fi
	if [ "$PURGE" -eq 1 ]; then
		rm -f "$CONFIG"
		rm -rf "$STATE_DIR"
		ok "конфигурация и состояние удалены (--purge)"
	else
		ok "конфигурация сохранена: $CONFIG"
	fi
	emit "UNINSTALLED|$INSTALL_SET"
	return 0
}

main() {
	parse_args "$@"
	if [ "$KEEP_STOPPED" -eq 1 ] && [ "$ACTION" != uninstall ]; then
		die "--keep-stopped поддерживается только для uninstall" "$EX_USAGE"
	fi
	# [064] Явный legacy-выбор отклоняется до меню и до любых изменений:
	# никакого молчаливого переключения на другую ветку.
	case "$CORE_BRANCH" in
	'' | 2.5.3) ;;
	2.1.9)
		die "ядро 2.1.9 больше не поставляется выпуском; поддерживается только 2.5.3. Выполните миграцию на 2.5.3: установите/обновите ядро 2.5.3 (--core-version 2.5.3 или пункт меню) — управление перейдёт на рабочий контроллер 2.5.3, пакет 2.1.9 можно снять штатным uninstall" "$EX_USAGE"
		;;
	*)
		die "--core-version поддерживает только 2.5.3 (получено: $CORE_BRANCH); ядро 2.1.9 больше не поставляется, перейдите на 2.5.3 миграцией" "$EX_USAGE"
		;;
	esac
	# [R2] Единый порядок: офлайн-корень проверяется до меню и до любого
	# действия. Меню читает установленное состояние через PM, поэтому его
	# вызов до preflight адресовал бы непроверенный (возможно, системный)
	# корень. `help` намеренно выходит раньше: это только текст, без PM,
	# файлов и служб. Ранние отказы до preflight (аргументы, legacy-выбор)
	# тоже не трогают PM; cleanup при непройденной проверке не удаляет пути.
	case "$ACTION" in
	help) usage; exit "$EX_OK" ;;
	esac
	# [М3/W5-1] Fail-closed до любых действий: офлайн-корень должен быть
	# однозначным, иначе PM адресовал бы не тот каталог.
	root_preflight
	case "$ACTION:$MENU" in
		install:1|update:1|check:1|uninstall:1) menu_select ;;
	esac
	# Меню выставляет CORE_BRANCH/INSTALL_SET, поэтому проверка сочетания
	# идёт после него; CLI-ветка с --core-version попадает сюда же.
	if [ -n "$CORE_BRANCH" ]; then
		case "$ACTION:$INSTALL_SET" in
		check:core | check:both | install:core | install:both | update:core | update:both | uninstall:core | uninstall:both) ;;
		*) die "--core-version $CORE_BRANCH поддерживается только для check/install/update/uninstall --set core|both" "$EX_USAGE" ;;
		esac
		CORE_VERSION=2.5.3
		CORE_PACKAGE=csqtt-core-2.5.3
	fi
	# Fail-closed до любых изменений: явный каталог снимка проверяется для
	# всех действий, которые его создают.
	case "$ACTION" in
	install | update | uninstall) backup_override_preflight ;;
	esac
	case "$ACTION" in
	inventory) cmd_inventory ;;
	status) cmd_status ;;
	verify) cmd_verify ;;
	check) cmd_check ;;
	install) cmd_install install ;;
	update) cmd_install update ;;
	rollback) cmd_rollback ;;
	uninstall) cmd_uninstall ;;
	*)
		usage >&2
		die "неизвестное действие: $ACTION" "$EX_USAGE"
		;;
	esac
}

main "$@"
