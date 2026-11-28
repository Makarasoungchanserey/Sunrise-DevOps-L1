#!/usr/bin/env bash
# =============================================================================
# infra/swarm-node-setup.sh - prepare one Docker Swarm node (Ubuntu 22.04 or 24.04).
#
# Run on BOTH Swarm nodes, from a clone of this repository:
#   swarm-leader$  sudo bash infra/swarm-node-setup.sh swarm-leader
#   swarm-worker1$ sudo bash infra/swarm-node-setup.sh swarm-worker1
#
# Sets the hostname, installs Docker Engine from Docker's apt repository (skipped when
# Docker is already installed) and turns on container log rotation. Safe to run again.
# Note: when it adds log rotation it restarts Docker, which restarts running containers.
# =============================================================================
set -euo pipefail
NODE_NAME="${1:-}"
# shellcheck source=infra/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

[[ ${NODE_NAME} =~ ^[a-z0-9-]{1,63}$ ]] || die "usage: sudo bash infra/swarm-node-setup.sh <hostname>   (swarm-leader or swarm-worker1)"
require_root
require_ubuntu

step "Hostname"
if [[ "$(hostname)" == "${NODE_NAME}" ]]; then
  ok "${NODE_NAME}"
else
  old="$(hostname)"
  hostnamectl set-hostname "${NODE_NAME}"
  grep -qE "^127\.0\.1\.1[[:space:]]+${NODE_NAME}\$" /etc/hosts || printf '127.0.1.1 %s\n' "${NODE_NAME}" >> /etc/hosts
  # Docker reads the hostname at start-up; restart it so Swarm shows the new name.
  if systemctl is-active --quiet docker 2>/dev/null; then
    systemctl restart docker
  fi
  ok "${NODE_NAME} (was ${old})"
fi

step "Base packages"
apt-get update -qq
apt_install ca-certificates curl git openssl
ok "ca-certificates, curl, git, openssl"

step "Docker Engine"
install_docker

step "Container log rotation"
configure_docker_logs

step "Clock"
check_clock

step "Swarm state"
ok "this node: $(docker info --format '{{.Swarm.LocalNodeState}}')"

step "Next"
echo "    Worker1: sudo bash infra/ci-host-setup.sh   (Jenkins + SonarQube; prints a public key)"
echo "    Leader:  sudo bash infra/swarm-leader-setup.sh \"<public key printed by infra/ci-host-setup.sh>\""
echo "    Worker1: join the swarm (infra/bootstrap.sh does this; by hand: sudo docker swarm join-token worker on the leader)"
