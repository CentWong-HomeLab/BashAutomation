#!/usr/bin/env bash
set -euo pipefail

PG_VERSION="${PG_VERSION:-16}"
PG_DB="${PG_DB:-appdb}"
PG_USER="${PG_USER:-appuser}"
PG_PASSWORD="${PG_PASSWORD:-$(openssl rand -base64 18 | tr -d '/+=')}"
ALLOW_REMOTE="${ALLOW_REMOTE:-false}"
REMOTE_CIDR="${REMOTE_CIDR:-10.0.0.0/24}"
CRED_FILE="/root/postgres-credentials.txt"

log()  { echo -e "\n\033[1;32m==> $*\033[0m"; }
warn() { echo -e "\033[1;33m[WARN]\033[0m $*"; }
die()  { echo -e "\033[1;31m[ERROR]\033[0m $*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "Jalankan sebagai root (sudo)."

. /etc/os-release
EL_VER="${VERSION_ID%%.*}"
case "$EL_VER" in
  8|9|10) ;;
  7)   die "CentOS 7 sudah EOL & tidak didukung script ini." ;;
  *)   die "Versi OS tidak dikenali: $VERSION_ID" ;;
esac
ARCH="$(uname -m)"
log "OS: $PRETTY_NAME (EL${EL_VER}, ${ARCH})"

IS_STREAM=false
[[ "${ID}" == "centos" ]] && IS_STREAM=true

if [[ "${IS_STREAM}" == "true" ]]; then
  rpm -q pgdg-redhat-repo >/dev/null 2>&1 && rpm -e --nodeps pgdg-redhat-repo || true
  rm -f /etc/yum.repos.d/pgdg-redhat-all.repo /etc/yum.repos.d/pgdg-redhat-all.repo.rpmsave
  dnf clean all >/dev/null 2>&1 || true
fi

log "Update sistem & install tools dasar"
dnf -y update
dnf -y install curl openssl

log "Install repo PGDG & PostgreSQL ${PG_VERSION}"
if [[ "${IS_STREAM}" == "true" ]]; then
  cat > /etc/yum.repos.d/pgdg-custom.repo <<REPO
[pgdg-common]
name=PostgreSQL common RPMs for RHEL ${EL_VER} - ${ARCH}
baseurl=https://download.postgresql.org/pub/repos/yum/common/redhat/rhel-${EL_VER}-${ARCH}
enabled=1
gpgcheck=1
gpgkey=https://download.postgresql.org/pub/repos/yum/keys/PGDG-RPM-GPG-KEY-RHEL

[pgdg${PG_VERSION}]
name=PostgreSQL ${PG_VERSION} for RHEL ${EL_VER} - ${ARCH}
baseurl=https://download.postgresql.org/pub/repos/yum/${PG_VERSION}/redhat/rhel-${EL_VER}-${ARCH}
enabled=1
gpgcheck=1
gpgkey=https://download.postgresql.org/pub/repos/yum/keys/PGDG-RPM-GPG-KEY-RHEL
REPO
else
  dnf -y install "https://download.postgresql.org/pub/repos/yum/reporpms/EL-${EL_VER}-${ARCH}/pgdg-redhat-repo-latest.noarch.rpm"
fi
dnf -qy module disable postgresql || true
dnf -y install "postgresql${PG_VERSION}-server" "postgresql${PG_VERSION}-contrib"

PG_BIN="/usr/pgsql-${PG_VERSION}/bin"
PG_DATA="/var/lib/pgsql/${PG_VERSION}/data"
PG_SVC="postgresql-${PG_VERSION}"

if [[ ! -f "${PG_DATA}/PG_VERSION" ]]; then
  log "Inisialisasi database cluster"
  "${PG_BIN}/postgresql-${PG_VERSION}-setup" initdb
else
  warn "Data directory sudah ada, initdb dilewati."
fi

systemctl enable --now "${PG_SVC}"

log "Buat user & database"
sudo -u postgres psql -v ON_ERROR_STOP=1 <<SQL
DO \$\$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '${PG_USER}') THEN
    CREATE ROLE ${PG_USER} LOGIN PASSWORD '${PG_PASSWORD}';
  ELSE
    ALTER ROLE ${PG_USER} WITH PASSWORD '${PG_PASSWORD}';
  END IF;
END
\$\$;
SQL
sudo -u postgres psql -tAc "SELECT 1 FROM pg_database WHERE datname='${PG_DB}'" | grep -q 1 \
  || sudo -u postgres createdb -O "${PG_USER}" "${PG_DB}"

if [[ "${ALLOW_REMOTE}" == "true" ]]; then
  log "Aktifkan akses remote PostgreSQL dari ${REMOTE_CIDR}"
  sudo -u postgres psql -c "ALTER SYSTEM SET listen_addresses = '*';"
  if ! grep -q "${REMOTE_CIDR}" "${PG_DATA}/pg_hba.conf"; then
    echo "host    ${PG_DB}    ${PG_USER}    ${REMOTE_CIDR}    scram-sha-256" >> "${PG_DATA}/pg_hba.conf"
  fi
  systemctl restart "${PG_SVC}"
  if systemctl is-active --quiet firewalld; then
    firewall-cmd --permanent --add-rich-rule="rule family=ipv4 source address=${REMOTE_CIDR} port port=5432 protocol=tcp accept"
    firewall-cmd --reload
  fi
else
  systemctl restart "${PG_SVC}"
fi

log "Verifikasi"
systemctl is-active "${PG_SVC}"
sudo -u postgres psql -tAc "SELECT version();"

umask 077
cat > "${CRED_FILE}" <<EOF
PostgreSQL
  host     : localhost:5432
  database : ${PG_DB}
  user     : ${PG_USER}
  password : ${PG_PASSWORD}
  URL      : postgresql://${PG_USER}:${PG_PASSWORD}@localhost:5432/${PG_DB}
EOF

log "Selesai! Kredensial tersimpan di ${CRED_FILE} (chmod 600)"
cat "${CRED_FILE}"