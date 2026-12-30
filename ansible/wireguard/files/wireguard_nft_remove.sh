#!/bin/bash
set -Eeuo pipefail
umask 077

table=wg_no_torrent
owner='managed by wireguard_nft.sh'
unit=wireguard-nft.service
unit_path=/etc/systemd/system/$unit
state_dir=/etc/wireguard_nft
loader=$state_dir/wireguard_nft.sh
backup_dir=/var/backups/wireguard_nft
log_dir=/var/log/wireguard_nft

die() {
    printf 'Ошибка: %s\n' "$*" >&2
    exit 1
}

if [[ $# != 1 || ${1:-} != remove ]]; then
    printf 'Использование: sudo bash %s remove\n' "$0" >&2
    exit 2
fi
(( EUID == 0 )) || die 'Требуются права root.'
for command in nft flock systemctl; do
    command -v "$command" >/dev/null || die "Не найдена команда $command."
done

exec 9>/run/wireguard_nft.lock
flock -x 9

install -d -m 700 -- "$log_dir"
stamp=$(date -u +%Y%m%dT%H%M%SZ)
log=$(mktemp -- "$log_dir/$stamp-remove.XXXXXXXX")
printf 'Журнал: %s\n' "$log" >&2
exec 4>&1 3>&2 >>"$log" 2>&1

pending_backup=
cleanup() {
    local status=$?
    if [[ -n $pending_backup ]]; then
        rm -f -- "$pending_backup" || true
    fi
    if (( status != 0 )); then
        printf 'Удаление завершилось с ошибкой. См. %s\n' "$log" >&3
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'printf "Сбой удаления, строка %s.\n" "$LINENO" >&2' ERR

audit() {
    printf '\n[%s] %s\n' "$(date -u +%FT%TZ)" "$1"
    systemctl show "$unit" -p LoadState -p ActiveState -p UnitFileState -p FragmentPath
    local tables
    tables=$(nft list tables)
    table_present=0
    table_listing=
    if awk -v name="$table" '$1 == "table" && $2 == "inet" && $3 == name { found=1 } END { exit !found }' <<< "$tables"; then
        table_present=1
        table_listing=$(nft -a -n list table inet "$table")
        printf '%s\n' "$table_listing"
    else
        printf 'Таблица inet %s отсутствует.\n' "$table"
    fi
}

audit 'До удаления'

if (( table_present )); then
    awk -v marker="$owner" '
        NR == 2 && $1 == "comment" {
            sub(/^[[:space:]]*comment[[:space:]]+/, "")
            found = ($0 == "\"" marker "\"")
        }
        END { exit !found }
    ' <<< "$table_listing" || die "Таблица inet $table не принадлежит этой установке."
fi

owned_unit=0
if [[ -e $unit_path || -L $unit_path ]]; then
    [[ -f $unit_path && ! -L $unit_path ]] &&
        awk -v marker="# $owner" 'NR == 1 { exit ($0 != marker) } END { if (!NR) exit 1 }' "$unit_path" ||
        die "Юнит $unit_path не принадлежит этой установке."
    owned_unit=1
fi

loaded_from=$(systemctl show "$unit" -p FragmentPath --value)
[[ -z $loaded_from || $loaded_from == "$unit_path" ]] ||
    die "Имя сервиса $unit используется другим юнитом."

if [[ -e $state_dir || -L $state_dir ]]; then
    [[ -d $state_dir && ! -L $state_dir ]] || die "Недопустимый каталог $state_dir."
fi
owned_loader=0
if [[ -e $loader || -L $loader ]]; then
    [[ -f $loader && ! -L $loader ]] &&
        awk -v marker="owner='$owner'" '$0 == marker { found=1 } END { exit !found }' "$loader" ||
        die "Файл $loader не принадлежит этой установке."
    owned_loader=1
fi

if (( ! table_present && ! owned_unit && ! owned_loader )) && [[ -z $loaded_from ]]; then
    echo 'Фильтр уже отсутствует.' >&3
    exit 0
fi

install -d -m 700 -- "$backup_dir"
pending_backup=$(mktemp -- "$backup_dir/.$stamp-remove.XXXXXXXX")
nft -n list ruleset > "$pending_backup"
backup="$backup_dir/${pending_backup##*/.}.nft"
mv -T -- "$pending_backup" "$backup"
pending_backup=
printf 'Резервная копия: %s\n' "$backup"
printf 'Резервная копия: %s\n' "$backup" >&3

# Отключаем автозапуск и останавливаем загрузчик до удаления таблицы.
if (( owned_unit )) || [[ $loaded_from == "$unit_path" ]]; then
    if (( owned_unit )); then
        systemctl disable "$unit"
    fi
    systemctl stop "$unit"
fi

if (( table_present )); then
    nft delete table inet "$table"
fi
if (( owned_loader )); then
    rm -- "$loader"
fi
if (( owned_loader || owned_unit )) && [[ -d $state_dir ]]; then
    # rmdir сохраняет каталог, если в нём остались сторонние файлы.
    rmdir --ignore-fail-on-non-empty -- "$state_dir"
fi
if (( owned_unit )); then
    rm -- "$unit_path"
fi
# Повторный запуск также завершает отложенную перезагрузку конфигурации.
systemctl daemon-reload

audit 'После удаления'
(( ! table_present )) || die "Таблица inet $table осталась после удаления."
printf '\n[%s] Удаление завершено успешно.\n' "$(date -u +%FT%TZ)"
[[ ! -e $unit_path && ! -e $loader && -z $(systemctl show "$unit" -p FragmentPath --value) ]] ||
    die "Остались файлы или загруженный юнит."
echo changed >&4
