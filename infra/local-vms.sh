#!/usr/bin/env bash
# =============================================================================
# infra/local-vms.sh - the whole project on your Mac, no AWS needed.
#
#   mac$ bash infra/local-vms.sh
#
#   1. creates two Ubuntu 24.04 VMs with Multipass:
#        swarm-leader   2 vCPU, 2 GB RAM, 20 GB disk   Swarm manager, app replicas
#        swarm-worker1  4 vCPU, 8 GB RAM, 40 GB disk   Swarm worker, app replicas, Jenkins, SonarQube
#   2. gives them an SSH key of their own: ~/.ssh/sunrise_vms_ed25519
#   3. runs infra/bootstrap.sh against them (all server setup; output saved to bootstrap.log)
#
# Needs Multipass (https://canonical.com/multipass, or: brew install --cask multipass) and about
# 10 GB of free RAM while the VMs run: on a 16 GB Mac, close large apps first.
# Safe to run again: existing VMs are started and reused; finished setup steps are skipped.
# Optional: LEADER_CPUS=2 LEADER_MEM=2G WORKER_CPUS=4 WORKER_MEM=8G UBUNTU=24.04
# Later:    multipass stop --all   /   multipass start --all   (keep the VMs; don't delete them)
# Works with the bash 3.2 that ships with macOS.
# =============================================================================
set -Eeuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
UBUNTU="${UBUNTU:-24.04}"
LEADER_CPUS="${LEADER_CPUS:-2}"
LEADER_MEM="${LEADER_MEM:-2G}"
WORKER_CPUS="${WORKER_CPUS:-4}"
WORKER_MEM="${WORKER_MEM:-8G}"
KEY="${HOME}/.ssh/sunrise_vms_ed25519"
ENV_FILE="${ROOT}/local-vms.env"

die() { echo "ERROR: $*" >&2; exit 1; }

command -v multipass >/dev/null 2>&1 \
  || die "Multipass is not installed. Get it from https://canonical.com/multipass (or: brew install --cask multipass), then run this again."
if [[ "$(uname -s)" == "Darwin" ]]; then
  mem_gb=$(( $(sysctl -n hw.memsize) / 1073741824 ))
  if (( mem_gb < 16 )); then
    echo "WARNING: this Mac has ${mem_gb} GB of RAM. Consider WORKER_MEM=6G; the setup then adds swap on worker1."
  fi
fi

echo "==> SSH key for the VMs: ${KEY}"
mkdir -p "${HOME}/.ssh" && chmod 700 "${HOME}/.ssh"
[[ -f ${KEY} ]] || ssh-keygen -q -t ed25519 -N "" -C sunrise-vms -f "${KEY}"
PUB="$(cat "${KEY}.pub")"
cloud_init="$(mktemp)"
trap 'rm -f "${cloud_init}"' EXIT
printf '#cloud-config\nssh_authorized_keys:\n  - %s\n' "${PUB}" > "${cloud_init}"

vm_ip() { multipass info "$1" | awk '/^IPv4:/{print $2; exit}'; }

ensure_vm() {   # name cpus memory disk
  local name="$1" cpus="$2" mem="$3" disk="$4"
  if multipass info "${name}" >/dev/null 2>&1; then
    multipass start "${name}" >/dev/null 2>&1 || true
    echo "  ${name}: already exists, started"
  else
    echo "  ${name}: creating (${cpus} vCPU, ${mem} RAM, ${disk} disk); the first one downloads Ubuntu ..."
    multipass launch "${UBUNTU}" --name "${name}" --cpus "${cpus}" --memory "${mem}" --disk "${disk}" \
      --cloud-init "${cloud_init}" --timeout 900
    ssh-keygen -R "$(vm_ip "${name}")" >/dev/null 2>&1 || true   # a new VM can reuse an old address
  fi
  # Make sure our key is authorized even on a VM that was created some other way.
  multipass exec "${name}" -- bash -c "mkdir -p ~/.ssh && chmod 700 ~/.ssh && touch ~/.ssh/authorized_keys && grep -qxF '${PUB}' ~/.ssh/authorized_keys || echo '${PUB}' >> ~/.ssh/authorized_keys"
}

echo "==> VMs"
ensure_vm swarm-leader "${LEADER_CPUS}" "${LEADER_MEM}" 20G
ensure_vm swarm-worker1 "${WORKER_CPUS}" "${WORKER_MEM}" 40G
LEADER_IP="$(vm_ip swarm-leader)"
WORKER_IP="$(vm_ip swarm-worker1)"
[[ -n ${LEADER_IP} && -n ${WORKER_IP} ]] || die "could not read the VMs' IP addresses (multipass list)"
printf 'LEADER=%s\nWORKER=%s\nLEADER_PRIVATE_IP=%s\nKEY=%s\n' "${LEADER_IP}" "${WORKER_IP}" "${LEADER_IP}" "${KEY}" > "${ENV_FILE}"
echo "  swarm-leader  ${LEADER_IP}"
echo "  swarm-worker1 ${WORKER_IP}"
echo "  (saved to local-vms.env)"

echo "==> Server setup (infra/bootstrap.sh)"
LEADER="${LEADER_IP}" WORKER="${WORKER_IP}" LEADER_PRIVATE_IP="${LEADER_IP}" bash "${ROOT}/infra/bootstrap.sh" "${KEY}"

cat <<EOF

==> Your local project
Jenkins     http://${WORKER_IP}:8090
SonarQube   http://${WORKER_IP}:9000
Staging     http://${LEADER_IP}:8081   (after the first develop build)
Production  http://${LEADER_IP}:8080   (after the first release tag)
SSH         ssh -i ${KEY} ubuntu@${LEADER_IP}     (or: multipass shell swarm-leader)
EOF
