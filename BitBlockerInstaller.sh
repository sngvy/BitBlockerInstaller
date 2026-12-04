#!/bin/bash

# Стили и цвета
BOLD='\033[1m'
B_CYAN='\033[1;36m'
B_GREEN='\033[1;32m'
B_YELLOW='\033[1;33m'
B_RED='\033[1;31m'
NC='\033[0m'
if [[ ! -t 1 || ${TERM:-dumb} == dumb || -n ${NO_COLOR+x} ]]; then
    BOLD=''; B_CYAN=''; B_GREEN=''; B_YELLOW=''; B_RED=''; NC=''
fi

log()  { echo -e "${B_CYAN}[INFO]${NC} $1"; }
ok()   { echo -e "${B_GREEN}[OK]${NC} $1"; }
warn() { echo -e "${B_YELLOW}[WARN]${NC} $1"; }
err()  { echo -e "${B_RED}[ERROR]${NC} $1"; }

# Показывает только процент/спиннер, полный лог выводится при ошибке
run_with_progress() {
    local label="$1"; shift
    local logfile spin i pct pid status
    logfile=$(mktemp "$WORK_DIR/progress.XXXXXXXX") || return 1
    setsid "$@" > "$logfile" 2>&1 &
    pid=$!; BUILD_PID=$pid
    log "$label..."
    spin='-\|/'
    i=0
    while kill -0 "$pid" 2>/dev/null; do
        pct=$(tail -c 8192 "$logfile" | grep -oE '\[[ 0-9]{1,3}%\]' | tail -1)
        i=$(( (i + 1) % 4 ))
        : # Ожидание сборки без перерисовки терминала.
        sleep 0.5
    done
    wait "$pid"
    status=$?; BUILD_PID=""
    : # Построчный вывод.
    if [ "$status" -ne 0 ]; then
        err "$label — ошибка (код $status). Полный лог сборки:"
        echo "----------------------------------------"
        cat "$logfile"
        echo "----------------------------------------"
        rm -f "$logfile"
        return "$status"
    fi
    ok "$label — готово."
    rm -f "$logfile"
    return 0
}

if [ "$EUID" -ne 0 ]; then
    err "Запустите скрипт от имени root."
    exit 1
fi

if ! grep -qiE 'ubuntu|debian' /etc/os-release 2>/dev/null; then
    warn "Скрипт тестировался на Ubuntu/Debian."
fi

INSTALL_DIR="/opt/nDPId"
NDPID_REPO="https://github.com/utoni/nDPId.git"
# Чтобы собрать конкретную версию: NDPID_REF=<тег или коммит> bash bitblocker-install.sh
NDPID_REF="${NDPID_REF:-}"
NDPID_BIN="/usr/local/bin/bitblocker-ndpid"
LISTENER="/usr/local/bin/bitblocker-listener.py"
CTL="/usr/local/bin/bitblocker-ctl.sh"
OLD_DHT="/usr/local/bin/bitblocker-dht-block.sh"
CONF_DIR="/etc/bitblocker"
CONF="$CONF_DIR/bitblocker.conf"
CAPTURE_RECORD="$CONF_DIR/capture-account.tsv"
BINARY_RECORD="$CONF_DIR/ndpid.sha256"
STATE_DIR="/var/lib/bitblocker"
SOCK_PATH="/run/bitblocker/ndpid.sock"
LOG_FILE="/var/log/bitblocker.log"
UNIT_DIR="/etc/systemd/system"
NDPID_SERVICE="$UNIT_DIR/bitblocker-ndpid.service"
BACKUP_DIR="$CONF_DIR/backup/$(date +%Y%m%d-%H%M%S)"

NEW_SETS="bitblocker_src4 bitblocker_dst4 bitblocker_src6 bitblocker_dst6 bitblocker_dht4 bitblocker_dht6"
OLD_SETS="BITBLOCKER-SRC4 BITBLOCKER-DST4 BITBLOCKER-SRC6 BITBLOCKER-DST6 BITBLOCKER-FLOW4 BITBLOCKER-FLOW6"
ALL_UNITS="bitblocker-ipset.service bitblocker-listener.service bitblocker-ndpid.service bitblocker-dht-block.service bitblocker-dht-block.timer"

export LC_ALL=C
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
umask 077
set -o pipefail

ALL_UNITS="$ALL_UNITS bitblocker-rules-check.service bitblocker-rules-check.timer"
START_UNITS="bitblocker-ipset.service bitblocker-listener.service bitblocker-ndpid.service bitblocker-dht-block.timer bitblocker-rules-check.timer"
STOP_UNITS="bitblocker-dht-block.timer bitblocker-rules-check.timer bitblocker-dht-block.service bitblocker-rules-check.service bitblocker-ndpid.service bitblocker-listener.service bitblocker-ipset.service"
MANAGED_FILES=("$CONF" "$NDPID_BIN" "$LISTENER" "$CTL" "$OLD_DHT" /etc/logrotate.d/bitblocker "$STATE_DIR/dht-v2.json" "$STATE_DIR/nft-signature.json" "$STATE_DIR/legacy-dht-import.save")
for u in $ALL_UNITS; do MANAGED_FILES+=("$UNIT_DIR/$u"); done
EXTRA_FILES=(/etc/ufw/user.rules /etc/ufw/user6.rules /etc/iptables/rules.v4 /etc/iptables/rules.v6 /etc/iptables/ipsets "$STATE_DIR/dht.save")
TRANSACTION=0; NFT_PREEXIST=0; NFT_TOUCHED=0; MASKED_NFT=0; LOCKED=0; BACKUP_DIR=""

for cmd in flock mktemp stat install cp mv systemctl setsid; do
    command -v "$cmd" >/dev/null || { err "Не найдена команда $cmd"; exit 1; }
done
if [ -L /run/lock/bitblocker-install.lock ] || { [ -e /run/lock/bitblocker-install.lock ] && [ "$(stat -c '%F:%u:%h' /run/lock/bitblocker-install.lock)" != 'regular file:0:1' ] && [ "$(stat -c '%F:%u:%h' /run/lock/bitblocker-install.lock)" != 'regular empty file:0:1' ]; }; then err 'Небезопасный файл блокировки установщика'; exit 1; fi
exec 8>/run/lock/bitblocker-install.lock || exit 1
flock -n 8 || { err 'BitBlockerInstaller уже запущен.'; exit 1; }
WORK_DIR=$(mktemp -d) || exit 1

die() { err "$*"; exit 1; }
safe_file() {
    local f=$1
    [ ! -L "$f" ] || return 1
    [ -e "$f" ] || return 0
    [ -f "$f" ] && [ "$(stat -c '%u:%h' -- "$f")" = '0:1' ] || return 1
    local m; m=$(stat -c %a -- "$f") || return 1
    (( (8#$m & 0022) == 0 ))
}
# Root-owned directories only; never follow a symlink at the managed path.
safe_dir() {
    local d=$1 mode=${2:-700}
    [ ! -L "$d" ] || return 1
    if [ ! -e "$d" ]; then install -d -m "$mode" -- "$d" || return 1; fi
    [ -d "$d" ] && [ "$(stat -c %u -- "$d")" = 0 ] || return 1
    local m; m=$(stat -c %a -- "$d") || return 1
    (( (8#$m & 0022) == 0 ))
}
atomic_write() {
    local src=$1 dest=$2 mode=$3 temp
    safe_file "$dest" || { err "Небезопасный файл $dest"; return 1; }
    if [ -e "$dest" ] && cmp -s -- "$src" "$dest" && [ "$(stat -c %a -- "$dest")" = "${mode#0}" ]; then return 0; fi
    temp=$(mktemp "${dest}.tmp.XXXXXXXX") || return 1
    if ! install -m "$mode" -- "$src" "$temp" || ! mv -fT -- "$temp" "$dest"; then rm -f -- "$temp"; return 1; fi
}
backup_name() { printf '%s/%s' "$BACKUP_DIR" "${1//\//_}"; }

prepare_backup() {
    safe_dir "$CONF_DIR" && safe_dir "$STATE_DIR" && safe_dir "$CONF_DIR/backup" || die 'Небезопасные каталоги BitBlocker.'
    BACKUP_DIR=$(mktemp -d "$CONF_DIR/backup/$(date +%Y%m%d-%H%M%S).XXXXXXXX") || die 'Не удалось создать резервную копию.'
    local f u enabled active
    for f in "${MANAGED_FILES[@]}" "${EXTRA_FILES[@]}"; do
        safe_file "$f" || die "Небезопасный файл $f"
        if [ -e "$f" ]; then cp -a -- "$f" "$(backup_name "$f")" || die "Не удалось сохранить $f"; fi
    done
    : > "$BACKUP_DIR/units.tsv"
    for u in $ALL_UNITS; do
        enabled=$(systemctl is-enabled "$u" 2>/dev/null || :)
        active=$(systemctl is-active "$u" 2>/dev/null || :)
        printf '%s\t%s\t%s\n' "$u" "${enabled:-not-found}" "${active:-inactive}" >> "$BACKUP_DIR/units.tsv"
    done
    # Snapshot before package installation or binary replacement, for manual recovery.
    if command -v iptables-save >/dev/null; then iptables-save > "$BACKUP_DIR/iptables-save.v4" || die 'Не удалось сохранить IPv4 firewall'; fi
    if command -v ip6tables-save >/dev/null; then ip6tables-save > "$BACKUP_DIR/iptables-save.v6" || die 'Не удалось сохранить IPv6 firewall'; fi
    if command -v ipset >/dev/null; then
        local sets s; sets=$(ipset list -n) || die 'Не удалось прочитать ipset'
        for s in $OLD_SETS $NEW_SETS; do
            if grep -qxF "$s" <<< "$sets"; then ipset save "$s" > "$BACKUP_DIR/ipset-$s.save" || die "Не удалось сохранить $s"; fi
        done
    fi
    ok "Временные резервные копии: $BACKUP_DIR (удаляются после успеха)."
}
restore_managed_files() {
    local f bak tmp failed=0
    for f in "${MANAGED_FILES[@]}"; do
        bak=$(backup_name "$f")
        safe_file "$f" || { err "Не откатываю изменённый небезопасный путь $f"; failed=1; continue; }
        if [ -f "$bak" ]; then
            mkdir -p -- "$(dirname "$f")" || { failed=1; continue; }
            tmp=$(mktemp "${f}.rollback.XXXXXXXX") || { failed=1; continue; }
            if ! cp -a -- "$bak" "$tmp" || ! mv -fT -- "$tmp" "$f"; then rm -f -- "$tmp"; failed=1; fi
        else
            rm -f -- "$f" || failed=1
        fi
    done
    return "$failed"
}
stop_units() {
    local u status
    for u in $STOP_UNITS; do
        status=$(systemctl show -p LoadState --value "$u" 2>/dev/null || :)
        if [ "$status" = loaded ] || [ "$status" = masked ]; then
            systemctl stop "$u" || return 1
        fi
    done
}
acquire_runtime_lock() {
    safe_file /run/bitblocker-dht.lock && safe_file /run/bitblocker-ctl.lock || return 1
    exec 7>/run/bitblocker-dht.lock || return 1
    flock -w 120 7 || { exec 7>&-; return 1; }
    exec 9>/run/bitblocker-ctl.lock || { exec 7>&-; return 1; }
    flock -w 120 9 || { exec 9>&-; exec 7>&-; return 1; }
    LOCKED=1
}
release_runtime_lock() { if [ "$LOCKED" = 1 ]; then flock -u 9; exec 9>&-; flock -u 7; exec 7>&-; LOCKED=0; fi; }
restore_unit_states() {
    local u enabled active failed=0
    systemctl daemon-reload || return 1
    while IFS=$'\t' read -r u enabled active; do
        case "$enabled" in
            enabled) systemctl enable "$u" >/dev/null 2>&1 || failed=1 ;;
            enabled-runtime) systemctl enable --runtime "$u" >/dev/null 2>&1 || failed=1 ;;
            *) systemctl disable "$u" >/dev/null 2>&1 || : ;;
        esac
    done < "$BACKUP_DIR/units.tsv"
    # Start services in dependency order. Inactive timers remain inactive.
    for u in $START_UNITS bitblocker-dht-block.service bitblocker-rules-check.service; do
        if awk -F '\t' -v u="$u" '$1==u && $3=="active"{found=1} END{exit !found}' "$BACKUP_DIR/units.tsv"; then
            systemctl start "$u" || failed=1
        fi
    done
    return "$failed"
}
rollback() {
    local failed=0
    warn "Выполняется откат BitBlocker. Копии: $BACKUP_DIR"
    release_runtime_lock
    stop_units || failed=1
    acquire_runtime_lock || { err 'Не удалось получить блокировку для отката'; return 1; }
    python3 "$WORK_DIR/legacy.py" rollback "$BACKUP_DIR/migration.json" || failed=1
    restore_managed_files || failed=1
    release_runtime_lock
    if [ "$NFT_TOUCHED" = 1 ]; then
        if [ "$NFT_PREEXIST" = 1 ]; then
            # Restore old chain policy from old config, retaining exact flow entries and TTL.
            if [ -x "$CTL" ]; then "$CTL" configure && "$CTL" restore-cache || failed=1; else failed=1; fi
        else
            python3 "$WORK_DIR/runtime.py" --ctl remove || failed=1
        fi
    fi
    restore_unit_states || failed=1
    if [ "$failed" = 0 ]; then warn 'Прежняя конфигурация восстановлена.'; else err "Откат неполный; проверьте резервные копии $BACKUP_DIR"; fi
    return "$failed"
}
cleanup_exit() {
    local rc=$?
    trap - EXIT INT TERM
    set +e
    if [ -n "${BUILD_PID:-}" ]; then kill -TERM -- "-$BUILD_PID" 2>/dev/null; wait "$BUILD_PID" 2>/dev/null; fi
    if [ "$rc" -ne 0 ] && [ "$TRANSACTION" = 1 ]; then rollback || :; fi
    release_runtime_lock
    if [ "$MASKED_NFT" = 1 ]; then systemctl unmask --runtime nftables.service >/dev/null 2>&1 || :; fi
    rm -rf -- "$WORK_DIR"
    exit "$rc"
}
trap cleanup_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

has_installation() { [ -f "$CONF" ] || [ -f "$LISTENER" ] || [ -f "$NDPID_SERVICE" ] || [ -f "$OLD_DHT" ]; }
snapshot_nft() {
    NFT_PREEXIST=0
    if command -v nft >/dev/null; then
        local rc=0
        python3 "$WORK_DIR/runtime.py" --ctl exists || rc=$?
        case "$rc" in
            0) NFT_PREEXIST=1; nft list table inet bitblocker_v2 > "$BACKUP_DIR/nft-bitblocker.nft" || die 'Не удалось сохранить таблицу nftables';;
            3) ;;
            *) die 'Не удалось подтвердить принадлежность таблицы nftables';;
        esac
    fi
}

no_mount_tree() {
    local p=$1
    [[ -r /proc/self/mountinfo ]] && awk -v p="$p" '$5==p || index($5,p "/")==1 {found=1} END{exit found?1:0}' /proc/self/mountinfo
}
validate_uninstall_resources() {
    local p u fragment dropins expected
    for p in "$CONF_DIR" "$STATE_DIR" /run/bitblocker; do
        [[ ! -e $p && ! -L $p ]] || { safe_dir "$p" && no_mount_tree "$p"; } || die "Небезопасный каталог $p"
    done
    for p in "${MANAGED_FILES[@]}" "$CAPTURE_RECORD" "$BINARY_RECORD"; do safe_file "$p" || die "Небезопасный файл $p"; done
    if [[ -f $CONF ]]; then grep -Fxq '# Конфигурация BitBlocker. Файрвол остальных сервисов не изменяется.' "$CONF" || die 'Не подтверждён конфиг BitBlocker; обновите старую установку.'; fi
    if [[ -f $LISTENER ]]; then grep -Fq "OWNER = 'Managed by BitBlocker v2'" "$LISTENER" || die 'Не подтверждён слушатель BitBlocker.'; fi
    if [[ -f $CTL ]]; then
        printf '%s\n' '#!/bin/bash' 'exec /usr/bin/python3 /usr/local/bin/bitblocker-listener.py --ctl "$@"' > "$WORK_DIR/expected-ctl"
        cmp -s "$CTL" "$WORK_DIR/expected-ctl" || die 'Изменённый или старый управляющий скрипт; сначала обновите установку.'
    fi
    if [[ -f $OLD_DHT ]]; then
        warn "Найден старый DHT-скрипт: $OLD_DHT"
        read -r -p 'Подтверждаете принадлежность старого DHT-скрипта BitBlocker? [y/N]: ' expected || die 'Ввод прерван'
        [[ $expected == y || $expected == Y ]] || die 'Не подтверждена принадлежность старого DHT-скрипта.'
    fi
    for u in $ALL_UNITS; do
        p="$UNIT_DIR/$u"
        fragment=$(systemctl show -p FragmentPath --value "$u" 2>/dev/null || :)
        dropins=$(systemctl show -p DropInPaths --value "$u" 2>/dev/null || :)
        [[ -z $dropins && ( -z $fragment || $fragment == "$p" ) ]] || die "Сторонняя конфигурация службы $u"
        [[ -f $p ]] || continue
        case "$u" in
            bitblocker-ipset.service) expected='Description=Restore isolated BitBlocker nftables rules';;
            bitblocker-listener.service) expected='Description=BitBlocker JSON collector and exact flow blocker';;
            bitblocker-ndpid.service) expected='Description=BitBlocker nDPId capture and classification';;
            bitblocker-dht-block.service) expected='Description=Refresh BitBlocker DHT bootstrap addresses';;
            bitblocker-dht-block.timer) expected='Description=Refresh BitBlocker DHT every 30 minutes';;
            bitblocker-rules-check.service) expected='Description=Verify and repair isolated BitBlocker rules';;
            bitblocker-rules-check.timer) expected='Description=Periodic light check of BitBlocker rules';;
            *) die "Неизвестный юнит $u";;
        esac
        grep -Fxq "$expected" "$p" || die "Не подтверждён юнит $u"
        case "$u" in
            bitblocker-ipset.service) grep -Fxq "ExecStart=$CTL restore" "$p" || die "Изменён $u";;
            bitblocker-listener.service) grep -Fxq "ExecStart=/usr/bin/python3 $LISTENER" "$p" || die "Изменён $u";;
            bitblocker-ndpid.service) grep -Fq "ExecStart=$NDPID_BIN -l -c $SOCK_PATH " "$p" || die "Изменён $u";;
            bitblocker-dht-block.service) grep -Fxq "ExecStart=$CTL update" "$p" || die "Изменён $u";;
            bitblocker-rules-check.service) grep -Fxq "ExecStart=$CTL ensure-rules" "$p" || die "Изменён $u";;
        esac
    done
    if [[ -f $NDPID_BIN ]]; then
        if [[ -f $BINARY_RECORD ]]; then
            local sum
            sum=$(sha256sum -- "$NDPID_BIN") || die 'Не удалось проверить nDPId'
            [[ ${sum%% *} == "$(cat "$BINARY_RECORD")" ]] || die 'Бинарный файл nDPId изменён.'
        else
            [[ -f $NDPID_SERVICE && -f $LISTENER ]] || die 'Не подтверждена принадлежность старого бинарного файла nDPId.'
        fi
    fi
    if [[ -f /etc/logrotate.d/bitblocker ]]; then
        printf '%s\n' '/var/log/bitblocker.log {' '    daily' '    rotate 7' '    missingok' '    notifempty' '    compress' '    delaycompress' '    create 0600 root root' '}' > "$WORK_DIR/expected-logrotate"
        cmp -s /etc/logrotate.d/bitblocker "$WORK_DIR/expected-logrotate" || die 'Не подтверждена собственная конфигурация logrotate.'
    fi
}
remove_capture_account() {
    local uid gid owned_group extra row user_line group_line answer p actual_uid actual_gid home shell
    if [[ ! -f $CAPTURE_RECORD ]]; then
        if ! getent passwd bitblocker-capture >/dev/null; then return 0; fi
        user_line=$(getent passwd bitblocker-capture) || return 1
        IFS=: read -r _ _ uid gid _ home shell <<< "$user_line"
        [[ $uid =~ ^[1-9][0-9]*$ && $home == /nonexistent && ( $shell == /usr/sbin/nologin || $shell == /sbin/nologin || $shell == /bin/false ) ]] || { warn 'Старая учётная запись не соответствует штатной; сохранена.'; return 0; }
        group_line=$(getent group bitblocker-capture || :)
        [[ -n $group_line && $(cut -d: -f3 <<< "$group_line") == "$gid" ]] || { warn 'Старая группа не подтверждена; учётная запись сохранена.'; return 0; }
        warn 'Старая учётная запись bitblocker-capture не имеет реестра принадлежности.'
        read -r -p 'Если пользователь и группа созданы BitBlocker, введите DELETE CAPTURE ACCOUNT: ' answer || return 1
        [[ $answer == 'DELETE CAPTURE ACCOUNT' ]] || { warn 'Неподтверждённая учётная запись сохранена.'; return 0; }
        owned_group=1
        printf '%s\t%s\t%s\n' "$uid" "$gid" "$owned_group" > "$WORK_DIR/capture-record"
        atomic_write "$WORK_DIR/capture-record" "$CAPTURE_RECORD" 0600 || return 1
    else
        safe_file "$CAPTURE_RECORD" || return 1
        read -r uid gid owned_group extra < "$CAPTURE_RECORD" || return 1
        [[ $uid =~ ^[1-9][0-9]*$ && $gid =~ ^[1-9][0-9]*$ && $owned_group =~ ^[01]$ && -z $extra ]] || return 1
    fi
    if [[ $owned_group == 1 ]]; then
        group_line=$(getent group bitblocker-capture || :)
        if [[ -n $group_line ]]; then
            [[ $(cut -d: -f3 <<< "$group_line") == "$gid" ]] || return 1
            local members
            members=$(cut -d: -f4 <<< "$group_line")
            [[ -z $members || $members == bitblocker-capture ]] || { warn 'Группа используется другими пользователями.'; return 1; }
            if getent passwd | awk -F: -v g="$gid" '$4==g && $1!="bitblocker-capture"{found=1} END{exit !found}'; then warn 'Группа используется другими пользователями.'; return 1; fi
        fi
    fi
    if getent passwd bitblocker-capture >/dev/null; then
        user_line=$(getent passwd bitblocker-capture) || return 1
        IFS=: read -r _ _ actual_uid actual_gid _ home shell <<< "$user_line"
        [[ $actual_uid == "$uid" && $actual_gid == "$gid" && $home == /nonexistent && ( $shell == /usr/sbin/nologin || $shell == /sbin/nologin || $shell == /bin/false ) ]] || { warn 'Учётная запись изменена; не удаляю.'; return 1; }
        local processes
        processes=$(ps -eo uid=,gid=) || return 1
        if awk -v u="$uid" -v g="$gid" -v own="$owned_group" '$1==u || (own==1 && $2==g){found=1} END{exit !found}' <<< "$processes"; then warn 'Учётная запись или группа ещё используются процессами.'; return 1; fi
        for p in /etc/systemd/system /usr/lib/systemd/system /etc/cron.d; do
            [[ -d $p ]] || continue
            if grep -rIlF -- 'bitblocker-capture' "$p" 2>/dev/null | grep -q .; then warn "Осталась сторонняя ссылка в $p"; return 1; fi
        done
        if [[ $owned_group == 0 && $(id -gn bitblocker-capture) == bitblocker-capture ]]; then
            warn 'Одноимённая группа существовала до установки; автоматическое удаление может удалить чужую группу.'
            return 1
        fi
        userdel bitblocker-capture || return 1
        ! getent passwd bitblocker-capture >/dev/null || return 1
    fi
    if [[ $owned_group == 1 ]] && getent group bitblocker-capture >/dev/null; then groupdel bitblocker-capture || return 1; fi
    rm -f -- "$CAPTURE_RECORD" || return 1
    ok 'Собственная учётная запись захвата удалена.'
}
uninstall_bitblocker() {
    echo -e "${B_CYAN}${BOLD}Удаление BitBlocker${NC}"
    local answer p
    local found=0
    for p in "${MANAGED_FILES[@]}" "$CONF_DIR" "$STATE_DIR" "$LOG_FILE" /run/bitblocker; do [[ ! -e $p && ! -L $p ]] || found=1; done
    if ((found==0)); then
        if command -v nft >/dev/null; then
            local nft_rc=0; python3 "$WORK_DIR/runtime.py" --ctl exists || nft_rc=$?
            [[ $nft_rc == 3 ]] || die 'Осталась таблица nftables или её принадлежность не подтверждена.'
        fi
        warn 'Локальные ресурсы BitBlocker не обнаружены; посторонние правила не изменены.'; return 0
    fi
    validate_uninstall_resources
    log 'Удаляются собственные правила, службы, файлы, состояние, журналы и все резервные копии.'
    read -r -p 'Подтвердите удаление [y/N]: ' answer || die 'Ввод прерван'
    [[ $answer == y || $answer == Y ]] || { log 'Удаление отменено'; return 0; }
    prepare_backup
    snapshot_nft
    if [ "$NFT_PREEXIST" = 1 ] && ! grep -q 'bitblocker_v2' "$LISTENER" 2>/dev/null; then die 'Нет совместимого управляющего скрипта для безопасного отката'; fi
    if grep -q 'bitblocker_v2' "$LISTENER" 2>/dev/null && ! command -v nft >/dev/null; then die 'Нужна команда nft для удаления собственной таблицы'; fi
    TRANSACTION=1
    stop_units || die 'Не удалось остановить службы BitBlocker.'
    acquire_runtime_lock || die 'Не удалось получить блокировку управляющего скрипта.'
    local allow_legacy=0
    if [[ -f $CONF || -f $LISTENER || -f $OLD_DHT || -f $NDPID_SERVICE ]]; then allow_legacy=1; fi
    python3 "$WORK_DIR/legacy.py" plan "$BACKUP_DIR/migration.json" "$allow_legacy" || die 'Небезопасная миграция старых правил'
    python3 "$WORK_DIR/legacy.py" apply "$BACKUP_DIR/migration.json" || die 'Не удалось удалить старые правила'
    release_runtime_lock
    # Keep the nft table until managed files and services have been successfully removed.
    local u f
    for u in $ALL_UNITS; do
        if [ -f "$UNIT_DIR/$u" ]; then
            case "$(systemctl is-enabled "$u" 2>/dev/null || :)" in
                enabled|enabled-runtime|linked|linked-runtime) systemctl disable "$u" >/dev/null 2>&1 || die "Не удалось отключить $u" ;;
            esac
        fi
    done
    for f in "${MANAGED_FILES[@]}"; do safe_file "$f" && rm -f -- "$f" || die "Не удалось удалить $f"; done
    systemctl daemon-reload || die 'Не удалось перечитать systemd.'
    python3 "$WORK_DIR/legacy.py" verify || die 'Остались старые правила'
    if [ "$NFT_PREEXIST" = 1 ]; then
        # All failure-prone changes above have succeeded; delete own table as the final commit.
        python3 "$WORK_DIR/runtime.py" --ctl remove || die 'Не удалось удалить таблицу BitBlocker'
    fi
    for u in $ALL_UNITS; do if systemctl is-active --quiet "$u" || systemctl is-enabled --quiet "$u"; then die "Осталась активная служба $u"; fi; done
    TRANSACTION=0
    python3 "$WORK_DIR/legacy.py" cleanup || die 'Службы удалены, но некоторые неиспользуемые старые ipset требуют проверки.'
    [ ! -L /run/bitblocker ] || die 'Небезопасный путь /run/bitblocker; ручная проверка'
    rm -f -- "$STATE_DIR/dht.save" /run/bitblocker/collector.ready /run/bitblocker/ndpid.sock || die "Не удалось очистить остаточное состояние"
    rmdir "$STATE_DIR" /run/bitblocker 2>/dev/null || :
    ok 'BitBlocker удалён. Чужие правила файрвола не изменены.'
    shopt -s nullglob
    for p in "$LOG_FILE" "$LOG_FILE".[0-9]*; do
        [[ $p == "$LOG_FILE" || $p =~ \.([0-9]+)(\.gz)?$ ]] || continue
        safe_file "$p" && rm -f -- "$p" || die "Не удалось удалить журнал $p"
    done
    shopt -u nullglob
    remove_capture_account || die 'Не удалось безопасно удалить собственную учётную запись; копии сохранены.'
    # Не удаляем /opt/nDPId: текущая сборка использует временный каталог, старый путь может быть общим.
    for p in "$STATE_DIR" "$CONF_DIR"; do
        [[ ! -e $p ]] || { safe_dir "$p" && ! mountpoint -q "$p" && rm -rf --one-file-system -- "$p"; } || die "Не удалось удалить $p"
    done
    ok 'Собственные данные, журналы и резервные копии удалены. Неподтверждённые общие ресурсы не затронуты.'
}

cat > "$WORK_DIR/runtime.py" <<'BB_RUNTIME_PY'
#!/usr/bin/env python3
"""BitBlocker: exact wire tuples, isolated nftables table, bounded collector."""
import collections
import concurrent.futures
import contextlib
import fcntl
import hashlib
import ipaddress
import json
import logging
import logging.handlers
import os
import pathlib
import pwd
import queue
import re
import shlex
import socket
import stat
import struct
import subprocess
import sys
import tempfile
import threading
import time

TABLE = 'bitblocker_v2'
OWNER = 'Managed by BitBlocker v2'
STATE = pathlib.Path('/var/lib/bitblocker')
RUN = pathlib.Path('/run/bitblocker')
CONF = pathlib.Path('/etc/bitblocker/bitblocker.conf')
LOCK = '/run/bitblocker-ctl.lock'
DHT_LOCK = '/run/bitblocker-dht.lock'
BIN = '/usr/local/bin/bitblocker-ndpid'
SOCK = RUN / 'ndpid.sock'
READY = RUN / 'collector.ready'
DHT_STATE = STATE / 'dht-v2.json'
DHT_OLD = STATE / 'dht.save'
SIGNATURE = STATE / 'nft-signature.json'
FLOW_TTL = 86400
FLOW_MAX = 262144
CACHE_TTL = 600
CACHE_MAX = 100000
MAX_CLIENTS = 64
DHT_HOSTS = {'router.bittorrent.com': 6881, 'router.utorrent.com': 6881,
             'dht.transmissionbt.com': 6881, 'dht.aelitis.com': 6881,
             'dht.libtorrent.org': 25401}
SETS = {f'flow{v}_{p}': f'ipv{v}_addr . inet_service . ipv{v}_addr . inet_service'
        for v in (4, 6) for p in ('tcp', 'udp')}
SETS.update({f'dht{v}': f'ipv{v}_addr . inet_service' for v in (4, 6)})
LOG = logging.getLogger('bitblocker')


def init_logging():
    LOG.setLevel(logging.INFO)
    fmt = logging.Formatter('%(asctime)s [%(levelname)s] %(message)s', '%Y-%m-%d %H:%M:%S')
    out = logging.StreamHandler(sys.stdout); out.setFormatter(fmt); LOG.addHandler(out)
    path=pathlib.Path('/var/log/bitblocker.log')
    if path.exists() or path.is_symlink():
        st=path.lstat()
        if not stat.S_ISREG(st.st_mode) or st.st_uid!=0 or st.st_mode & 0o022:
            raise RuntimeError('Небезопасный файл журнала')
    file = logging.handlers.WatchedFileHandler(path, encoding='utf-8')
    file.setFormatter(fmt); LOG.addHandler(file)


def run(args, data=None, timeout=30, check=True):
    r = subprocess.run(args, input=data, text=True, capture_output=True, timeout=timeout)
    if check and r.returncode:
        raise RuntimeError(f'{args[0]}: {r.stderr.strip() or r.stdout.strip()}')
    return r


def nft(*args, data=None, check=True):
    return run(['nft', *args], data, check=check)


def batch(lines, validate=False):
    data = '\n'.join(lines) + '\n'
    if validate:
        nft('-c', '-f', '-', data=data)
    nft('-f', '-', data=data)


def secure_dir(path, mode=0o700, gid=0):
    path.mkdir(mode=mode, parents=True, exist_ok=True)
    s = path.lstat()
    if not stat.S_ISDIR(s.st_mode) or s.st_uid != 0 or s.st_mode & 0o022:
        raise RuntimeError(f'Небезопасный каталог {path}')
    os.chown(path, 0, gid); os.chmod(path, mode)


def atomic_json(path, value):
    fd, tmp = tempfile.mkstemp(prefix=path.name + '.', dir=path.parent)
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as f:
            json.dump(value, f, sort_keys=True); f.write('\n'); f.flush(); os.fsync(f.fileno())
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp): os.unlink(tmp)


def read_json(path, default):
    try:
        st=path.lstat()
        if not stat.S_ISREG(st.st_mode) or st.st_uid!=0 or st.st_nlink!=1 or st.st_mode & 0o022: raise RuntimeError(f'Небезопасный файл состояния {path}')
        with path.open(encoding='utf-8') as f: return json.load(f)
    except FileNotFoundError: return default


def config(path=CONF):
    s = path.lstat()
    if not stat.S_ISREG(s.st_mode) or s.st_uid != 0 or s.st_mode & 0o022:
        raise RuntimeError(f'Небезопасный конфиг {path}')
    result = {}
    for line in path.read_text().splitlines():
        line = line.strip()
        if not line or line.startswith('#'): continue
        key, sep, value = line.partition('=')
        if not sep or key not in ('FW_MODE','DHT_PORT_MODE','DHT_PORTS','PORTS_INPUT','IFACE','NDPID_REF','NDPID_COMMIT'):
            continue
        fields = shlex.split(value, comments=True, posix=True)
        if len(fields) > 1: raise ValueError(f'Некорректный {key}')
        result[key] = fields[0] if fields else ''
    iface = result.get('IFACE', '')
    if not re.fullmatch(r'[A-Za-z0-9_.:@-]{1,15}', iface) or iface.startswith('-'):
        raise ValueError('Некорректный IFACE')
    mode = result.get('DHT_PORT_MODE', 'all')
    if mode not in ('all','only','except'): raise ValueError('Некорректный режим портов')
    intervals = []
    if mode != 'all':
        for item in result.get('PORTS_INPUT', '').split(','):
            if not re.fullmatch(r'[0-9]{1,5}(?:-[0-9]{1,5})?', item): raise ValueError('Некорректные порты')
            lo, _, hi = item.partition('-'); lo, hi = int(lo), int(hi or lo)
            if not 1 <= lo <= hi <= 65535: raise ValueError('Некорректные порты')
            intervals.append((lo,hi))
        if not intervals: raise ValueError('Пустой список портов')
    return iface, mode, intervals


def allowed(sport, dport, cfg):
    _, mode, intervals = cfg
    match = any(a <= sport <= b or a <= dport <= b for a,b in intervals)
    return mode == 'all' or (mode == 'only' and match) or (mode == 'except' and not match)


def port_expr(intervals):
    # Merge overlapping ranges to avoid duplicate/overlapping anonymous set elements.
    merged = []
    for lo,hi in sorted(intervals):
        if merged and lo <= merged[-1][1]+1: merged[-1] = (merged[-1][0],max(merged[-1][1],hi))
        else: merged.append((lo,hi))
    return '{ ' + ', '.join(str(a) if a==b else f'{a}-{b}' for a,b in merged) + ' }'


def rule_lines(cfg):
    iface, mode, ports = cfg
    rules = []
    # pcap sees ingress before DNAT, egress after SNAT. Limit to captured interface.
    def filters(proto):
        if mode == 'only':
            return [f'{proto} {field} {port_expr(ports)} ' for field in ('sport','dport')]
        if mode == 'except':
            return [f'{proto} sport != {port_expr(ports)} {proto} dport != {port_expr(ports)} ']
        return ['']
    for chain, direction in [('ingress_wire','iifname'),('egress_wire','oifname')]:
        prefix = f'add rule inet {TABLE} {chain} {direction} "{iface}" '
        for ver in (4,6):
            ip = 'ip' if ver == 4 else 'ip6'
            for proto in ('tcp','udp'):
                expr = f'{ip} saddr . {proto} sport . {ip} daddr . {proto} dport @flow{ver}_{proto} drop'
                for cond in filters(proto):
                    rules.append(prefix + f'meta l4proto {proto} ' + cond + expr)
            dht = f'{ip} daddr . udp dport @dht{ver} drop'
            for cond in filters('udp'):
                rules.append(prefix + 'meta l4proto udp ' + cond + dht)
    return rules


def create_lines(cfg):
    out = [f'create table inet {TABLE} {{ comment "{OWNER}"; }}']
    for name, kind in SETS.items():
        opt = f'flags timeout; timeout {FLOW_TTL}s; size {FLOW_MAX};' if name.startswith('flow') else 'size 4096;'
        out.append(f'add set inet {TABLE} {name} {{ type {kind}; {opt} }}')
    out.extend([f'add chain inet {TABLE} ingress_wire {{ type filter hook prerouting priority -300; policy accept; }}',
                f'add chain inet {TABLE} egress_wire {{ type filter hook postrouting priority 110; policy accept; }}'])
    return out + rule_lines(cfg)


def table_exists():
    tables = json.loads(nft('-j','list','tables').stdout)['nftables']
    return any(x.get('table',{}).get('family')=='inet' and x['table'].get('name')==TABLE for x in tables)


def table_objects():
    objects = json.loads(nft('-j','-t','list','table','inet',TABLE).stdout)['nftables']
    table = next(x['table'] for x in objects if 'table' in x)
    # nft 1.0.2 (Ubuntu 22.04) does not export table comments in JSON.
    if table.get('comment') != OWNER:
        plain = nft('-t','list','table','inet',TABLE).stdout
        if not re.search(r'^\s*comment '+re.escape(json.dumps(OWNER))+r'\s*;?\s*$',plain,re.M):
            raise RuntimeError(f'Таблица {TABLE} не принадлежит BitBlocker')
    if table.get('flags'):
        raise RuntimeError('Таблица BitBlocker имеет неожиданные флаги')
    return objects


def structural_hash(objects):
    result = []
    for x in objects:
        if 'metainfo' in x: continue
        for k,v in x.items():
            if k == 'element': continue
            v = {a:b for a,b in v.items() if a not in ('handle','elem','use','index')}
            result.append({k:v})
    return hashlib.sha256(json.dumps(result,sort_keys=True,separators=(',',':')).encode()).hexdigest()


def desired_hash(cfg):
    return hashlib.sha256('\n'.join(create_lines(cfg)).encode()).hexdigest()


def ensure_rules(cfg, force=False):
    if not table_exists():
        batch(create_lines(cfg), True)
        restore_dht_cache()
    else:
        objects = table_objects()
        digest = structural_hash(objects)
        if not force and read_json(SIGNATURE,{}) == {'desired':desired_hash(cfg),'actual':digest}:
            return False
        # Keep timeout sets intact. Unknown objects or schema changes require manual review.
        found = {x['set']['name']: x['set'] for x in objects if 'set' in x}
        if set(found)-set(SETS): raise RuntimeError('Неожиданный состав наборов; сохранены действующие правила')
        for name, kind in SETS.items():
            if name not in found: continue
            typ = found[name].get('type')
            actual = ' . '.join(typ) if isinstance(typ,list) else typ
            if actual != kind: raise RuntimeError(f'Несовместимый тип набора {name}: {actual}')
            if name.startswith('flow') and 'timeout' not in found[name].get('flags',[]):
                raise RuntimeError(f'У набора {name} отсутствует TTL')
        chains = {x['chain']['name'] for x in objects if 'chain' in x}
        if chains-{'ingress_wire','egress_wire'} or any(k not in ('metainfo','table','set','chain','rule','element') for x in objects for k in x):
            raise RuntimeError('Неожиданные объекты в собственной таблице; сохранены действующие правила')
        # Recreate only our two chains, atomically; preserve flow sets and their remaining TTL.
        lines = [f'flush chain inet {TABLE} {c}' for c in sorted(chains)]
        lines += [f'delete chain inet {TABLE} {c}' for c in sorted(chains)]
        missing=set(SETS)-set(found)
        declared=create_lines(cfg)
        lines += [line for name,line in zip(SETS,declared[1:1+len(SETS)]) if name in missing]
        lines += declared[1+len(SETS):]
        batch(lines, True)
        if missing & {'dht4','dht6'}: restore_dht_cache()
    atomic_json(SIGNATURE, {'desired':desired_hash(cfg),'actual':structural_hash(table_objects())})
    LOG.info('Правила BitBlocker подтверждены (IPv4/IPv6)')
    return True


def public_ip(value):
    try:
        ip = ipaddress.ip_address(value)
        if isinstance(ip,ipaddress.IPv6Address) and ip.ipv4_mapped: ip=ip.ipv4_mapped
        return str(ip) if ip.is_global and not (ip.is_multicast or ip.is_reserved or ip.is_unspecified or ip.is_loopback or ip.is_link_local) else None
    except (ValueError,TypeError): return None


def resolve_one(host, ver):
    # AF_INET and AF_INET6 independently, without AI_ADDRCONFIG; hard process deadline.
    code = """import socket,sys
try:
    records=socket.getaddrinfo(sys.argv[1],None,int(sys.argv[2]),socket.SOCK_DGRAM)
except socket.gaierror as e:
    if e.errno in (socket.EAI_NONAME,getattr(socket,'EAI_NODATA',-1000)): sys.exit(0)
    raise
print('\\n'.join(sorted({x[4][0] for x in records})))
"""
    try:
        r = run([sys.executable,'-c',code,host,str(int(socket.AF_INET if ver==4 else socket.AF_INET6))],timeout=8)
        addresses=sorted({ip for x in r.stdout.splitlines() if (ip:=public_ip(x)) and ipaddress.ip_address(ip).version==ver})
        # A nonempty DNS response containing only non-public values is not a trusted negative result.
        if r.stdout.strip() and not addresses:
            LOG.warning('DNS %s IPv%d: получены только неподходящие адреса (%s); сохранён предыдущий результат',
                        host, ver, ', '.join(r.stdout.splitlines())[:400])
            return None
        return addresses
    except subprocess.TimeoutExpired:
        LOG.warning('DNS %s IPv%d: таймаут 8 с; сохранён предыдущий результат', host, ver)
        return None
    except (RuntimeError, OSError) as exc:
        detail = str(exc).strip().splitlines()
        LOG.warning('DNS %s IPv%d: %s; сохранён предыдущий результат',
                    host, ver, (detail[-1] if detail else type(exc).__name__)[:400])
        return None


def legacy_dht():
    # The old dump has lost hostname attribution. Retain its valid values until a full refresh.
    result = []
    lines=[]
    for path in (DHT_OLD,STATE/'legacy-dht-import.save'):
        if path.is_file(): lines.extend(path.read_text().splitlines())
    for line in lines:
        t=line.split()
        if len(t)<3 or t[0]!='add' or t[1] not in ('bitblocker_dht4','bitblocker_dht6'): continue
        addr,sep,port=t[2].partition(',udp:')
        ip=public_ip(addr)
        if sep and ip and port.isdecimal() and 1<=int(port)<=65535: result.append([ip,int(port)])
    return result


def dht_entries(state):
    entries = {4:set(),6:set()}
    for host,port in DHT_HOSTS.items():
        for ver in (4,6):
            for addr in state.get('hosts',{}).get(host,{}).get(str(ver),[]):
                ip=public_ip(addr)
                if ip and ipaddress.ip_address(ip).version==ver: entries[ver].add((ip,port))
    for addr,port in state.get('legacy',[]):
        ip=public_ip(addr)
        if ip and isinstance(port,int) and 1<=port<=65535: entries[ipaddress.ip_address(ip).version].add((ip,port))
    return entries


def apply_dht(entries):
    lines=[]
    for ver in (4,6):
        lines.append(f'flush set inet {TABLE} dht{ver}')
        if entries[ver]:
            values=', '.join(f'{ip} . {port}' for ip,port in sorted(entries[ver]))
            lines.append(f'add element inet {TABLE} dht{ver} {{ {values} }}')
    batch(lines,True)  # Both families switch in one kernel transaction.


def kernel_dht(ver):
    raw=json.loads(nft('-j','-n','list','set','inet',TABLE,f'dht{ver}').stdout)['nftables']
    obj=next(x['set'] for x in raw if 'set' in x)
    actual=set()
    for item in obj.get('elem',[]):
        if isinstance(item,dict) and 'elem' in item: item=item['elem'].get('val')
        val=item.get('concat') if isinstance(item,dict) else None
        if not isinstance(val,list) or len(val)!=2: raise RuntimeError('Неизвестный формат DHT-элемента nftables')
        actual.add((str(ipaddress.ip_address(val[0])),int(val[1])))
    return actual


def reconcile_dht_cache(repair=True):
    state=read_json(DHT_STATE,{'hosts':{},'legacy':legacy_dht()})
    desired=dht_entries(state)
    if not any(desired.values()): return
    if any(kernel_dht(v)!=desired[v] for v in (4,6)):
        if not repair: raise RuntimeError('DHT-наборы не соответствуют кэшу')
        apply_dht(desired)


def restore_dht_cache():
    state=read_json(DHT_STATE,{'hosts':{},'legacy':legacy_dht()})
    entries=dht_entries(state)
    if any(entries.values()): apply_dht(entries)


def refresh_dht(cfg):
    state=read_json(DHT_STATE,{'hosts':{},'legacy':legacy_dht()})
    old=dht_entries(state)
    success=set(); resolved_hosts=set(); negatives=state.setdefault('negative',{})
    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        jobs={pool.submit(resolve_one,h,v):(h,v) for h in DHT_HOSTS for v in (4,6)}
        for future in concurrent.futures.as_completed(jobs):
            h,v=jobs[future]; addresses=future.result(); key=f'{h}:{v}'
            if addresses:
                state.setdefault('hosts',{}).setdefault(h,{})[str(v)]=addresses
                negatives[key]=0; success.add(h); resolved_hosts.add((h,v))
            elif addresses is None:
                negatives[key]=0
            else:
                resolved_hosts.add((h,v))
                negatives[key]=min(2,negatives.get(key,0)+1)
                if negatives[key]>=2:
                    state.setdefault('hosts',{}).setdefault(h,{})[str(v)]=[]
    # Retain unattributed legacy entries until all hosts have returned at least one usable answer
    # and both address families have responded (including valid empty responses).
    if success==set(DHT_HOSTS) and len(resolved_hosts)==2*len(DHT_HOSTS): state['legacy']=[]
    # Do not hold the flow-insertion lock while waiting for DNS.
    with ctl_lock():
        if config()!=cfg: raise RuntimeError('Конфигурация изменилась во время DNS-обновления')
        ensure_rules(cfg)
        new=dht_entries(state)
        if not any(new.values()):
            LOG.warning('DHT: нет разрешённых адресов; сохранён предыдущий снимок, блокировка потоков работает отдельно')
            return False
        if new!=old or not DHT_STATE.exists():
            apply_dht(new)
        else:
            # Repair a flushed/externally modified DHT set without reloading flow sets.
            if any(kernel_dht(v)!=new[v] for v in (4,6)): apply_dht(new)
        atomic_json(DHT_STATE,state)
        LOG.info('DHT: IPv4 %d, IPv6 %d; DNS успешен для %d/%d хостов',len(new[4]),len(new[6]),len(success),len(DHT_HOSTS))
        return True


@contextlib.contextmanager
def file_lock(path):
    fd=os.open(path,os.O_CREAT|os.O_RDWR|os.O_NOFOLLOW,0o600)
    try:
        st=os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_uid!=0 or st.st_nlink!=1: raise RuntimeError('Небезопасный файл блокировки')
        os.fchmod(fd,0o600)
        deadline=time.monotonic()+120
        while True:
            try: fcntl.flock(fd,fcntl.LOCK_EX|fcntl.LOCK_NB); break
            except BlockingIOError:
                if time.monotonic()>=deadline: raise RuntimeError('Блокировка BitBlocker занята')
                time.sleep(.1)
        yield
    finally: os.close(fd)


def ctl_lock():
    return file_lock(LOCK)


def parse_flow(event, cfg):
    if not isinstance(event,dict) or event.get('flow_event_name') not in ('detected','detection-update'): return None
    ndpi=event.get('ndpi')
    if not isinstance(ndpi,dict) or 'bittorrent' not in str(ndpi.get('proto','')).lower(): return None
    try:
        if not isinstance(event.get('src_ip'),str) or not isinstance(event.get('dst_ip'),str): return None
        a,b=(ipaddress.ip_address(event.get(k)) for k in ('src_ip','dst_ip'))
        if a.version!=b.version: return None
        if a.is_unspecified or b.is_unspecified or a.is_multicast or b.is_multicast: return None
        if getattr(a,'scope_id',None) or getattr(b,'scope_id',None): return None
        p=event.get('l4_proto'); sp,dp=(event.get(k) for k in ('src_port','dst_port'))
        if p not in ('tcp','udp'): return None
        if isinstance(sp,bool) or isinstance(dp,bool) or not re.fullmatch(r'[0-9]{1,5}',str(sp)) or not re.fullmatch(r'[0-9]{1,5}',str(dp)): return None
        sp,dp=int(sp),int(dp)
        if not (1<=sp<=65535 and 1<=dp<=65535 and allowed(sp,dp,cfg)): return None
    except (ValueError,TypeError): return None
    # Canonical direction: repeated reversed events share one cache entry.
    x,y=sorted(((str(a),sp),(str(b),dp)))
    return (a.version,p,x,y)


def flow_lines(flows):
    groups=collections.defaultdict(set)
    for v,p,(a,sp),(b,dp) in flows:
        groups[f'flow{v}_{p}'].update((f'{a} . {sp} . {b} . {dp}',f'{b} . {dp} . {a} . {sp}'))
    lines=[]
    for name,values in groups.items():
        vals=', '.join(sorted(values)); new=', '.join(f'{x} timeout {FLOW_TTL}s' for x in sorted(values))
        # Old kernels do not refresh TTL on re-add. Add/delete/add in one atomic batch.
        lines.extend([f'add element inet {TABLE} {name} {{ {vals} }}',
                      f'delete element inet {TABLE} {name} {{ {vals} }}',
                      f'add element inet {TABLE} {name} {{ {new} }}'])
    return lines


class Collector:
    def __init__(self,cfg):
        self.cfg=cfg; self.pending=queue.Queue(maxsize=8192); self.cache=collections.OrderedDict(); self.inflight=set()
        self.guard=threading.Lock(); self.slots=threading.BoundedSemaphore(MAX_CLIENTS); self.last_overflow=0
        self.last_sig_check=0; self.sig_mtime=0; self.active_peers=collections.Counter()
    def enqueue(self,flow):
        now=time.monotonic()
        with self.guard:
            if now-self.last_sig_check>2:
                self.last_sig_check=now
                try: changed=SIGNATURE.stat().st_mtime_ns
                except OSError: changed=0
                if changed!=self.sig_mtime: self.cache.clear(); self.sig_mtime=changed
            if self.cache.get(flow,0)>now or flow in self.inflight: return
            try: self.pending.put_nowait(flow); self.inflight.add(flow)
            except queue.Full:
                if now-self.last_overflow>30: LOG.error('Очередь блокировки заполнена; часть событий пропущена'); self.last_overflow=now
    def worker(self):
        while True:
            first=self.pending.get(); items=[first]
            until=time.monotonic()+.05
            while len(items)<128 and time.monotonic()<until:
                try: items.append(self.pending.get(timeout=max(0,until-time.monotonic())))
                except queue.Empty: break
            success=False
            try:
                with ctl_lock():
                    try: batch(flow_lines(items))
                    except RuntimeError:
                        if table_exists(): raise
                        ensure_rules(self.cfg)
                        with self.guard: self.cache.clear()
                        batch(flow_lines(items))
                success=True
                LOG.info('Подтверждена блокировка %d точных BitTorrent-потоков',len(items))
            except (OSError,RuntimeError,subprocess.TimeoutExpired) as e: LOG.error('Не удалось добавить потоки: %s',e)
            finally:
                with self.guard:
                    now=time.monotonic()
                    for flow in items:
                        self.inflight.discard(flow)
                        if success:
                            self.cache.pop(flow,None); self.cache[flow]=now+CACHE_TTL
                    while self.cache and (len(self.cache)>CACHE_MAX or next(iter(self.cache.values()))<=now): self.cache.popitem(last=False)
    def connection(self,conn,peer_pid):
        marked=False
        try:
            with conn.makefile('rb') as stream:
                while True:
                    header=stream.read(5)
                    if not header: return
                    if len(header)!=5 or not header.isdigit(): raise ValueError('Неверный заголовок длины')
                    length=int(header)
                    if not 2<=length<=99999: raise ValueError('Неверная длина события')
                    body=stream.read(length)
                    if len(body)!=length or not body.endswith(b'\n'): raise ValueError('Неполное событие')
                    try: event=json.loads(body)
                    except (ValueError,UnicodeError): continue
                    if not isinstance(event,dict): continue
                    # Only authenticated nDPId peers can mark readiness; first valid event is enough.
                    if not marked:
                        with self.guard:
                            atomic_json(READY,{'pid':os.getpid(),'peer':peer_pid,'time':time.time()})
                            self.active_peers[peer_pid]+=1; marked=True
                    flow=parse_flow(event,self.cfg)
                    if flow: self.enqueue(flow)
        except (OSError,ValueError) as e: LOG.warning('Соединение nDPId закрыто: %s',e)
        finally:
            if marked:
                with self.guard:
                    self.active_peers[peer_pid]-=1
                    if self.active_peers[peer_pid]<=0:
                        del self.active_peers[peer_pid]
                        try:
                            if read_json(READY,{}).get('peer')==peer_pid: READY.unlink(missing_ok=True)
                        except (OSError,ValueError,RuntimeError) as e: LOG.error('Не удалось обновить состояние подключения: %s',e)
            conn.close(); self.slots.release()


def notify_ready():
    address=os.environ.get('NOTIFY_SOCKET')
    if address:
        if address.startswith('@'): address='\0'+address[1:]
        with socket.socket(socket.AF_UNIX,socket.SOCK_DGRAM) as s: s.sendto(b'READY=1',address)


def trusted_peer(conn,uid):
    pid,peer_uid,_=struct.unpack('3i',conn.getsockopt(socket.SOL_SOCKET,socket.SO_PEERCRED,12))
    if peer_uid not in (0,uid): return None
    try: return pid if os.path.samefile(f'/proc/{pid}/exe',BIN) else None
    except OSError: return None


def listen():
    user=pwd.getpwnam('bitblocker-capture')
    secure_dir(RUN,0o750,user.pw_gid)
    if SOCK.exists() or SOCK.is_symlink():
        if not stat.S_ISSOCK(SOCK.lstat().st_mode): raise RuntimeError('Путь сокета занят посторонним объектом')
        SOCK.unlink()
    READY.unlink(missing_ok=True)
    cfg=config()
    with ctl_lock(): ensure_rules(cfg)
    collector=Collector(cfg)
    threading.Thread(target=collector.worker,daemon=True).start()
    with socket.socket(socket.AF_UNIX,socket.SOCK_STREAM) as srv:
        srv.bind(str(SOCK)); os.chown(SOCK,0,user.pw_gid); os.chmod(SOCK,0o660); srv.listen(MAX_CLIENTS)
        notify_ready(); LOG.info('Слушатель готов: %s',SOCK)
        while True:
            conn,_=srv.accept()
            peer=trusted_peer(conn,user.pw_uid)
            if not peer or not collector.slots.acquire(blocking=False): conn.close(); continue
            threading.Thread(target=collector.connection,args=(conn,peer),daemon=True).start()


def ready_now():
    try:
        listener=int(run(['systemctl','show','-p','MainPID','--value','bitblocker-listener.service']).stdout.strip())
        capture=int(run(['systemctl','show','-p','MainPID','--value','bitblocker-ndpid.service']).stdout.strip())
        data=read_json(READY,{})
        return listener>0 and capture>0 and data.get('pid')==listener and data.get('peer')==capture and os.path.samefile(f'/proc/{capture}/exe',BIN)
    except (OSError,ValueError,RuntimeError): return False


def main():
    os.umask(0o077); init_logging(); secure_dir(STATE)
    if len(sys.argv)>1 and sys.argv[1]=='--wait-ready':
        deadline=time.monotonic()+35
        while time.monotonic()<deadline:
            if ready_now(): return 0
            time.sleep(.25)
        raise RuntimeError('nDPId не подтвердил обмен событиями со слушателем')
    if len(sys.argv)>1 and sys.argv[1]=='--ensure-services':
        for unit in ('bitblocker-listener.service','bitblocker-ndpid.service'):
            if run(['systemctl','is-active','--quiet',unit],check=False).returncode:
                run(['systemctl','start',unit],timeout=160)
        if not ready_now(): run(['systemctl','restart','bitblocker-ndpid.service'],timeout=60)
        if not ready_now(): raise RuntimeError('Обмен nDPId не восстановлен')
        return 0
    if len(sys.argv)>1 and sys.argv[1]=='--ctl':
        cmd=sys.argv[2] if len(sys.argv)>2 else 'update'
        if cmd=='update':
            with file_lock(DHT_LOCK):
                cfg=config()
                refresh_dht(cfg)
            return 0
        with ctl_lock():
            if cmd=='exists':
                if not table_exists(): return 3
                table_objects(); return 0
            if cmd=='remove':
                if table_exists(): table_objects(); batch([f'delete table inet {TABLE}'],True)
                return 0
            cfg=config()
            if cmd=='restore-cache':
                ensure_rules(cfg); apply_dht(dht_entries(read_json(DHT_STATE,{'hosts':{},'legacy':legacy_dht()}))); return 0
            if cmd=='dht-status':
                if not table_exists(): return 1
                for v in (4,6):
                    if kernel_dht(v): return 0
                return 1
            if cmd in ('restore','ensure-rules','save-rules','configure'):
                ensure_rules(cfg)
                if cmd in ('restore','ensure-rules'): reconcile_dht_cache()
                return 0
            if cmd=='verify':
                if not table_exists(): raise RuntimeError('Таблица отсутствует')
                if read_json(SIGNATURE,{}) != {'desired':desired_hash(cfg),'actual':structural_hash(table_objects())}: raise RuntimeError('Правила не соответствуют конфигурации')
                reconcile_dht_cache(repair=False)
                return 0
            raise ValueError('Неизвестная команда '+cmd)
    listen()
    return 0


if __name__=='__main__':
    try: sys.exit(main())
    except (OSError,RuntimeError,ValueError,KeyError,subprocess.TimeoutExpired) as e:
        LOG.error('%s',e); sys.exit(1)
BB_RUNTIME_PY

cat > "$WORK_DIR/legacy.py" <<'BB_LEGACY_PY'
#!/usr/bin/env python3
"""Scoped migration of BitBlocker's old iptables/ipset rules; no global restore."""
import collections
import json
import ipaddress
import os
import pathlib
import re
import shlex
import shutil
import stat
import subprocess
import sys
import tempfile

OLD_SETS = set('bitblocker_src4 bitblocker_dst4 bitblocker_src6 bitblocker_dst6 bitblocker_dht4 bitblocker_dht6 BITBLOCKER-SRC4 BITBLOCKER-DST4 BITBLOCKER-SRC6 BITBLOCKER-DST6 BITBLOCKER-FLOW4 BITBLOCKER-FLOW6'.split())
CHAIN_NAMES = {'raw': {'BITBLOCKER'}, 'filter': {'BITBLOCKER', 'BITBLOCKER-DHT'}}
HOOKS = {'raw': {'PREROUTING','OUTPUT'}, 'filter': {'INPUT','OUTPUT','FORWARD'}}
MARKER='BitBlocker-DHT'; HEX=MARKER.encode().hex()


def run(args, data=None, check=True):
    p=subprocess.run(args,input=data,text=True,capture_output=True,timeout=60)
    if check and p.returncode: raise RuntimeError(f'{args[0]}: {p.stderr.strip()}')
    return p


def read_file(path):
    p=pathlib.Path(path)
    if not p.exists() and not p.is_symlink(): return None
    s=p.lstat()
    if not stat.S_ISREG(s.st_mode) or s.st_nlink!=1 or s.st_uid!=0 or s.st_mode & 0o022:
        raise RuntimeError(f'Небезопасный файл {p}')
    return p.read_text()


def atomic_file(path, content):
    path=pathlib.Path(path); original=read_file(path)
    if original==content: return
    fd,tmp=tempfile.mkstemp(prefix=path.name+'.',dir=path.parent); os.close(fd)
    try:
        if original is not None: run(['cp','-a','--',str(path),tmp])
        with open(tmp,'w') as f: f.write(content); f.flush(); os.fsync(f.fileno())
        os.replace(tmp,path)
    finally:
        if os.path.exists(tmp): os.unlink(tmp)


def save_json(path, obj):
    fd,tmp=tempfile.mkstemp(prefix=path.name+'.',dir=path.parent)
    try:
        with os.fdopen(fd,'w') as f: json.dump(obj,f); f.flush(); os.fsync(f.fileno())
        os.replace(tmp,path)
    finally:
        if os.path.exists(tmp): os.unlink(tmp)


def tokens(line):
    return shlex.split(line, comments=False) if line.startswith('-A ') else []


def old_chain_rule(table, t):
    names=CHAIN_NAMES.get(table,set())
    if not t: return False
    if t[1] in names: return True
    if len(t)==4 and t[1] in HOOKS.get(table,set()) and t[2]=='-j' and t[3] in names: return True
    # Do not silently remove references from other chains or rules using other matches.
    if any(v in OLD_SETS or v in names for v in t[2:]):
        raise RuntimeError('Неоднозначная ссылка на старый объект: '+shlex.join(t))
    return False


def split_save(text):
    table=None; result={}
    for line in text.splitlines():
        if line.startswith('*'): table=line[1:]; result.setdefault(table,[])
        elif line=='COMMIT': table=None
        elif table: result[table].append(line)
    return result


def strip_saved(text):
    table=None; out=[]
    for line in text.splitlines(keepends=True):
        raw=line.rstrip('\r\n')
        if raw.startswith('*'): table=raw[1:]
        if raw=='COMMIT': table=None
        if raw.startswith(':') and raw[1:].split()[0] in CHAIN_NAMES.get(table,set()): continue
        if old_chain_rule(table,tokens(raw)): continue
        out.append(line)
    return ''.join(out)


def strip_ufw(text):
    out=[]; removed=[]; active=False
    for line in text.splitlines(keepends=True):
        raw=line.rstrip('\r\n')
        if raw.startswith('### tuple ###'):
            active=MARKER in raw or HEX in raw.lower()
            if active: continue
        if active and (not raw.strip() or raw=='COMMIT'):
            active=False
        if active:
            t=tokens(raw)
            if t and re.fullmatch(r'ufw6?-user-(input|output|forward)',t[1]):
                removed.append(t); continue
            # Do not discard unrelated configuration in an unexpected tuple format.
            if raw.strip(): raise RuntimeError('Неизвестный формат старого блока UFW: '+raw)
        out.append(line)
    return ''.join(out),removed


def normalize_rule(t):
    """Normalize common xtables-save differences without ignoring substantive matches."""
    out=[]; proto=None; i=0
    aliases={'--source':'-s','--destination':'-d','--protocol':'-p','--jump':'-j','--source-port':'--sport','--destination-port':'--dport'}
    while i<len(t):
        x=aliases.get(t[i],t[i]); i+=1
        if x in ('-s','-d') and i<len(t):
            value=t[i]; i+=1
            try: value=str(ipaddress.ip_network(value,strict=False))
            except ValueError: pass
            out.extend((x,value)); continue
        if x=='-p' and i<len(t):
            proto=t[i].lower(); i+=1; out.extend((x,proto)); continue
        if x=='-m' and i<len(t) and t[i]==proto and proto in ('tcp','udp'):
            i+=1; continue
        out.append(x)
    return tuple(out)


def snapshot_live(family, ufw_rules):
    cmd='iptables' if family==4 else 'ip6tables'
    if not shutil.which(cmd+'-save'): return []
    text=run([cmd+'-save']).stdout
    result=[]
    for table,lines in split_save(text).items():
        chains=[line[1:].split()[0] for line in lines if line.startswith(':') and line[1:].split()[0] in CHAIN_NAMES.get(table,set())]
        own={c:[] for c in chains}; deletes=[]; indexes=collections.Counter(); counts=collections.Counter()
        candidate_rules={normalize_rule(t):t for t in ufw_rules} if table=='filter' else {}
        live_by_norm=collections.defaultdict(list)
        for line in lines:
            t=tokens(line)
            if not t: continue
            indexes[t[1]]+=1; counts[tuple(t)]+=1
            norm=normalize_rule(t)
            live_by_norm[norm].append((indexes[t[1]],t))
            if old_chain_rule(table,t):
                if t[1] in own: own[t[1]].append(t)
                else: deletes.append([indexes[t[1]],t])
        if table=='filter':
            for norm,t in candidate_rules.items():
                matches=live_by_norm.get(norm,[])
                if len(matches)>1: raise RuntimeError('Дублирующееся неоднозначное правило UFW '+shlex.join(t))
                if matches:
                    deletes.append(list(matches[0])); continue
                if any(tokens(x) and tokens(x)[1]==t[1] for x in lines):
                    # If the kernel recognizes a rule but we cannot map it unambiguously to
                    # a saved position, abort instead of silently leaving old DROP rules live.
                    probe=run([cmd,'-w','10','-t','filter','-C',*t[1:]],check=False)
                    if probe.returncode==0: raise RuntimeError('Неоднозначное соответствие активного UFW-правила '+shlex.join(t))
                    if probe.returncode not in (0,1): raise RuntimeError('Не удалось проверить UFW: '+probe.stderr.strip())
        if own or deletes: result.append({'cmd':cmd,'table':table,'chains':own,'deletes':deletes})
    return result


def apply_restore(cmd,table,lines):
    if not lines: return
    # xtables-restore parses its own double quotes; preserve original values safely.
    def quote(s):
        if re.fullmatch(r'[A-Za-z0-9_./,:!+@%=-]+',s): return s
        return '"'+s.replace('\\','\\\\').replace('"','\\"')+'"'
    text='*'+table+'\n'+'\n'.join(' '.join(quote(x) for x in line) if isinstance(line,list) else line for line in lines)+'\nCOMMIT\n'
    run([cmd+'-restore','--wait','10','--noflush','--test'],text)
    run([cmd+'-restore','--wait','10','--noflush'],text)


def build_plan(path, allow):
    plan={'files':{},'live':[],'applied':[]}
    ufw={4:[],6:[]}
    for v in (4,6):
        p=f'/etc/ufw/user{"6" if v==6 else ""}.rules'
        text=read_file(p)
        if text is not None:
            new,ufw[v]=strip_ufw(text)
            if new!=text: plan['files'][p]=[text,new]
        p=f'/etc/iptables/rules.v{v}'
        text=read_file(p)
        if text is not None:
            new=strip_saved(text)
            if new!=text: plan['files'][p]=[text,new]
    p='/etc/iptables/ipsets'; text=read_file(p)
    if text is not None:
        new=''.join(line for line in text.splitlines(keepends=True) if not (len(line.split())>=2 and line.split()[0] in ('create','add') and line.split()[1] in OLD_SETS))
        if new!=text: plan['files'][p]=[text,new]
    for v in (4,6): plan['live'].extend(snapshot_live(v,ufw[v]))
    if not allow and (plan['files'] or plan['live']): raise RuntimeError('Найдены старые имена BitBlocker без подтверждённой установки; правила не изменены')
    save_json(path,plan)


def apply(path):
    plan=json.loads(path.read_text())
    for i,rec in enumerate(plan['live']):
        current=[tokens(line) for line in split_save(run([rec['cmd']+'-save']).stdout).get(rec['table'],[]) if line.startswith('-A ')]
        # Recheck owned contents after staging, since another manager may have reloaded the firewall.
        for chain,original in rec['chains'].items():
            if [t for t in current if t[1]==chain]!=original: raise RuntimeError('Старая цепочка изменилась во время установки: '+chain)
        wanted=collections.Counter(tuple(t) for _,t in rec['deletes']); found=collections.Counter(tuple(t) for t in current)
        if any(found[t]!=count for t,count in wanted.items()): raise RuntimeError('Старые переходы изменились во время установки')
        indexes=collections.Counter(); positions=[]
        for t in current:
            indexes[t[1]]+=1
            if tuple(t) in wanted: positions.append([indexes[t[1]],t])
        rec['deletes']=positions
        lines=[['-D',*t[1:]] for _,t in rec['deletes']]
        lines.extend([['-F',c] for c in rec['chains']]); lines.extend([['-X',c] for c in rec['chains']])
        # Journal intent before applying; rollback checks actual state before modifying it.
        plan['applied'].append(['live',i]); save_json(path,plan)
        apply_restore(rec['cmd'],rec['table'],lines)
    for file,(old,new) in plan['files'].items():
        if read_file(file)!=old: raise RuntimeError('Файл изменился параллельно: '+file)
        plan['applied'].append(['file',file]); save_json(path,plan)
        atomic_file(file,new)


def rollback(path):
    if not path.exists(): return
    plan=json.loads(path.read_text()); errors=[]
    for kind,key in reversed(plan['applied']):
        try:
            if kind=='file':
                old,new=plan['files'][key]; current=read_file(key)
                if current==new: atomic_file(key,old)
                elif current!=old: raise RuntimeError('Файл был изменён другим процессом: '+key)
                continue
            rec=plan['live'][key]; cmd,table=rec['cmd'],rec['table']
            lines=split_save(run([cmd+'-save']).stdout).get(table,[])
            existing={x[1:].split()[0] for x in lines if x.startswith(':')}
            current=[tokens(x) for x in lines if x.startswith('-A ')]
            ops=[]; restored_rules=[]
            for c,rules in rec['chains'].items():
                if c not in existing: ops.append(':'+c+' - [0:0]'); restored_rules.extend(rules)
                elif [t for t in current if t[1]==c]!=rules: raise RuntimeError('Цепочка изменена другим процессом: '+c)
            ops.extend(restored_rules)
            present=collections.Counter(tuple(t) for t in current)
            wanted=collections.Counter()
            for pos,t in sorted(rec['deletes'],key=lambda x:x[0]):
                k=tuple(t); wanted[k]+=1
                if present[k]<wanted[k]:
                    # Restore only the removed exact rule and its previous relative position.
                    count=sum(1 for x in current if x[1]==t[1]); pos=min(pos,count+1)
                    ops.append(['-I',t[1],str(pos),*t[2:]]); current.append(t); present[k]+=1
            apply_restore(cmd,table,ops)
        except Exception as e: errors.append(str(e))
    if errors: raise RuntimeError('; '.join(errors))


def cleanup_sets():
    if not shutil.which('ipset'): return
    sets=set(run(['ipset','list','-n']).stdout.splitlines())
    errors=[]
    for name in sorted(sets & OLD_SETS):
        p=run(['ipset','destroy',name],check=False)
        if p.returncode: errors.append(name+': '+p.stderr.strip())
    if errors: raise RuntimeError('Не удалось удалить неиспользуемые старые наборы: '+'; '.join(errors))


def main():
    cmd=sys.argv[1]; path=pathlib.Path(sys.argv[2]) if len(sys.argv)>2 else None
    if cmd=='plan': build_plan(path,sys.argv[3]=='1')
    elif cmd=='apply': apply(path)
    elif cmd=='rollback': rollback(path)
    elif cmd=='cleanup': cleanup_sets()
    elif cmd=='verify':
        # Read-only verification of live and persisted legacy references.
        with tempfile.TemporaryDirectory() as d:
            p=pathlib.Path(d)/'check.json'; build_plan(p,True); plan=json.loads(p.read_text())
            if plan['files'] or plan['live']: raise RuntimeError('Остались старые правила BitBlocker')
    else: raise ValueError('Неизвестная команда')

if __name__=='__main__':
    try: main()
    except (OSError,ValueError,RuntimeError,subprocess.TimeoutExpired) as e: print(e,file=sys.stderr); sys.exit(1)
BB_LEGACY_PY

# Экран установки.
if [[ -t 1 && ${TERM:-dumb} != dumb && -z ${NO_COLOR+x} ]]; then
    printf '\033[1;36m%s\n%s\033[0m\n%s\n\033[1;36m%s\033[0m\n\n' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' 'BitBlockerInstaller' 'Фильтрация BitTorrent-потоков' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
else
    printf '%s\n' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' 'BitBlockerInstaller' 'Фильтрация BitTorrent-потоков' '━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━' ''
fi
printf '%s\n' '  1. Установить / обновить' '  2. Удалить' '  0. Выход'
if [[ ${1:-} == --uninstall && $# == 1 ]]; then ACTION_CHOICE=2
elif [[ $# == 0 ]]; then read -r -p 'Выберите действие [0–2]: ' ACTION_CHOICE || die 'Ввод завершён'
else die 'Использование: BitBlockerInstaller.sh [--uninstall]'; fi

case "$ACTION_CHOICE" in
    0) exit 0 ;;
    2)
        for cmd in python3 ip; do command -v "$cmd" >/dev/null || die "Не найдена команда $cmd"; done
        uninstall_bitblocker
        exit $?
        ;;
    1) ;;
    *) err "Неверный выбор. Выход."; exit 1 ;;
esac
missing_deps=()
command -v python3 >/dev/null || missing_deps+=(python3)
command -v ip >/dev/null || missing_deps+=(iproute2)
if ((${#missing_deps[@]})); then
    log 'Установка недостающих зависимостей...'
    DEBIAN_FRONTEND=noninteractive apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${missing_deps[@]}" || die 'Не удалось установить системные зависимости'
fi
for cmd in python3 ip; do command -v "$cmd" >/dev/null || die "Не найдена команда $cmd"; done
echo

echo -e "${BOLD}Конфигурация BitBlocker${NC}"
echo
echo -e "BitBlocker работает на базе ${BOLD}nDPId${NC} (userspace DPI, без кастомного ядерного"
echo -e "модуля): nDPId захватывает трафик на интерфейсе и классифицирует потоки через nDPI,"
echo -e "а слушатель BitBlocker разбирает его JSON-события и точечно блокирует обнаруженные"
echo -e "BitTorrent-потоки через отдельную таблицу nftables с полным ключом соединения и автоматическим"
echo -e "удалением записей по TTL. Известные DHT-бутстрап ноды блокируются отдельными наборами nftables"
echo -e "(список IP обновляется раз в 30 минут)."
echo

# ------------------------------------------------------------
# Определяем, есть ли предыдущая установка и какие у неё настройки
# ------------------------------------------------------------
PREV_FW_MODE=""
PREV_DHT_PORT_MODE=""
PREV_PORTS_INPUT=""
PREV_IFACE=""
LEGACY=0

if [ -f "$CONF" ]; then
    safe_file "$CONF" || die "Небезопасный конфиг $CONF"
    prev_value() {
        python3 - "$CONF" "$1" <<'PY_PREV'
import shlex,sys
for line in open(sys.argv[1]):
    key,sep,value=line.strip().partition('=')
    if sep and key==sys.argv[2]:
        fields=shlex.split(value,comments=True)
        if len(fields)>1: sys.exit(1)
        print(fields[0] if fields else '')
        break
PY_PREV
    }
    PREV_FW_MODE=$(prev_value FW_MODE) || die 'Ошибка старого конфига'
    PREV_DHT_PORT_MODE=$(prev_value DHT_PORT_MODE) || die 'Ошибка старого конфига'
    PREV_PORTS_INPUT=$(prev_value PORTS_INPUT) || die 'Ошибка старого конфига'
    PREV_IFACE=$(prev_value IFACE) || die 'Ошибка старого конфига' 
    warn "Найдена установка BitBlocker (режим: ${PREV_FW_MODE:-неизвестен}). Будет обновление."
elif [ -f "$OLD_DHT" ] || [ -f "$NDPID_SERVICE" ] || [ -f "$LISTENER" ]; then
    LEGACY=1
    if [ -f "$OLD_DHT" ]; then
        PREV_FW_MODE=$(grep -oP '(?<=^FW_MODE=")[^"]*' "$OLD_DHT" 2>/dev/null)
        PREV_DHT_PORT_MODE=$(grep -oP '(?<=^DHT_PORT_MODE=")[^"]*' "$OLD_DHT" 2>/dev/null)
        PREV_PORTS_INPUT=$(grep -oP '(?<=^PORTS_INPUT=")[^"]*' "$OLD_DHT" 2>/dev/null)
    fi
    warn "Найдена старая установка BitBlocker (наборы BITBLOCKER-*, режим: ${PREV_FW_MODE:-неизвестен}). Выполню миграцию."
fi
if [ -z "$PREV_IFACE" ] && [ -f "$NDPID_SERVICE" ]; then
    PREV_IFACE=$(grep -oP '(?<=-i )\S+' "$NDPID_SERVICE" 2>/dev/null | head -1)
fi
[ -n "$PREV_FW_MODE" ] && echo -e "  Текущий файрвол:      $PREV_FW_MODE"
[ -n "$PREV_DHT_PORT_MODE" ] && echo -e "  Текущий режим портов:  $PREV_DHT_PORT_MODE"
[ -n "$PREV_PORTS_INPUT" ] && echo -e "  Текущие порты:         $PREV_PORTS_INPUT"
[ -n "$PREV_IFACE" ] && echo -e "  Текущий интерфейс:     $PREV_IFACE"
if [ -n "$PREV_FW_MODE" ]; then
    warn "При переустановке можно оставить значения без изменений (Enter) или задать новые."
fi
echo

printf 'Блокировка выполняется через nftables.\n\n  1. UFW\n  2. iptables\n\n'
if [ -n "$PREV_FW_MODE" ]; then
    read -r -p "Выберите основной файрвол [1–2, Enter = $([ "$PREV_FW_MODE" = ufw ] && printf 1 || printf 2)]: " FW_CHOICE || die 'Ввод завершён'
    if [ -z "$FW_CHOICE" ]; then
        case "$PREV_FW_MODE" in
            ufw) FW_CHOICE=1 ;;
            iptables) FW_CHOICE=2 ;;
        esac
    fi
else
    read -r -p 'Выберите основной файрвол [1–2]: ' FW_CHOICE || die 'Ввод завершён'
fi

case "$FW_CHOICE" in
    1) FW_MODE="ufw" ;;
    2) FW_MODE="iptables" ;;
    *) err "Неверный выбор. Выход."; exit 1 ;;
esac

echo
echo -e "${B_CYAN}Выберите, какой трафик nDPId должен анализировать:${NC}"
echo -e "1) По конкретным портам — nDPId захватывает только пакеты на заданных портах/диапазоне"
echo -e "2) По всем портам — nDPId анализирует весь трафик на интерфейсе"
echo -e "3) По всем портам, кроме указанных"
if [ -n "$PREV_DHT_PORT_MODE" ]; then
    read -r -p "Ваш выбор [1-3] (Enter — оставить текущий: $PREV_DHT_PORT_MODE): " BLOCK_CHOICE || die 'Ввод завершён'
    if [ -z "$BLOCK_CHOICE" ]; then
        case "$PREV_DHT_PORT_MODE" in
            only) BLOCK_CHOICE=1 ;;
            all) BLOCK_CHOICE=2 ;;
            except) BLOCK_CHOICE=3 ;;
        esac
    fi
else
    read -r -p 'Ваш выбор [1-3]: ' BLOCK_CHOICE || die 'Ввод завершён'
fi

# Фильтр на уровне захвата пакетов (libpcap), не самой DPI-проверки
bpf_clauses() {
    local input clause list="" t
    local -a tokens
    input=$(echo "$1" | tr -d ' ')
    IFS=',' read -ra tokens <<< "$input"
    for t in "${tokens[@]}"; do
        [ -z "$t" ] && continue
        if [[ "$t" == *-* ]]; then
            clause="portrange $t"
        else
            clause="port $t"
        fi
        if [ -z "$list" ]; then
            list="$clause"
        else
            list="$list or $clause"
        fi
    done
    echo "$list"
}

# Проверка списка портов: числа 1-65535, диапазоны по возрастанию, не больше 15 позиций
# (лимит multiport в iptables: диапазон занимает две позиции).
validate_ports() {
    local in t lo hi slots=0 normalized=""
    local -a toks
    in=$(echo "$1" | tr -d ' ')
    [[ "$in" =~ ^[0-9]+(-[0-9]+)?(,[0-9]+(-[0-9]+)?)*$ ]] || return 1
    IFS=',' read -ra toks <<< "$in"
    for t in "${toks[@]}"; do
        if [[ "$t" == *-* ]]; then
            lo=${t%-*}; hi=${t#*-}; slots=$((slots + 2))
        else
            lo=$t; hi=$t; slots=$((slots + 1))
        fi
        [[ ${#lo} -le 5 && ${#hi} -le 5 ]] || return 1
        (( 10#$lo >= 1 && 10#$hi <= 65535 && 10#$lo <= 10#$hi )) || return 1
        lo=$((10#$lo)); hi=$((10#$hi))
        if [ "$lo" = "$hi" ]; then t="$lo"; else t="$lo-$hi"; fi
        normalized+="${normalized:+,}$t"
    done
    [ "$slots" -le 15 ] || return 2
    PORTS_NORM="$normalized"
    return 0
}

ask_ports() {  # приглашение, значение по умолчанию
    local reply
    if [ -n "$PREV_PORTS_INPUT" ]; then
        read -r -p "$1 (Enter — оставить текущие: $PREV_PORTS_INPUT): " reply || die 'Ввод завершён'
        reply="${reply:-$PREV_PORTS_INPUT}"
    elif [ -n "$2" ]; then
        read -r -p "$1 [по умолчанию $2]: " reply || die 'Ввод завершён'
        reply="${reply:-$2}"
    else
        read -r -p "$1: " reply || die 'Ввод завершён'
    fi
    if [ -z "$reply" ]; then
        err "Нужно указать хотя бы один порт."
        exit 1
    fi
    validate_ports "$reply"
    case $? in
        0) ;;
        2) err "Слишком много портов: в iptables допускается не больше 15 позиций (диапазон считается за две)."; exit 1 ;;
        *) err "Неверный формат портов: $reply"; exit 1 ;;
    esac
    PORTS_INPUT="$PORTS_NORM"
}

BPF_FILTER=""
DHT_PORT_MODE="all"
DHT_PORTS=""
PORTS_INPUT=""
case "$BLOCK_CHOICE" in
    1)
        echo
        echo -e "${B_CYAN}Укажите порты. Поддерживаются:${NC}"
        echo -e "  - диапазон:        6881-6889"
        echo -e "  - список через запятую: 6881,6969,51413"
        echo -e "  - смешанный вариант:    6881-6889,51413,6969"
        ask_ports "Порты" "6881-6889"
        BPF_FILTER="(tcp or udp) and ($(bpf_clauses "$PORTS_INPUT"))"
        DHT_PORT_MODE="only"
        DHT_PORTS=$(echo "$PORTS_INPUT" | sed 's/-/:/g')
        ;;
    2)
        BPF_FILTER=""
        DHT_PORT_MODE="all"
        ;;
    3)
        echo
        echo -e "${B_CYAN}Укажите порты для исключения из анализа:${NC}"
        echo -e "  - диапазон:        6881-6889"
        echo -e "  - список через запятую: 6881,6969,51413"
        echo -e "  - смешанный вариант:    6881-6889,51413,6969"
        ask_ports "Порты для исключения" ""
        BPF_FILTER="not ($(bpf_clauses "$PORTS_INPUT"))"
        DHT_PORT_MODE="except"
        DHT_PORTS=$(echo "$PORTS_INPUT" | sed 's/-/:/g')
        ;;
    *) err "Неверный выбор. Выход."; exit 1 ;;
esac

echo
DETECTED_IFACE=$(ip -4 route list default 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1);exit}}')
[ -n "$DETECTED_IFACE" ] || DETECTED_IFACE=$(ip -6 route list default 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1);exit}}')
SUGGESTED_IFACE="${PREV_IFACE:-$DETECTED_IFACE}"
if [ -n "$SUGGESTED_IFACE" ]; then
    read -r -p "Интерфейс для анализа трафика (Enter — $SUGGESTED_IFACE): " IFACE_INPUT || die 'Ввод завершён'
    IFACE="${IFACE_INPUT:-$SUGGESTED_IFACE}"
else
    err "Не удалось автоматически определить интерфейс с маршрутом по умолчанию."
    read -r -p 'Укажите интерфейс вручную (например eth0): ' IFACE || die 'Ввод завершён'
    if [ -z "$IFACE" ]; then
        err "Интерфейс не указан. Выход."
        exit 1
    fi
fi
if [[ ! "$IFACE" =~ ^[A-Za-z0-9_.:@-]+$ ]]; then
    err "Недопустимое имя интерфейса: $IFACE"
    exit 1
fi
ok "Интерфейс для анализа трафика: ${IFACE}"

set -e
# Do not install or activate another firewall; the new table has its own boot service.
if [[ ! "$IFACE" =~ ^[A-Za-z0-9_.:@-]{1,15}$ ]] || [[ "$IFACE" == -* ]] || ! ip link show dev "$IFACE" >/dev/null 2>&1; then
    die "Интерфейс $IFACE не существует или недопустим."
fi
if [ -n "$NDPID_REF" ] && { [[ "$NDPID_REF" == -* ]] || [[ ! "$NDPID_REF" =~ ^[A-Za-z0-9._/-]+$ ]]; }; then die 'Некорректный NDPID_REF'; fi
prepare_backup
snapshot_nft
if [ "$NFT_PREEXIST" = 1 ] && ! grep -q 'bitblocker_v2' "$LISTENER" 2>/dev/null; then die 'Нет совместимой предыдущей установки для отката'; fi

export DEBIAN_FRONTEND=noninteractive
# In particular, prevent the distribution's generic nftables.service from starting
# its default `flush ruleset` configuration while installing the CLI.
if ! command -v nft >/dev/null; then
    if systemctl is-active --quiet nftables.service; then die 'nftables.service активен, но nft отсутствует'; fi
    NFT_ENABLE_BEFORE=$(systemctl is-enabled nftables.service 2>/dev/null || :)
    case "$NFT_ENABLE_BEFORE" in
        masked|masked-runtime) ;;
        *) systemctl mask --runtime nftables.service || die 'Не удалось защитить существующий firewall от автозапуска nftables.service'; MASKED_NFT=1 ;;
    esac
    [ "$(systemctl show -p LoadState --value nftables.service 2>/dev/null)" = masked ] || die 'Не удалось подтвердить временную защиту nftables.service'
    apt-get update -qq && apt-get install -y --no-install-recommends -qq nftables || die 'Не удалось установить nftables'
    if [ "$MASKED_NFT" = 1 ]; then
        case "$NFT_ENABLE_BEFORE" in enabled|enabled-runtime) ;; *) systemctl disable nftables.service >/dev/null 2>&1 || die 'Не удалось сохранить прежнее состояние nftables.service';; esac
        systemctl unmask --runtime nftables.service || die 'Не удалось снять временную маску nftables.service'
        MASKED_NFT=0
    fi
fi
if ! command -v logrotate >/dev/null; then apt-get update -qq && apt-get install -y --no-install-recommends -qq logrotate || die 'Не удалось установить logrotate'; fi
if has_installation && ! grep -q 'bitblocker_v2' "$LISTENER" 2>/dev/null; then
    for c in ipset iptables-save ip6tables-save iptables-restore ip6tables-restore; do command -v "$c" >/dev/null || die "Для миграции старых правил нужна команда $c"; done
fi
for c in nft python3 ip flock; do command -v "$c" >/dev/null || die "Не найдена команда $c"; done
# A missing nft userspace tool at entry is not allowed to hide an existing table.
snapshot_nft
if [ "$NFT_PREEXIST" = 1 ] && ! grep -q 'bitblocker_v2' "$LISTENER" 2>/dev/null; then die 'Обнаружена чужая или неизвестная таблица BitBlocker'; fi

binary_help() { timeout 10 "$1" -h 2>&1 || :; }
valid_binary() {
    local binary=$1 help
    [ -x "$binary" ] || return 1
    help=$(binary_help "$binary")
    [[ "$help" == *Usage* ]] || return 1
    for flag in i c u g; do
        grep -Eq "(^|[[:space:][:punct:]])-${flag}([[:space:][:punct:]]|$)" <<< "$help" || return 1
    done
    if [ -n "$BPF_FILTER" ]; then grep -Eq '(^|[[:space:][:punct:]])-B([[:space:][:punct:]]|$)' <<< "$help" || return 1; fi
    ! grep -qiE 'error while loading shared libraries|segmentation fault' <<< "$help"
}
INSTALLED_COMMIT=""
REF_LABEL="$NDPID_REF"
if [ -f "$CONF" ]; then [ -n "$REF_LABEL" ] || REF_LABEL=$(prev_value NDPID_REF); INSTALLED_COMMIT=$(sed -nE "s/^NDPID_COMMIT='?([0-9a-f]{40})'?$/\1/p" "$CONF" | head -n1); fi
BUILD=1
if valid_binary "$NDPID_BIN"; then
    if [ -z "$NDPID_REF" ]; then BUILD=0
    elif [[ "$NDPID_REF" =~ ^[0-9a-fA-F]{7,40}$ ]] && [ -n "$INSTALLED_COMMIT" ] && [[ "$INSTALLED_COMMIT" == "${NDPID_REF,,}"* ]]; then BUILD=0
    fi
fi
BUILT_REF="$INSTALLED_COMMIT"
STAGED_BIN="$NDPID_BIN"
if [ "$BUILD" = 1 ]; then
    log 'Подготовка зависимостей для сборки nDPId...'
    BASE_PKGS=(build-essential git cmake gettext flex bison libtool autoconf automake pkg-config libpcap-dev libjson-c-dev libnuma-dev libpcre2-dev libmaxminddb-dev librrd-dev)
    apt-get update -qq && apt-get install -y --no-install-recommends -qq "${BASE_PKGS[@]}" || die 'Не удалось установить зависимости сборки'
    # Resolve tags/branches and arbitrary commits without replacing the active binary.
    SRC="$WORK_DIR/source"
    run_with_progress 'Клонирование nDPId' git clone --no-checkout "$NDPID_REPO" "$SRC" || die 'Клонирование не удалось'
    if [ -n "$NDPID_REF" ]; then
        RESOLVED=$(git -C "$SRC" rev-parse --verify "refs/tags/$NDPID_REF^{commit}" 2>/dev/null || git -C "$SRC" rev-parse --verify "refs/remotes/origin/$NDPID_REF^{commit}" 2>/dev/null || git -C "$SRC" rev-parse --verify "$NDPID_REF^{commit}" 2>/dev/null || :)
        if [ -z "$RESOLVED" ]; then
            git -C "$SRC" fetch origin "$NDPID_REF" || die 'Не удалось получить запрошенный коммит'
            RESOLVED=$(git -C "$SRC" rev-parse --verify 'FETCH_HEAD^{commit}') || die 'Не удалось разрешить NDPID_REF'
        fi
    else
        RESOLVED=$(git -C "$SRC" rev-parse --verify 'HEAD^{commit}') || die 'Не удалось определить HEAD'
    fi
    BUILT_REF="$RESOLVED"
    if [ "$BUILT_REF" = "$INSTALLED_COMMIT" ] && valid_binary "$NDPID_BIN"; then
        ok "Установленный nDPId уже соответствует $BUILT_REF."
    else
        git -C "$SRC" checkout --detach "$RESOLVED" || die 'Не удалось переключить исходник'
        run_with_progress 'Загрузка submodule libnDPI' git -C "$SRC" submodule update --init --recursive || die 'Не удалось загрузить submodule'
        JOBS=$(nproc); RAM_MB=$(awk '/^MemAvailable:/{print int($2/1024); exit}' /proc/meminfo)
        [[ "$RAM_MB" =~ ^[0-9]+$ ]] || RAM_MB=512
        MEM_JOBS=$(( RAM_MB / 700 )); [ "$MEM_JOBS" -ge 1 ] || MEM_JOBS=1
        [ "$JOBS" -le "$MEM_JOBS" ] || JOBS=$MEM_JOBS
        [ "$JOBS" -le 8 ] || JOBS=8
        log "Сборка: $JOBS параллельных задач (доступная RAM: ${RAM_MB} МБ)."
        run_with_progress 'Настройка cmake' cmake -S "$SRC" -B "$SRC/build" -DBUILD_NDPI=ON -DBUILD_EXAMPLES=OFF || die 'Ошибка cmake'
        run_with_progress 'Сборка nDPId' cmake --build "$SRC/build" --parallel "$JOBS" || die 'Ошибка сборки'
        BUILT_BIN=$(find "$SRC/build" -maxdepth 3 -type f -name nDPId -perm -u+x -print -quit)
        [ -n "$BUILT_BIN" ] || die 'Бинарник nDPId не найден'
        STAGED_BIN="$WORK_DIR/ndpid"
        install -m 0755 "$BUILT_BIN" "$STAGED_BIN" || die 'Не удалось подготовить бинарник'
        valid_binary "$STAGED_BIN" || die 'Собранный бинарник не проходит проверку справки и необходимых параметров'
    fi
else
    ok "Используется действующий бинарник nDPId (${BUILT_REF:-версия неизвестна})."
fi

BPF_ARG=""
if [ -n "$BPF_FILTER" ]; then
    valid_binary "$STAGED_BIN" || die 'Выбранный BPF-фильтр не поддерживается бинарником. Прежняя установка не изменена.'
    BPF_ARG="-B \"$BPF_FILTER\""
fi
# Protect the capture socket from all users except the dedicated capture identity and root.
if ! id bitblocker-capture >/dev/null 2>&1; then
    created_group=0
    if getent group bitblocker-capture >/dev/null; then
        useradd --system -g bitblocker-capture --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin bitblocker-capture || die 'Не удалось создать пользователя захвата'
    else
        useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin bitblocker-capture || die 'Не удалось создать пользователя захвата'
        created_group=1
    fi
    printf '%s\t%s\t%s\n' "$(id -u bitblocker-capture)" "$(id -g bitblocker-capture)" "$created_group" > "$WORK_DIR/capture-record" || die 'Не удалось подготовить реестр учётной записи'
    atomic_write "$WORK_DIR/capture-record" "$CAPTURE_RECORD" 0600 || die 'Не удалось сохранить реестр учётной записи'
fi
CAPTURE_UID=$(id -u bitblocker-capture)
CAPTURE_GROUP=$(id -gn bitblocker-capture)
[[ "$CAPTURE_GROUP" =~ ^[A-Za-z0-9_.-]+$ && "$CAPTURE_GROUP" != -* ]] || die 'Недопустимое имя группы захвата'
[ "$CAPTURE_UID" -gt 0 ] || die 'Недопустимый UID пользователя захвата'
getent passwd bitblocker-capture | awk -F: '$1=="bitblocker-capture" && ($7=="/usr/sbin/nologin" || $7=="/sbin/nologin" || $7=="/bin/false"){found=1} END{exit !found}' || die 'Учётная запись захвата не является системной'
# Config data is deliberately not evaluated by the new runtime.
{
    echo '# Конфигурация BitBlocker. Файрвол остальных сервисов не изменяется.'
    printf "FW_MODE='%s'\nDHT_PORT_MODE='%s'\nDHT_PORTS='%s'\nPORTS_INPUT='%s'\nIFACE='%s'\nNDPID_REF='%s'\nNDPID_COMMIT='%s'\n" "$FW_MODE" "$DHT_PORT_MODE" "$DHT_PORTS" "$PORTS_INPUT" "$IFACE" "$REF_LABEL" "$BUILT_REF"
} > "$WORK_DIR/config" || die 'Не удалось подготовить конфиг'
chmod 600 "$WORK_DIR/config"
cat > "$WORK_DIR/ctl" <<'CTL_EOF'
#!/bin/bash
exec /usr/bin/python3 /usr/local/bin/bitblocker-listener.py --ctl "$@"
CTL_EOF
cat > "$WORK_DIR/logrotate" <<EOF_LOGROTATE
$LOG_FILE {
    daily
    rotate 7
    missingok
    notifempty
    compress
    delaycompress
    create 0600 root root
}
EOF_LOGROTATE
cat > "$WORK_DIR/bitblocker-ipset.service" <<EOF_UNIT
[Unit]
Description=Restore isolated BitBlocker nftables rules
DefaultDependencies=no
After=local-fs.target nftables.service
Before=network-pre.target ufw.service netfilter-persistent.service iptables.service ip6tables.service shutdown.target
Wants=network-pre.target
Conflicts=shutdown.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$CTL restore
TimeoutStartSec=150

[Install]
WantedBy=multi-user.target
EOF_UNIT
cat > "$WORK_DIR/bitblocker-listener.service" <<EOF_UNIT
[Unit]
Description=BitBlocker JSON collector and exact flow blocker
After=network.target bitblocker-ipset.service
Requires=bitblocker-ipset.service

[Service]
Type=notify
NotifyAccess=main
ExecStart=/usr/bin/python3 $LISTENER
RuntimeDirectory=bitblocker
RuntimeDirectoryMode=0750
Restart=always
RestartSec=2
TimeoutStartSec=150
UMask=0077

[Install]
WantedBy=multi-user.target
EOF_UNIT
cat > "$WORK_DIR/bitblocker-ndpid.service" <<EOF_UNIT
[Unit]
Description=BitBlocker nDPId capture and classification
After=network.target bitblocker-listener.service
Requires=bitblocker-listener.service
PartOf=bitblocker-listener.service

[Service]
Type=simple
ExecStart=$NDPID_BIN -l -c $SOCK_PATH -i $IFACE -u bitblocker-capture -g $CAPTURE_GROUP $BPF_ARG
ExecStartPost=/usr/bin/python3 $LISTENER --wait-ready
Restart=always
RestartSec=2
TimeoutStartSec=50

[Install]
WantedBy=multi-user.target
EOF_UNIT
cat > "$WORK_DIR/bitblocker-dht-block.service" <<EOF_UNIT
[Unit]
Description=Refresh BitBlocker DHT bootstrap addresses
After=network-online.target bitblocker-ipset.service
Wants=network-online.target
Requires=bitblocker-ipset.service

[Service]
Type=oneshot
ExecStart=$CTL update
TimeoutStartSec=180
EOF_UNIT
cat > "$WORK_DIR/bitblocker-dht-block.timer" <<'EOF_UNIT'
[Unit]
Description=Refresh BitBlocker DHT every 30 minutes

[Timer]
OnBootSec=1min
OnUnitActiveSec=30min

[Install]
WantedBy=timers.target
EOF_UNIT
cat > "$WORK_DIR/bitblocker-rules-check.service" <<EOF_UNIT
[Unit]
Description=Verify and repair isolated BitBlocker rules
After=bitblocker-ipset.service
Requires=bitblocker-ipset.service

[Service]
Type=oneshot
ExecStart=$CTL ensure-rules
ExecStartPost=/usr/bin/python3 $LISTENER --ensure-services
TimeoutStartSec=420
EOF_UNIT
cat > "$WORK_DIR/bitblocker-rules-check.timer" <<'EOF_UNIT'
[Unit]
Description=Periodic light check of BitBlocker rules

[Timer]
OnBootSec=2min
OnUnitActiveSec=2min

[Install]
WantedBy=timers.target
EOF_UNIT
python3 -m py_compile "$WORK_DIR/runtime.py" "$WORK_DIR/legacy.py" || die 'Ошибка синтаксиса Python'
bash -n "$WORK_DIR/ctl" || die 'Ошибка синтаксиса управляющего скрипта'
# Validate new rule construction against the actual installed nft/kernel before disrupting services.
python3 - "$WORK_DIR/runtime.py" "$WORK_DIR/config" <<'PYCHECK'
import importlib.util, pathlib, sys
spec=importlib.util.spec_from_file_location('bb',sys.argv[1]); m=importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
cfg=m.config(pathlib.Path(sys.argv[2]))
# Test under a unique temporary table name; nft --check never commits it.
m.TABLE='bitblocker_preflight_'+str(__import__('os').getpid())
m.nft('-c','-f','-',data='\n'.join(m.create_lines(cfg))+'\n')
PYCHECK
[ "$?" -eq 0 ] || die 'Ядро или nftables не поддерживает точную схему потоков; прежние службы сохранены'

# Everything needed is staged. Stop old workers before the migration and take the shared lock.
TRANSACTION=1
stop_units || die 'Не удалось остановить старые службы BitBlocker'
acquire_runtime_lock || die 'Не удалось получить блокировку управляющего скрипта'
ALLOW_LEGACY=0; has_installation && ALLOW_LEGACY=1
python3 "$WORK_DIR/legacy.py" plan "$BACKUP_DIR/migration.json" "$ALLOW_LEGACY" || die 'Не удалось подготовить безопасную миграцию старых правил'
# Snapshot current DHT contents, after stopping the previous timer; never reconstruct lost flow pairs.
if [ "$ALLOW_LEGACY" = 1 ] && command -v ipset >/dev/null; then
    : > "$WORK_DIR/legacy-dht"
    names=$(ipset list -n) || die 'Не удалось прочитать старые ipset'
    for name in $OLD_SETS $NEW_SETS; do
        if grep -qxF "$name" <<< "$names"; then ipset save "$name" > "$BACKUP_DIR/ipset-final-$name.save" || die "Не удалось сохранить $name перед миграцией"; fi
    done
    for name in bitblocker_dht4 bitblocker_dht6; do
        if grep -qxF "$name" <<< "$names"; then ipset save "$name" >> "$WORK_DIR/legacy-dht" || die 'Не удалось сохранить старый список DHT'; fi
    done
    if [ -s "$WORK_DIR/legacy-dht" ] && [ ! -f "$STATE_DIR/dht-v2.json" ]; then atomic_write "$WORK_DIR/legacy-dht" "$STATE_DIR/legacy-dht-import.save" 0600 || die 'Не удалось подготовить миграцию DHT'; fi
fi
if [ "$STAGED_BIN" != "$NDPID_BIN" ]; then atomic_write "$STAGED_BIN" "$NDPID_BIN" 0755 || die 'Не удалось установить nDPId'; fi
atomic_write "$WORK_DIR/config" "$CONF" 0600 || die 'Не удалось установить конфиг'
atomic_write "$WORK_DIR/runtime.py" "$LISTENER" 0700 || die 'Не удалось установить слушатель'
atomic_write "$WORK_DIR/ctl" "$CTL" 0700 || die 'Не удалось установить управляющий скрипт'
atomic_write "$WORK_DIR/logrotate" /etc/logrotate.d/bitblocker 0644 || die 'Не удалось установить logrotate'
for u in $ALL_UNITS; do atomic_write "$WORK_DIR/$u" "$UNIT_DIR/$u" 0644 || die "Не удалось установить $u"; done
release_runtime_lock
NFT_TOUCHED=1
"$CTL" configure || die 'Не удалось применить новую таблицу BitBlocker'
"$CTL" update || die 'Не удалось применить DHT'
# Old DHT filters are not discarded unless at least one usable cached/resolved address exists.
if [ "$ALLOW_LEGACY" = 1 ] && ! "$CTL" dht-status; then die 'DHT недоступен при миграции; сохранена прежняя установка'; fi
systemctl daemon-reload || die 'Не удалось перечитать systemd'
systemctl start bitblocker-ipset.service || die 'Не удалось запустить службу восстановления правил'
systemctl start bitblocker-listener.service || die 'Слушатель не подтвердил готовность'
systemctl start bitblocker-ndpid.service || die 'nDPId не подтвердил запуск и обмен JSON-событиями'
# Only now remove old independent-set rules. No other tables or firewall services are flushed.
acquire_runtime_lock || die 'Не удалось заблокировать миграцию'
python3 "$WORK_DIR/legacy.py" apply "$BACKUP_DIR/migration.json" || die 'Не удалось удалить старые правила'
release_runtime_lock
rm -f -- "$OLD_DHT" || die 'Не удалось удалить старый скрипт DHT'
for u in $START_UNITS; do systemctl enable "$u" >/dev/null || die "Не удалось включить $u"; done
systemctl start bitblocker-dht-block.timer || die 'Не удалось запустить таймер DHT'
systemctl start bitblocker-rules-check.timer || die 'Не удалось запустить таймер проверки правил'
for u in $START_UNITS; do
    systemctl is-enabled --quiet "$u" && systemctl is-active --quiet "$u" || die "Служба $u не подтверждена"
done
"$CTL" verify || die 'Фактические правила не соответствуют конфигурации'
python3 "$LISTENER" --wait-ready || die 'Не подтверждён обмен событиями'
python3 "$WORK_DIR/legacy.py" verify || die 'Не все старые правила удалены'
TRANSACTION=0
# Cleanup only exact historical sets after committing and validating the new setup.
python3 "$WORK_DIR/legacy.py" cleanup || die 'Новая установка работает, но часть старых наборов ещё используется; резервная копия сохранена'
if ! "$CTL" dht-status; then warn 'DHT пока недоступен: таймер повторит запросы. Блокировка подтверждённых потоков работает.'; fi
ok 'BitBlocker настроен и проверен.'
echo "Интерфейс: $IFACE; режим портов: $DHT_PORT_MODE; файрвол: $FW_MODE"
echo "Точная таблица: nft list table inet bitblocker_v2"
echo "Проверка правил: $CTL verify"
sum=$(sha256sum -- "$NDPID_BIN") || die 'Не удалось вычислить хеш бинарного файла'
printf '%s\n' "${sum%% *}" > "$WORK_DIR/ndpid.sha256" && atomic_write "$WORK_DIR/ndpid.sha256" "$BINARY_RECORD" 0600 || die 'Не удалось сохранить принадлежность бинарного файла'
rm -rf --one-file-system -- "$BACKUP_DIR" || die 'Не удалось удалить временную копию миграции'
echo "Лог: $LOG_FILE"
warn 'Старые раздельные src/dst-записи не перенесены в новые потоки: исходные пары восстановить нельзя. Успешная миграция завершена, временная копия удалена.'
warn 'Новые потоки хранятся в ядре 24 часа; DHT восстанавливается из кэша. При полном сбросе nftables потоковые записи теряются.'
warn 'UFW/iptables и их автозапуск не переключаются. Таблица BitBlocker восстанавливается собственной службой.'

