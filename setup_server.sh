#!/usr/bin/env bash
set -Eeuo pipefail
export LC_ALL=C

server_user=vekshin
ssh_port=49167
ssh_config=/etc/ssh/sshd_config.d/00-vpn-hardening.conf
socket_config=/etc/systemd/system/ssh.socket.d/90-vpn-port.conf

die() {
    printf 'Ошибка: %s\n' "$*" >&2
    exit 1
}

read_swap_size() {
    local env_file=$1 size=0
    if [[ -e $env_file ]]; then
        [[ -f $env_file && -r $env_file ]] || die "Не удалось прочитать $env_file."
        size=$(awk '
            BEGIN { size = "0" }
            /^[[:blank:]]*(export[[:blank:]]+)?SWAP_SIZE_MB[[:blank:]]*=/ {
                sub(/^[^=]*=[[:blank:]]*/, "")
                sub(/[[:blank:]]+#.*$/, "")
                sub(/[[:space:]]+$/, "")
                size = $0
            }
            END { print size }
        ' "$env_file")
    fi
    case "$size" in
        \"*\"|\'*\') size=${size:1:-1} ;;
    esac
    [[ $size =~ ^[0-9]{1,12}$ ]] || die 'SWAP_SIZE_MB должен быть целым числом МиБ, начиная с 0.'
    printf '%s\n' "$(( 10#$size ))"
}

swap_is_active() {
    awk -v file="$1" 'NR > 1 && $1 == file { active = 1 } END { exit !active }' /proc/swaps
}

configure_swap() (
    local size=$1 swap_file=/swapfile-vpn fstab=/etc/fstab
    local size_bytes=$(( size * 1024 * 1024 )) current_bytes=0 entry available
    local staging= fstab_update= was_active=false replacing=false committed=false

    [[ $size != 0 ]] || return 0
    fstab=$(readlink -f -- "$fstab")
    entry=$(awk -v file="$swap_file" '$1 == file { print "type=" $3 }' "$fstab")
    [[ -z $entry || $entry == type=swap ]] || die "Проверьте записи для $swap_file в $fstab."

    if [[ -e $swap_file || -L $swap_file ]]; then
        [[ -f $swap_file && ! -L $swap_file && $(stat -c '%u:%h' -- "$swap_file") == 0:1 &&
            $(blkid -p -s TYPE -o value -- "$swap_file") == swap ]] ||
            die "$swap_file уже существует. Ожидался обычный swap-файл владельца root."
        chmod 0600 -- "$swap_file"
        current_bytes=$(stat -c %s -- "$swap_file")
    fi

    cleanup_swap() {
        if [[ -n $fstab_update ]]; then
            rm -f -- "$fstab_update"
        fi
        [[ -n $staging ]] || return 0
        if ! $committed; then
            if $replacing; then
                if swap_is_active "$swap_file" && ! swapoff -- "$swap_file"; then
                    printf 'Не удалось отключить новый swap. Временный каталог сохранён: %s\n' "$staging" >&2
                    return 0
                fi
                rm -f -- "$swap_file"
            fi
            if [[ -f $staging/previous ]] && ! mv -T -- "$staging/previous" "$swap_file"; then
                printf 'Прежний swap сохранён в %s/previous\n' "$staging" >&2
                return 0
            fi
            if $was_active && ! swap_is_active "$swap_file"; then
                swapon -- "$swap_file" || printf 'Не удалось снова включить %s\n' "$swap_file" >&2
            fi
        fi
        rm -f -- "$staging/new" "$staging/previous"
        rmdir -- "$staging"
    }
    trap cleanup_swap EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM

    if [[ -z $entry ]]; then
        fstab_update=$(mktemp -- "$fstab.XXXXXXXX")
        cp -p -- "$fstab" "$fstab_update"
        printf '\n%s none swap sw 0 0\n' "$swap_file" >> "$fstab_update"
    fi

    if (( current_bytes != size_bytes )); then
        available=$(df -Pm -- "${swap_file%/*}/" | awk 'NR == 2 { print $4 }')
        (( available >= size )) || die "Для нового swap-файла нужно $size МиБ свободного места."
        staging=$(mktemp -d -- "$swap_file.XXXXXXXX")
        install -m 0600 /dev/null "$staging/new"
        if [[ $(stat -f -c %T -- "$staging") == btrfs ]]; then
            chattr +C "$staging/new"
        fi
        dd if=/dev/zero of="$staging/new" bs=1M count="$size" status=none
        mkswap "$staging/new" >/dev/null
        if swap_is_active "$swap_file"; then
            was_active=true
            swapoff -- "$swap_file" || die "Не удалось отключить $swap_file для изменения размера."
        fi
        if (( current_bytes > 0 )); then
            mv -T -- "$swap_file" "$staging/previous"
        fi
        replacing=true
        mv -T -- "$staging/new" "$swap_file"
    fi

    if ! swap_is_active "$swap_file"; then
        swapon -- "$swap_file" || die "Не удалось включить $swap_file."
    fi
    if [[ -n $fstab_update ]]; then
        mv -fT -- "$fstab_update" "$fstab"
    fi
    committed=true
    printf 'Swap: %s, %s МиБ.\n' "$swap_file" "$size"
)

if [[ ${1:-} == --help ]]; then
    printf 'Использование: sudo %s /путь/к/публичному-ключу.pub\n' "$0"
    printf 'SWAP_SIZE_MB в файле .env рядом со скриптом задаёт размер swap в МиБ (0 пропускает настройку).\n'
    exit 0
fi

[[ $# -eq 1 && -f $1 && -r $1 ]] || die 'Передайте путь к файлу с публичным SSH-ключом. См. --help.'
[[ $EUID -eq 0 ]] || die 'Запустите скрипт через sudo.'
[[ -t 0 ]] || die 'Запустите скрипт из интерактивной консоли или SSH-сессии с PTY.'
[[ -d /run/systemd/system && -r /etc/os-release ]] || die 'Требуется Ubuntu или Debian с systemd.'

. /etc/os-release
case "${ID:-}:${VERSION_ID:-}" in
    ubuntu:22.04|ubuntu:24.04|ubuntu:26.04|debian:12|debian:13) ;;
    *) die 'Поддерживаются Ubuntu 22.04, 24.04 и 26.04 LTS, Debian 12 и 13.' ;;
esac

[[ -x /usr/sbin/sshd ]] || die 'На сервере должен быть установлен OpenSSH Server.'
command -v ssh-keygen >/dev/null && command -v ssh-keyscan >/dev/null ||
    die 'Требуются утилиты ssh-keygen и ssh-keyscan.'

exec 9>/run/lock/vpn-setup.lock
flock -n 9 || die 'Настройка сервера уже выполняется.'

key_line=$(awk 'NF { print; count++ } END { if (count != 1) exit 1 }' "$1") ||
    die 'Файл должен содержать один публичный SSH-ключ.'
read -r key_type key_data _ <<< "$key_line"
[[ -n $key_data ]] || die 'В файле отсутствуют данные публичного SSH-ключа.'
ssh-keygen -l -f <(printf '%s %s\n' "$key_type" "$key_data") >/dev/null ||
    die 'Неверный публичный SSH-ключ.'

swap_size=$(read_swap_size "$(dirname -- "${BASH_SOURCE[0]}")/.env")
configure_swap "$swap_size"

export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l
apt_options=(-o DPkg::Lock::Timeout=120 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)
apt-get "${apt_options[@]}" update
apt-get "${apt_options[@]}" -y upgrade
apt-get "${apt_options[@]}" install -y adduser ca-certificates curl git sudo ufw unattended-upgrades

legacy_rules=()
ufw_rules=$(ufw show added)
while IFS= read -r rule; do
    case "$rule" in
        "ufw allow $ssh_port/tcp") ;;
        'ufw allow OpenSSH'|'ufw limit OpenSSH'|'ufw allow 22'|'ufw limit 22'|'ufw allow 22/tcp'|'ufw limit 22/tcp')
            legacy_rules+=("${rule#ufw }")
            ;;
        ufw\ *) die "Найдена существующая настройка UFW «$rule». Скрипт рассчитан на чистый сервер." ;;
    esac
done <<< "$ufw_rules"

install -d -m 0755 /etc/apt/keyrings
docker_key=$(mktemp)
trap 'rm -f -- "$docker_key"' EXIT
curl -fsSL --retry 3 "https://download.docker.com/linux/$ID/gpg" -o "$docker_key"
install -m 0644 "$docker_key" /etc/apt/keyrings/docker.asc
rm -f -- "$docker_key"
trap - EXIT
cat > /etc/apt/sources.list.d/docker.sources <<EOF
Types: deb
URIs: https://download.docker.com/linux/$ID
Suites: $VERSION_CODENAME
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
EOF
apt-get "${apt_options[@]}" update
apt-get "${apt_options[@]}" install -y docker-ce docker-ce-cli containerd.io docker-compose-plugin
systemctl enable --now docker.service containerd.service
docker compose version

if ! id "$server_user" >/dev/null 2>&1; then
    adduser --disabled-password --gecos '' "$server_user"
fi
usermod -aG sudo,docker "$server_user"
if [[ $(passwd -S "$server_user" | awk '{print $2}') != P ]]; then
    printf 'Задайте пароль пользователя %s для sudo. Вход по SSH будет по ключу.\n' "$server_user"
    passwd "$server_user"
fi
home_dir=$(getent passwd "$server_user" | cut -d: -f6)
runuser -u "$server_user" -- bash -euc '
    umask 077
    mkdir -p "$1/.ssh"
    chmod 700 "$1/.ssh"
    keys="$1/.ssh/authorized_keys"
    touch "$keys"
    chmod 600 "$keys"
    if ! awk -v type="$2" -v key="$3" '\''$1 == type && $2 == key { found = 1 } END { exit !found }'\'' "$keys"; then
        printf "\n%s %s\n" "$2" "$3" >> "$keys"
    fi
' bash "$home_dir" "$key_type" "$key_data"

cat > /etc/apt/apt.conf.d/90-vpn-unattended-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
Unattended-Upgrade::Automatic-Reboot "false";
EOF
systemctl enable --now apt-daily.timer apt-daily-upgrade.timer

socket_active=false
if systemctl is-active --quiet ssh.socket; then
    socket_active=true
fi
activate_ssh() {
    if $socket_active; then
        systemctl daemon-reload &&
            systemctl stop ssh.socket ssh.service &&
            systemctl start ssh.socket
    elif systemctl is-active --quiet ssh.service; then
        systemctl reload ssh.service
    else
        systemctl start ssh.service
    fi
}

backup=$(mktemp -d)
config_files=("$ssh_config" "$socket_config" /etc/default/ufw /etc/ufw/{ufw.conf,user.rules,user6.rules})
for file in "${config_files[@]}"; do
    if [[ -e $file ]]; then
        cp -p -- "$file" "$backup/${file##*/}"
    fi
done
ufw_status=$(ufw status)
ssh_changed=false
firewall_changed=false
committed=false

rollback() {
    local status=$?
    if ! $committed; then
        set +e
        printf 'Настройка SSH и UFW отменена. Восстанавливаю прежнюю конфигурацию.\n' >&2
        if $firewall_changed && [[ $ufw_status != 'Status: active'* ]]; then
            ufw --force disable
        fi
        for file in "${config_files[@]}"; do
            if [[ -f $backup/${file##*/} ]]; then
                cp -p -- "$backup/${file##*/}" "$file"
            else
                rm -f -- "$file"
            fi
        done
        if $firewall_changed && [[ $ufw_status == 'Status: active'* ]]; then
            ufw reload || printf 'Проверьте UFW из консоли сервера.\n' >&2
        fi
        if $ssh_changed; then
            activate_ssh || printf 'Проверьте SSH из консоли сервера.\n' >&2
        fi
    fi
    rm -rf -- "$backup"
    exit "$status"
}
trap rollback EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

install -d -m 0755 /etc/ssh/sshd_config.d /run/sshd
cat > "$ssh_config" <<EOF
Port $ssh_port
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
AuthenticationMethods publickey
PermitEmptyPasswords no
X11Forwarding no
AllowAgentForwarding no
AllowTcpForwarding local
EOF
chmod 0644 "$ssh_config"
/usr/sbin/sshd -t
for ssh_user in "$server_user" root; do
    effective=$(/usr/sbin/sshd -T -C "user=$ssh_user,host=localhost,addr=127.0.0.1,laddr=127.0.0.1,lport=$ssh_port")
    [[ $(awk '$1 == "port" { print $2 }' <<< "$effective") == "$ssh_port" ]] ||
        die 'В действующей конфигурации SSH задан другой порт.'
    for setting in 'permitrootlogin no' 'passwordauthentication no' 'kbdinteractiveauthentication no' 'pubkeyauthentication yes' 'authenticationmethods publickey'; do
        grep -Fxq "$setting" <<< "$effective" || die "Конфликт настроек SSH: $setting"
    done
done

if $socket_active; then
    install -d -m 0755 /etc/systemd/system/ssh.socket.d
    cat > "$socket_config" <<EOF
[Socket]
ListenStream=
ListenStream=$ssh_port
EOF
    chmod 0644 "$socket_config"
fi

firewall_changed=true
sed -i 's/^IPV6=.*/IPV6=yes/' /etc/default/ufw
ufw allow "$ssh_port/tcp"

ssh_changed=true
activate_ssh
for attempt in {1..5}; do
    if ssh-keyscan -T 3 -p "$ssh_port" 127.0.0.1 >/dev/null 2>&1; then
        break
    fi
    [[ $attempt -lt 5 ]] || die "SSH не ответил на порту $ssh_port."
    sleep 1
done

printf '\nОткройте вторую сессию командой ssh -p %s %s@IP_СЕРВЕРА и проверьте sudo -v.\n' "$ssh_port" "$server_user"
printf 'Текущую сессию оставьте открытой. Через 180 секунд без подтверждения настройки откатятся.\n'
read -r -t 180 -p 'Вход и sudo работают? Введите yes: ' confirmation ||
    die 'Время подтверждения истекло.'
[[ $confirmation == yes ]] || die 'Новый вход не подтверждён.'

for rule in "${legacy_rules[@]}"; do
    read -r action target <<< "$rule"
    ufw --force delete "$action" "$target"
done
ufw default deny incoming
ufw default allow outgoing
ufw default deny routed
ufw --force enable
committed=true
ufw status verbose
printf '\nГотово. SSH доступен пользователю %s на порту %s.\n' "$server_user" "$ssh_port"
if [[ -f /run/reboot-required ]]; then
    printf 'Для применения обновлений требуется перезагрузка.\n'
fi
