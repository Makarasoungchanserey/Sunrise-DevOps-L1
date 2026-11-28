#!/usr/bin/env bash
# =============================================================================
# infra/bootstrap.sh - run the whole server setup from your laptop over SSH, in order.
#
#   laptop$ bash infra/bootstrap.sh ~/path/to/your-ec2-key.pem
#
#   1. checks SSH to both nodes and checks out this branch of the repo on them
#   2. swarm-node-setup.sh on the leader and on worker1
#   3. ci-host-setup.sh on worker1 (Jenkins on 8090, SonarQube on 9000; the longest step)
#   4. swarm-leader-setup.sh on the leader, with the deploy key that step 3 created
#   5. joins worker1 to the swarm if it is not in one yet
#   6. tests the deploy path (worker1 -> deploy@leader over SSH -> docker), then check-host.sh on both
#
# Every step is safe to run again. The output is also saved to bootstrap.log in the repo folder.
# It holds no secrets: the API keys stay in a root-only file on the leader, and the swarm join
# token goes straight from the leader to worker1 without being printed.
#
# For VMs on your Mac, run infra/local-vms.sh instead: it creates them and then calls this script.
# Optional: SSH_USER=ubuntu LEADER=44.204.103.75 WORKER=3.85.110.123 LEADER_PRIVATE_IP=10.0.0.110
#           BRANCH=<branch the servers check out; default: the branch this clone is on>
# Works with the bash 3.2 that ships with macOS.
# =============================================================================
set -Eeuo pipefail
KEY="${1:-}"
SSH_USER="${SSH_USER:-ubuntu}"
LEADER="${LEADER:-44.204.103.75}"
WORKER="${WORKER:-3.85.110.123}"
LEADER_PRIVATE_IP="${LEADER_PRIVATE_IP:-10.0.0.110}"
REPO_URL="https://github.com/Makarasoungchanserey/Sunrise-DevOps-L1.git"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BRANCH="${BRANCH:-$(git -C "${ROOT}" rev-parse --abbrev-ref HEAD 2>/dev/null || echo develop)}"
LOG="${ROOT}/bootstrap.log"

if [[ -z ${KEY} || ! -f ${KEY} ]]; then
  echo "usage: bash infra/bootstrap.sh <path to the .pem key you use for the EC2 instances>" >&2
  exit 2
fi
branch_re='^[A-Za-z0-9._/-]+$'
[[ ${BRANCH} =~ ${branch_re} ]] || { echo "unexpected branch name: ${BRANCH}" >&2; exit 2; }
git ls-remote --exit-code --heads "${REPO_URL}" "${BRANCH}" >/dev/null 2>&1 \
  || { echo "branch '${BRANCH}' is not on GitHub; push it or set BRANCH=develop" >&2; exit 2; }
chmod 600 "${KEY}" 2>/dev/null || true          # ssh refuses keys that others can read

exec > >(tee -a "${LOG}") 2>&1
CURRENT="start"
trap 'echo; echo "FAILED during: ${CURRENT}. Fix the cause and run the same command again; finished steps are skipped or redone safely."' ERR

SSH_OPTS=(-n -i "${KEY}" -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new
          -o ConnectTimeout=10 -o ServerAliveInterval=30 -o LogLevel=ERROR)
# shellcheck disable=SC2029  # the commands are built here on purpose, from validated values
remote() { local host="$1"; shift; ssh "${SSH_OPTS[@]}" "${SSH_USER}@${host}" "$@"; }
step() { CURRENT="$*"; printf '\n################ %s\n' "$*"; }

echo "bootstrap $(date -u +%FT%TZ) | branch ${BRANCH} | leader ${LEADER} | worker1 ${WORKER}"

step "1/6 SSH and repository"
for host in "${LEADER}" "${WORKER}"; do
  remote "${host}" "echo \"\$(hostname) reachable: \$(. /etc/os-release && echo \$PRETTY_NAME), \$(nproc) vCPU, \$(free -h | awk '/^Mem:/{print \$2}') RAM\""
  remote "${host}" "set -e
    command -v git >/dev/null || { sudo apt-get update -qq && sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq git >/dev/null; }
    if [ -d Sunrise-DevOps-L1/.git ]; then
      cd Sunrise-DevOps-L1 && git fetch -q origin && git checkout -q -B '${BRANCH}' 'origin/${BRANCH}'
    else
      git clone -q -b '${BRANCH}' '${REPO_URL}' Sunrise-DevOps-L1 && cd Sunrise-DevOps-L1
    fi
    echo \"  repo at \$(git log -1 --format='%h %s')\""
done

step "2/6 swarm-node-setup.sh on both nodes"
remote "${LEADER}" "cd Sunrise-DevOps-L1 && sudo bash infra/swarm-node-setup.sh swarm-leader"
remote "${WORKER}" "cd Sunrise-DevOps-L1 && sudo bash infra/swarm-node-setup.sh swarm-worker1"

step "3/6 ci-host-setup.sh on worker1 (Jenkins, SonarQube, .NET, Trivy; 5-15 minutes)"
remote "${WORKER}" "cd Sunrise-DevOps-L1 && sudo SWARM_LEADER_IP='${LEADER_PRIVATE_IP}' bash infra/ci-host-setup.sh"

step "4/6 swarm-leader-setup.sh on the leader"
PUBKEY="$(remote "${WORKER}" "sudo cat /root/sunrise-deploy-key/id_ed25519.pub")"
key_re='^ssh-ed25519 [A-Za-z0-9+/=]+ jenkins-deploy$'
[[ ${PUBKEY} =~ ${key_re} ]] || { echo "unexpected deploy public key: ${PUBKEY}"; false; }
remote "${LEADER}" "cd Sunrise-DevOps-L1 && sudo ADVERTISE_ADDR='${LEADER_PRIVATE_IP}' bash infra/swarm-leader-setup.sh '${PUBKEY}'"

step "5/6 worker1 in the swarm"
state="$(remote "${WORKER}" "sudo docker info --format '{{.Swarm.LocalNodeState}}'")"
if [[ ${state} == "active" ]]; then
  echo "  worker1 is already in a swarm"
else
  token="$(remote "${LEADER}" "sudo docker swarm join-token -q worker")"
  remote "${WORKER}" "sudo docker swarm join --token '${token}' '${LEADER_PRIVATE_IP}:2377'"
  unset token
fi
# Rotate after use, so no working join token is left behind (joined nodes are not affected).
remote "${LEADER}" "sudo docker swarm join-token --rotate -q worker >/dev/null"
echo "  worker join token rotated"

step "6/6 deploy path test and host reports"
if remote "${WORKER}" "sudo ssh -i /root/sunrise-deploy-key/id_ed25519 -o IdentitiesOnly=yes -o BatchMode=yes \
     -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/var/lib/jenkins/.ssh/known_hosts -o ConnectTimeout=10 \
     deploy@${LEADER_PRIVATE_IP} docker node ls" ; then
  echo "  deploy path OK: Jenkins on worker1 can run docker on the leader as 'deploy'"
else
  echo "  deploy path NOT working. Usual causes: the leader does not accept SSH from worker1 (on AWS:"
  echo "  the leader's security group needs port 22 from worker1's private IP), or the leader's host key"
  echo "  was not trusted yet. After fixing, run this script again."
fi
for host in "${LEADER}" "${WORKER}"; do
  echo
  remote "${host}" "cd Sunrise-DevOps-L1 && sudo SWARM_LEADER_IP='${LEADER_PRIVATE_IP}' bash infra/check-host.sh"
done

CURRENT="done"
cat <<EOF

################ Done
Jenkins:   http://${WORKER}:8090   unlock: ssh to worker1, then  sudo cat /var/lib/jenkins/secrets/initialAdminPassword
SonarQube: http://${WORKER}:9000   admin / admin, change it at once
API keys:  on the leader,  sudo cat /var/lib/sunrise-devops/api-keys.txt  -> password manager -> sudo shred -u that file
App:       staging http://${LEADER}:8081, production http://${LEADER}:8080 (after the first deploys)
Then follow README sections 3-6 (SonarQube, GitHub tokens, Jenkins, GitHub settings).
Log saved to ${LOG}
EOF
