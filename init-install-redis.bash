#!/usr/bin/env bash
set -euo pipefail

REDIS_PASSWORD="${REDIS_PASSWORD:-$(openssl rand -base64 24 | tr -d '/+=')}"
REDIS_MAXMEMORY="${REDIS_MAXMEMORY:-256mb}"
ALLOW_REMOTE="${ALLOW_REMOTE:-false}"
REMOTE_CIDR="${REMOTE_CIDR:-10.0.0.0/24}"
CRED_FILE="/root/redis-credentials.txt"

log()  { echo -e "\n\033[1;32m==> $*\033[0m"; }
die()  { echo -e "\033[1;31m[ERROR]\033[0m $*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "Jalankan sebagai root (sudo)."

. /etc/os-release
EL_VER="${VERSION_ID%%.*}"
case "$EL_VER" in
  8|9|10) ;;
  7)   die "CentOS 7 sudah EOL & tidak didukung script ini." ;;
  *)   die "Versi OS tidak dikenali: $VERSION_ID" ;;
esac
log "OS: $PRETTY_NAME (EL${EL_VER})"

log "Update sistem & install tools dasar"
dnf -y update
dnf -y install epel-release curl openssl

log "Install Redis 7 (repo Remi)"
dnf -y install "https://rpms.remirepo.net/enterprise/remi-release-${EL_VER}.rpm"
dnf -y module reset redis || true
dnf -y module enable redis:remi-7.2
dnf -y install redis

if   [[ -f /etc/redis/redis.conf ]]; then REDIS_CONF="/etc/redis/redis.conf"
elif [[ -f /etc/redis.conf ]];       then REDIS_CONF="/etc/redis.conf"
else die "File redis.conf tidak ditemukan."
fi
cp -n "${REDIS_CONF}" "${REDIS_CONF}.bak"

log "Konfigurasi Redis (${REDIS_CONF})"
if [[ "${ALLOW_REMOTE}" == "true" ]]; then
  sed -i -E 's/^bind .*/bind 0.0.0.0/' "${REDIS_CONF}"
else
  sed -i -E 's/^bind .*/bind 127.0.0.1 -::1/' "${REDIS_CONF}"
fi
sed -i -E 's/^protected-mode .*/protected-mode yes/' "${REDIS_CONF}"
sed -i -E 's/^supervised .*/supervised systemd/' "${REDIS_CONF}"
sed -i -E '/^(requirepass|maxmemory|maxmemory-policy|appendonly) /d' "${REDIS_CONF}"
cat >> "${REDIS_CONF}" <<EOF

requirepass ${REDIS_PASSWORD}
maxmemory ${REDIS_MAXMEMORY}
maxmemory-policy allkeys-lru
appendonly yes
EOF

echo "vm.overcommit_memory = 1" > /etc/sysctl.d/99-redis.conf
sysctl -p /etc/sysctl.d/99-redis.conf >/dev/null

systemctl enable --now redis
systemctl restart redis

if [[ "${ALLOW_REMOTE}" == "true" ]] && systemctl is-active --quiet firewalld; then
  firewall-cmd --permanent --add-rich-rule="rule family=ipv4 source address=${REMOTE_CIDR} port port=6379 protocol=tcp accept"
  firewall-cmd --reload
fi

log "Verifikasi"
systemctl is-active redis
redis-cli -a "${REDIS_PASSWORD}" --no-auth-warning ping

umask 077
cat > "${CRED_FILE}" <<EOF
Redis
  host     : localhost:6379
  password : ${REDIS_PASSWORD}
  URL      : redis://:${REDIS_PASSWORD}@localhost:6379/0
EOF

log "Selesai! Kredensial tersimpan di ${CRED_FILE} (chmod 600)"
cat "${CRED_FILE}"