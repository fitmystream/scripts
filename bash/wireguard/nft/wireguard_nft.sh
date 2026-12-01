#!/bin/bash
set -Eeuo pipefail
umask 077

table=wg_no_torrent
owner='managed by wireguard_nft.sh'
unit=wireguard-nft.service
unit_path=/etc/systemd/system/$unit
state_dir=/etc/wireguard_nft
loader=$state_dir/wireguard_nft.sh
log_dir=/var/log/wireguard_nft

die() {
    printf 'Ошибка: %s\n' "$*" >&2
    exit 1
}

action=${1:-}
if [[ $# != 1 || ! $action =~ ^(install|audit|apply)$ ]]; then
    printf 'Использование: sudo bash %s {install|audit}\n' "$0" >&2
    exit 2
fi
(( EUID == 0 )) || die 'Требуются права root.'
for command in nft ip flock systemctl; do
    command -v "$command" >/dev/null || die "Не найдена команда $command."
done

exec 9>/run/wireguard_nft.lock
flock -x 9

work=$(mktemp -d)
rollback=0
rules_changed=0
unit_changed=0
loader_changed=0
state_created=0
enable_attempted=0
previous_enable=not-found

cleanup() {
    local status=$?
    trap - EXIT
    set +e
    if (( rollback )); then
        printf 'Восстановление предыдущего состояния установки.\n' >&2
        if (( rules_changed )); then
            nft -f "$work/restore.nft" || printf 'Не удалось восстановить таблицу.\n' >&2
        fi
        if (( enable_attempted )) && [[ $previous_enable != enabled ]]; then
            systemctl disable "$unit" || printf 'Не удалось отменить включение сервиса.\n' >&2
        fi
        if (( unit_changed )); then
            restore_file "$unit_path" "$work/unit.old" 644
        fi
        if (( loader_changed )); then
            restore_file "$loader" "$work/loader.old" 700
        fi
        if (( state_created )); then
            rmdir -- "$state_dir" || printf 'Не удалось удалить каталог установки.\n' >&2
        fi
        if (( unit_changed )); then
            systemctl daemon-reload || printf 'Не удалось обновить состояние systemd.\n' >&2
        fi
    fi
    rm -rf -- "$work"
    return "$status"
}

restore_file() {
    if [[ -f $2 ]]; then
        replace_file "$2" "$1" "$3" || printf 'Не удалось восстановить %s.\n' "$1" >&2
    else
        rm -f -- "$1" || printf 'Не удалось удалить %s.\n' "$1" >&2
    fi
}

replace_file() {
    local staged
    staged=$(mktemp -- "${2%/*}/.wireguard-nft.XXXXXXXX") || return
    if install -m "$3" -- "$1" "$staged" && mv -fT -- "$staged" "$2"; then
        return 0
    fi
    rm -f -- "$staged"
    return 1
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'printf "Сбой операции %s, строка %s.\n" "$action" "$LINENO" >&2' ERR

# Параметры systemd читаются как данные, без выполнения содержимого юнита.
if [[ $action == audit && -f $unit_path ]]; then
    while IFS= read -r line; do
        case $line in
            Environment=WG_IF=*) WG_IF=${WG_IF:-${line#Environment=WG_IF=}} ;;
            Environment=BLOCK_SOURCE_PORTS=*)
                BLOCK_SOURCE_PORTS=${BLOCK_SOURCE_PORTS:-${line#Environment=BLOCK_SOURCE_PORTS=}}
                ;;
        esac
    done < "$unit_path"
fi
WG_IF=${WG_IF:-wg0}
BLOCK_SOURCE_PORTS=${BLOCK_SOURCE_PORTS:-1}
[[ $WG_IF =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,14}$ ]] || die 'Недопустимое имя интерфейса WG_IF.'
[[ $BLOCK_SOURCE_PORTS =~ ^[01]$ ]] || die 'BLOCK_SOURCE_PORTS должен быть 0 или 1.'

install -d -m 700 -- "$log_dir"
log=$(mktemp -- "$log_dir/$(date -u +%Y%m%dT%H%M%SZ)-$action.XXXXXXXX")
printf 'Журнал: %s\n' "$log" >&2
exec >>"$log" 2>&1

read_table() {
    # Сначала проверяем доступность nftables, отделяя отсутствие таблицы от ошибки чтения.
    nft list tables > "$work/tables"
    : > "$1"
    if awk -v name="$table" '$1 == "table" && $2 == "inet" && $3 == name { found=1 } END { exit !found }' "$work/tables"; then
        nft -a -n list table inet "$table" > "$1"
    fi
}

audit() {
    printf '\n[%s] %s\n' "$(date -u +%FT%TZ)" "$1"
    printf 'WG_IF=%s BLOCK_SOURCE_PORTS=%s\n' "$WG_IF" "$BLOCK_SOURCE_PORTS"
    ip -brief link show dev "$WG_IF" || printf 'Интерфейс недоступен.\n'
    systemctl show "$unit" -p LoadState -p ActiveState -p UnitFileState ||
        printf 'Состояние сервиса недоступно.\n'
    read_table "$work/audit.nft"
    if [[ -s $work/audit.nft ]]; then
        cat -- "$work/audit.nft"
    else
        printf 'Таблица inet %s отсутствует.\n' "$table"
    fi
}

prepare_rules() {
    read_table "$work/previous.nft"
    : > "$work/rules.nft"
    # add допускает существующую таблицу. Весь пакет применяется атомарно.
    printf 'add table inet %s\ndelete table inet %s\n' "$table" "$table" > "$work/restore.nft"
    if [[ -s $work/previous.nft ]]; then
        awk -v marker="$owner" '
            NR == 2 && $1 == "comment" && index($0, "\"" marker "\"") { found=1 }
            END { exit !found }
        ' "$work/previous.nft" || die "Таблица inet $table уже существует и не помечена как управляемая."
        printf 'delete table inet %s\n' "$table" >> "$work/rules.nft"
        cat -- "$work/previous.nft" >> "$work/restore.nft"
    fi

    {
        cat <<RULES
table inet $table {
    comment "$owner"

    set torrent_ports {
        type inet_service
        flags interval
        elements = { 6881-6889, 51413 }
    }

    chain forward {
        type filter hook forward priority -10; policy accept;
        iifname "$WG_IF" jump filter_ports
        oifname "$WG_IF" iifname != "$WG_IF" jump filter_ports
    }

    chain filter_ports {
        tcp dport @torrent_ports counter drop
        udp dport @torrent_ports counter drop
RULES
        if [[ $BLOCK_SOURCE_PORTS == 1 ]]; then
            printf '        tcp sport @torrent_ports counter drop\n'
            printf '        udp sport @torrent_ports counter drop\n'
        fi
        printf '    }\n}\n'
    } >> "$work/rules.nft"
    nft -c -f "$work/rules.nft"
}

install_rules() {
    audit 'До установки'
    command -v wg >/dev/null || die 'Не найдена команда wg.'
    wg show "$WG_IF" listen-port >/dev/null || die "Интерфейс $WG_IF недоступен для WireGuard."

    if [[ -e $unit_path || -L $unit_path ]]; then
        [[ -f $unit_path && ! -L $unit_path ]] &&
            awk -v marker="# $owner" 'NR == 1 { exit ($0 != marker) } END { if (!NR) exit 1 }' "$unit_path" ||
            die "Юнит $unit_path не принадлежит этой установке."
        cp -- "$unit_path" "$work/unit.old"
    fi
    if [[ -e $state_dir || -L $state_dir ]]; then
        [[ -d $state_dir && ! -L $state_dir && -f $work/unit.old ]] ||
            die "Каталог $state_dir уже существует."
    fi
    if [[ -e $loader || -L $loader ]]; then
        [[ -f $loader && ! -L $loader ]] || die "Недопустимый файл $loader."
        cp -- "$loader" "$work/loader.old"
    fi
    previous_enable=$(systemctl is-enabled "$unit" 2>/dev/null) || true
    case $previous_enable in
        enabled|disabled|not-found|'') ;;
        *) die "Неподдерживаемое состояние systemd-юнита: $previous_enable." ;;
    esac
    local loaded_from
    loaded_from=$(systemctl show "$unit" -p FragmentPath --value)
    [[ -z $loaded_from || $loaded_from == "$unit_path" && -f $work/unit.old ]] ||
        die "Имя сервиса $unit уже используется другим юнитом."

    prepare_rules
    cat > "$work/$unit" <<UNIT
# $owner
[Unit]
Description=Filter BitTorrent ports forwarded through WireGuard
After=nftables.service netfilter-persistent.service firewalld.service ufw.service
PartOf=nftables.service netfilter-persistent.service firewalld.service ufw.service

[Service]
Type=oneshot
RemainAfterExit=yes
Environment=WG_IF=$WG_IF
Environment=BLOCK_SOURCE_PORTS=$BLOCK_SOURCE_PORTS
ExecStart=/bin/bash $loader apply

[Install]
WantedBy=multi-user.target
UNIT

    # Сохраняем установленную копию для загрузки без зависимости от /tmp.
    rollback=1
    if [[ ! -d $state_dir ]]; then
        mkdir -m 700 -- "$state_dir"
        state_created=1
    fi
    replace_file "${BASH_SOURCE[0]}" "$loader" 700
    loader_changed=1
    replace_file "$work/$unit" "$unit_path" 644
    unit_changed=1
    systemctl daemon-reload
    nft -f "$work/rules.nft"
    rules_changed=1
    enable_attempted=1
    systemctl enable "$unit"
    audit 'После установки'
    rollback=0
}

case $action in
    install) install_rules ;;
    audit) audit 'Ручной аудит' ;;
    apply)
        prepare_rules
        nft -f "$work/rules.nft"
        ;;
esac
printf '\n[%s] %s завершён успешно.\n' "$(date -u +%FT%TZ)" "$action"
