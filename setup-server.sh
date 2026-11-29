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

if [[ ${1:-} == --help ]]; then
    printf 'Использование: sudo %s /путь/к/публичному-ключу.pub\n' "$0"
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
