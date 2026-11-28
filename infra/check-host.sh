#!/usr/bin/env bash
# =============================================================================
# infra/check-host.sh - read-only health report for any of the three hosts.
#
#   sudo bash infra/check-host.sh
#
# Prints versions, Swarm state, services and listening ports. It prints no tokens,
# keys or passwords, so the output is safe to share when asking for help.
# =============================================================================
set -uo pipefail
cd /    # the jenkins checks below cannot read the caller's home folder
line() { printf '%-28s %s\n' "$1" "$2"; }
have() { command -v "$1" >/dev/null 2>&1; }

echo "== $(hostname) | $(. /etc/os-release && echo "${PRETTY_NAME}") | $(date -u +%FT%TZ)"
line "clock synchronized" "$(timedatectl show -p NTPSynchronized --value 2>/dev/null || echo unknown)"
line "memory" "$(free -h | awk '/^Mem:/{print $2" total, "$7" available"}'); swap $(free -h | awk '/^Swap:/{print $2}')"
line "disk (/)" "$(df -h / | awk 'NR==2{print $4" free of "$2}')"

if have docker; then
  line "docker" "$(docker version --format '{{.Server.Version}}' 2>/dev/null || echo 'installed, daemon not reachable')"
  swarm="$(docker info --format '{{.Swarm.LocalNodeState}}' 2>/dev/null)"
  line "swarm state" "${swarm:-unknown}"
  if [[ "$(docker info --format '{{.Swarm.ControlAvailable}}' 2>/dev/null)" == "true" ]]; then
    line "swarm role" "manager, address $(docker node inspect self --format '{{.ManagerStatus.Addr}}')"
    echo "-- nodes"; docker node ls
    echo "-- services"; docker service ls
    echo "-- secrets (names only)"; docker secret ls --format '{{.Name}}'
  elif [[ ${swarm} == "active" ]]; then
    line "swarm role" "worker"
  fi
  echo "-- containers"; docker ps --format '{{.Names}}\t{{.Image}}\t{{.Status}}'
else
  line "docker" "not installed"
fi

if systemctl list-unit-files jenkins.service >/dev/null 2>&1 && systemctl cat jenkins >/dev/null 2>&1; then
  line "jenkins" "$(systemctl is-active jenkins) ($(dpkg-query -W -f='${Version}' jenkins 2>/dev/null))"
  line "jenkins in docker group" "$(id -nG jenkins 2>/dev/null | grep -qw docker && echo yes || echo NO)"
  line "jenkins plugins" "$(find /var/lib/jenkins/plugins -maxdepth 1 \( -name '*.jpi' -o -name '*.hpi' \) 2>/dev/null | wc -l) installed"
  line "dotnet-sonarscanner" "$(ls /var/lib/jenkins/.dotnet/tools/dotnet-sonarscanner >/dev/null 2>&1 && echo present || echo MISSING)"
  line "leader in known_hosts" "$(sudo -u jenkins ssh-keygen -F "${SWARM_LEADER_IP:-10.0.0.110}" >/dev/null 2>&1 && echo yes || echo NO)"
fi
have dotnet && line ".NET SDK" "$(dotnet --version 2>/dev/null)"
have trivy && line "trivy" "$(trivy --version 2>/dev/null | head -n 1)"
have java && line "java" "$(java -version 2>&1 | head -n 1)"
if curl -fs http://localhost:9000/api/system/status >/dev/null 2>&1; then
  line "sonarqube" "$(curl -fs http://localhost:9000/api/system/status)"
fi

echo "-- listening ports of interest"
ss -lntu 2>/dev/null | awk 'NR==1 || $5 ~ /:(22|2377|7946|4789|8080|8081|8090|9000)$/'
