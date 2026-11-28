# shellcheck shell=bash
# Shared helpers for the infra/*.sh setup scripts. Sourced by them, not run directly.

step() { printf '\n==> %s\n' "$*"; }
ok()   { printf '    ok: %s\n' "$*"; }
warn() { printf '    WARNING: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

require_root() {
  [[ ${EUID} -eq 0 ]] || die "run this script with sudo"
}

# Read one field of /etc/os-release in a subshell: sourcing it here would overwrite the
# caller's variables (it defines NAME, ID, VERSION and more).
os_release() {
  # shellcheck disable=SC1091
  (. /etc/os-release && eval "printf '%s' \"\${$1:-}\"")
}

require_ubuntu() {
  [[ "$(os_release ID)" == "ubuntu" ]] || die "these scripts support Ubuntu 22.04/24.04; this host runs $(os_release PRETTY_NAME)"
}

apt_install() {
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@" >/dev/null
}

install_docker() {
  if command -v docker >/dev/null 2>&1; then
    ok "Docker already installed: $(docker --version)"
    return
  fi
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $(os_release VERSION_CODENAME) stable" \
    > /etc/apt/sources.list.d/docker.list
  apt-get update -qq
  apt_install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  systemctl enable --now docker >/dev/null 2>&1
  ok "$(docker --version)"
}

configure_docker_logs() {
  if [[ -f /etc/docker/daemon.json ]]; then
    if grep -q '"max-size"' /etc/docker/daemon.json; then
      ok "container log rotation already configured"
    else
      warn "/etc/docker/daemon.json exists without log rotation; left unchanged"
    fi
    return
  fi
  cat > /etc/docker/daemon.json <<'EOF'
{
  "log-driver": "json-file",
  "log-opts": { "max-size": "10m", "max-file": "3" }
}
EOF
  systemctl restart docker
  ok "container log rotation on (10 MB x 3 files per container)"
}

check_clock() {
  if [[ $(timedatectl show -p NTPSynchronized --value 2>/dev/null) == "yes" ]]; then
    ok "clock synchronized"
  else
    warn "clock is not synchronized; Swarm TLS needs correct time (check chrony or systemd-timesyncd)"
  fi
}
