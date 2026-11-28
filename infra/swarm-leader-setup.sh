#!/usr/bin/env bash
# =============================================================================
# infra/swarm-leader-setup.sh - configure the Swarm LEADER (after swarm-node-setup.sh).
#
#   swarm-leader$ sudo bash infra/swarm-leader-setup.sh "ssh-ed25519 AAAA... jenkins-deploy"
#
# - initialises the swarm on the private IP if this node is not in one yet
# - rotates the worker and manager join tokens once: the course PDF printed a token
# - tells you how to get the join command for worker1 (the token itself is never printed)
# - creates the 'deploy' user that Jenkins connects as, with Jenkins' public key
# - creates the API-key secrets for staging and production (random; saved to a root-only file)
#
# Optional: ADVERTISE_ADDR=10.0.0.110 (the leader's private IP). Safe to run again.
# =============================================================================
set -euo pipefail
PUBKEY="${1:-}"
ADVERTISE_ADDR="${ADVERTISE_ADDR:-10.0.0.110}"
STATE_DIR=/var/lib/sunrise-devops
# shellcheck source=infra/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

require_root
command -v docker >/dev/null 2>&1 || die "Docker is missing; run infra/swarm-node-setup.sh first"
install -d -m 700 "${STATE_DIR}"

step "Swarm"
state="$(docker info --format '{{.Swarm.LocalNodeState}}')"
case "${state}" in
  inactive)
    docker swarm init --advertise-addr "${ADVERTISE_ADDR}" >/dev/null
    ok "swarm initialised, advertising ${ADVERTISE_ADDR}" ;;
  active)
    ok "swarm already active" ;;
  *)
    die "swarm state is '${state}'; check 'docker info' before continuing" ;;
esac
[[ "$(docker info --format '{{.Swarm.ControlAvailable}}')" == "true" ]] || die "this node is not a manager; run this script on the leader"
addr="$(docker node inspect self --format '{{.ManagerStatus.Addr}}')"
if [[ ${addr} == "${ADVERTISE_ADDR}:2377" ]]; then
  ok "manager address ${addr}"
else
  warn "manager address is ${addr}, expected ${ADVERTISE_ADDR}:2377 (the leader's private IP)"
fi

step "Join tokens"
if [[ -f ${STATE_DIR}/tokens-rotated ]]; then
  ok "already rotated on $(cat "${STATE_DIR}/tokens-rotated")"
else
  docker swarm join-token --rotate -q worker >/dev/null
  docker swarm join-token --rotate -q manager >/dev/null
  date -u +%FT%TZ > "${STATE_DIR}/tokens-rotated"
  ok "worker and manager join tokens rotated; the token in the PDF no longer works"
fi
# The join token is a secret, so it is never printed here; infra/bootstrap.sh joins worker1 itself.
echo "    To add worker1 by hand (only if 'docker node ls' below does not list it), get the join"
echo "    command on the leader with:  sudo docker swarm join-token worker   (it holds a secret token)"
echo "    Never add worker1 as a manager: two managers tolerate no failure."

step "Deploy user for Jenkins"
id deploy >/dev/null 2>&1 || adduser --disabled-password --gecos "" deploy >/dev/null
usermod -aG docker deploy
install -d -m 700 -o deploy -g deploy /home/deploy/.ssh
auth=/home/deploy/.ssh/authorized_keys
touch "${auth}"
chown deploy:deploy "${auth}"
chmod 600 "${auth}"
if [[ -n ${PUBKEY} ]]; then
  key_re='^ssh-(ed25519|rsa) [A-Za-z0-9+/=]+( [^[:cntrl:]]*)?$'
  [[ ${PUBKEY} =~ ${key_re} ]] || die "the argument does not look like an SSH public key (ssh-ed25519 AAAA... comment)"
  if grep -qxF "${PUBKEY}" "${auth}"; then
    ok "Jenkins key already authorized for 'deploy'"
  else
    printf '%s\n' "${PUBKEY}" >> "${auth}"
    ok "Jenkins key authorized for 'deploy'"
  fi
else
  warn "no public key given; rerun with the key that infra/ci-host-setup.sh printed"
fi

step "Swarm secrets"
keyfile="${STATE_DIR}/api-keys.txt"
for env in staging prod; do
  name="webapp_${env}_api_key_v1"
  if docker secret inspect "${name}" >/dev/null 2>&1; then
    ok "${name} exists"
  else
    key="$(openssl rand -hex 24)"
    printf '%s' "${key}" | docker secret create "${name}" - >/dev/null
    # Swarm never shows a secret's value again, so keep it in a root-only file, not on screen.
    (umask 077 && printf '%s=%s\n' "${name}" "${key}" >> "${keyfile}")
    ok "${name} created; value saved to ${keyfile}"
  fi
done
if [[ -f ${keyfile} ]]; then
  echo "    Read with: sudo cat ${keyfile}"
  echo "    Copy the values to your password manager, then: sudo shred -u ${keyfile}"
fi

step "Nodes"
docker node ls
