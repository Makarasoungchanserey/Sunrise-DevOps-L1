#!/usr/bin/env bash
# =============================================================================
# infra/ci-host-setup.sh - set up the CI tools: Jenkins LTS, Docker, .NET 10 SDK,
# SonarScanner for .NET, Trivy and SonarQube Community Build (+ PostgreSQL).
#
# This project runs them on swarm-worker1, next to the app (after swarm-node-setup.sh):
#   swarm-worker1$ sudo bash infra/ci-host-setup.sh
# The script works unchanged on a dedicated CI instance too.
#
# Ubuntu 24.04 (or 22.04). 8 GB RAM recommended (t3.large); with 4 GB the script adds a 4 GB
# swap file; below that it stops. 20 GB or more free disk.
# Jenkins listens on 8090 because the app's 8080/8081 are published on every Swarm node.
# Optional overrides:
#   SWARM_LEADER_IP=10.0.0.110   leader's private IP (for Jenkins' SSH known_hosts)
#   JENKINS_PORT=8090            any free port except 8080/8081
#   TRIVY_VERSION=0.76.1         pin a current release; never 0.69.4 (CVE-2026-33634)
#   SONARSCANNER_VERSION=12.1.0  needs SonarQube Server 2025.1+ / Community Build 25.1+
# Safe to run again.
# =============================================================================
set -euo pipefail
SWARM_LEADER_IP="${SWARM_LEADER_IP:-10.0.0.110}"
JENKINS_PORT="${JENKINS_PORT:-8090}"
TRIVY_VERSION="${TRIVY_VERSION:-0.76.1}"
SONARSCANNER_VERSION="${SONARSCANNER_VERSION:-12.1.0}"
PLUGIN_MANAGER_VERSION="2.16.0"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=infra/lib.sh
source "${HERE}/lib.sh"
# Some commands below run as the jenkins user, who cannot open the caller's home folder (Ubuntu home
# folders are 0750), so work from / rather than from the repository checkout. All paths are absolute.
cd /

require_root
require_ubuntu
[[ ${TRIVY_VERSION} != "0.69.4" ]] || die "Trivy 0.69.4 was a malicious release (CVE-2026-33634); pick another version"
[[ ${JENKINS_PORT} =~ ^[0-9]{2,5}$ ]] || die "JENKINS_PORT must be a port number"
ip_re='^([0-9]{1,3}\.){3}[0-9]{1,3}$'
[[ ${SWARM_LEADER_IP} =~ ${ip_re} ]] || die "SWARM_LEADER_IP must be an IPv4 address"
[[ ${JENKINS_PORT} != "8080" && ${JENKINS_PORT} != "8081" ]] \
  || die "JENKINS_PORT ${JENKINS_PORT} clashes with the app: Swarm publishes 8080 and 8081 on every node"
# shellcheck disable=SC1091
. /etc/os-release
export DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1

step "Memory and disk"
mem_mb=$(( $(awk '/^MemTotal:/{print $2}' /proc/meminfo) / 1024 ))
swap_mb=$(( $(awk '/^SwapTotal:/{print $2}' /proc/meminfo) / 1024 ))
if (( mem_mb < 3500 )); then
  die "${mem_mb} MB RAM is too little for Jenkins + SonarQube; resize this instance (t3.large, 8 GB, recommended)"
elif (( mem_mb < 7500 )); then
  if (( swap_mb == 0 )); then
    fallocate -l 4G /swapfile
    chmod 600 /swapfile
    mkswap /swapfile >/dev/null
    swapon /swapfile
    grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
    echo 'vm.swappiness=10' > /etc/sysctl.d/99-swap.conf
    ok "added a 4 GB swap file"
  else
    ok "${swap_mb} MB swap already present"
  fi
  warn "${mem_mb} MB RAM works with swap, but builds will be slow; 8 GB is recommended"
else
  ok "${mem_mb} MB RAM"
fi
free_gb="$(df -BG --output=avail / | tail -n 1 | tr -dc '0-9')"
if (( free_gb >= 20 )); then
  ok "${free_gb} GB free on /"
else
  warn "only ${free_gb} GB free on /; 20 GB or more is recommended (images, SonarQube data, Trivy database)"
fi

step "Base packages"
apt-get update -qq
apt_install ca-certificates curl git openssl fontconfig openjdk-21-jre
ok "$(java -version 2>&1 | head -n 1)"

step "Docker Engine"
install_docker
configure_docker_logs
if [[ "$(docker info --format '{{.Swarm.ControlAvailable}}' 2>/dev/null)" == "true" ]]; then
  warn "this node is a Swarm manager: builds here can stall the swarm, and the jenkins user's Docker access could change the whole cluster. swarm-worker1 is the recommended place."
fi
install -d -m 755 /etc/cron.weekly
cat > /etc/cron.weekly/docker-builder-prune <<'EOF'
#!/bin/sh
# Written by infra/ci-host-setup.sh: drop Docker build cache older than a week.
# Build cache only: images used by Swarm services and containers are not touched.
docker builder prune -f --filter until=168h >/dev/null 2>&1
EOF
chmod 755 /etc/cron.weekly/docker-builder-prune
ok "weekly build-cache cleanup scheduled"

step "Jenkins LTS"
if dpkg -s jenkins >/dev/null 2>&1; then
  ok "Jenkins already installed"
else
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://pkg.jenkins.io/debian-stable/jenkins.io-2026.key -o /etc/apt/keyrings/jenkins-keyring.asc
  echo "deb [signed-by=/etc/apt/keyrings/jenkins-keyring.asc] https://pkg.jenkins.io/debian-stable binary/" \
    > /etc/apt/sources.list.d/jenkins.list
  apt-get update -qq
  apt_install jenkins
  ok "Jenkins installed"
fi
usermod -aG docker jenkins
ok "jenkins user can run Docker (the docker group is root-equivalent on this host)"
if [[ ${JENKINS_PORT} != "8080" ]]; then
  install -d /etc/systemd/system/jenkins.service.d
  printf '[Service]\nEnvironment="JENKINS_PORT=%s"\n' "${JENKINS_PORT}" > /etc/systemd/system/jenkins.service.d/override.conf
  systemctl daemon-reload
  ok "Jenkins will listen on port ${JENKINS_PORT}"
fi

step "Jenkins plugins"
jpm="/opt/jenkins-plugin-manager-${PLUGIN_MANAGER_VERSION}.jar"
[[ -f ${jpm} ]] || curl -fsSL -o "${jpm}" \
  "https://github.com/jenkinsci/plugin-installation-manager-tool/releases/download/${PLUGIN_MANAGER_VERSION}/jenkins-plugin-manager-${PLUGIN_MANAGER_VERSION}.jar"
install -d -o jenkins -g jenkins /var/lib/jenkins/plugins
java -jar "${jpm}" --war /usr/share/java/jenkins.war \
  --plugin-download-directory /var/lib/jenkins/plugins \
  --plugin-file "${HERE}/jenkins-plugins.txt" >/tmp/jenkins-plugins.log 2>&1 \
  || { tail -n 20 /tmp/jenkins-plugins.log; die "plugin download failed (full log: /tmp/jenkins-plugins.log)"; }
chown -R jenkins:jenkins /var/lib/jenkins/plugins
ok "$(wc -l < "${HERE}/jenkins-plugins.txt") plugins and their dependencies downloaded"

step "Built-in node label 'docker'"
# The Jenkinsfile asks for `agent { label 'docker' }`. With no separate agent the controller runs
# the builds, so this startup script gives the built-in node that label.
install -d -o jenkins -g jenkins /var/lib/jenkins/init.groovy.d
cat > /var/lib/jenkins/init.groovy.d/10-builtin-node-label.groovy <<'EOF'
// Written by infra/ci-host-setup.sh: lets `agent { label 'docker' }` run on the built-in node.
import jenkins.model.Jenkins
def jenkins = Jenkins.get()
def labels = (jenkins.labelString ?: '').split() as List
if (!labels.contains('docker')) {
  jenkins.setLabelString((labels + ['docker']).join(' '))
}
EOF
chown jenkins:jenkins /var/lib/jenkins/init.groovy.d/10-builtin-node-label.groovy
ok "applied at every Jenkins start"

step "Jenkins global variable SWARM_LEADER_IP=${SWARM_LEADER_IP}"
# The Jenkinsfile deploys to env.SWARM_LEADER_IP, so the same pipeline works on AWS and on local VMs.
cat > /var/lib/jenkins/init.groovy.d/20-swarm-leader-ip.groovy <<EOF
// Written by infra/ci-host-setup.sh: the Swarm leader the pipeline deploys to.
import hudson.slaves.EnvironmentVariablesNodeProperty
import jenkins.model.Jenkins
def jenkins = Jenkins.get()
def props = jenkins.globalNodeProperties
def envProp = props.get(EnvironmentVariablesNodeProperty)
if (envProp == null) {
  envProp = new EnvironmentVariablesNodeProperty()
  props.add(envProp)
}
if (envProp.envVars.get('SWARM_LEADER_IP') != '${SWARM_LEADER_IP}') {
  envProp.envVars.put('SWARM_LEADER_IP', '${SWARM_LEADER_IP}')
  jenkins.save()
}
EOF
chown jenkins:jenkins /var/lib/jenkins/init.groovy.d/20-swarm-leader-ip.groovy
ok "set at every Jenkins start (Manage Jenkins -> System -> Global properties)"

step ".NET 10 SDK and SonarScanner for .NET ${SONARSCANNER_VERSION}"
if ! apt-cache show dotnet-sdk-10.0 >/dev/null 2>&1; then
  # 24.04 ships .NET 10 in noble-updates; older releases get it from Canonical's backports PPA.
  apt_install software-properties-common
  add-apt-repository -y ppa:dotnet/backports >/dev/null
  apt-get update -qq
fi
apt_install dotnet-sdk-10.0
ok ".NET SDK $(dotnet --version)"
jenkins_dotnet() {
  sudo -u jenkins -H env DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1 DOTNET_GENERATE_ASPNET_CERTIFICATE=false dotnet "$@"
}
# Reinstall every time: cheap, and it repairs a half-finished install from an earlier run.
jenkins_dotnet tool uninstall --global dotnet-sonarscanner >/dev/null 2>&1 || true
jenkins_dotnet tool install --global dotnet-sonarscanner --version "${SONARSCANNER_VERSION}" >/dev/null
[[ -x /var/lib/jenkins/.dotnet/tools/dotnet-sonarscanner ]] || die "dotnet-sonarscanner did not install for the jenkins user"
ok "dotnet-sonarscanner ${SONARSCANNER_VERSION} for the jenkins user (~/.dotnet/tools)"

step "Trivy ${TRIVY_VERSION} (pinned, checksum verified)"
if trivy --version 2>/dev/null | grep -qx "Version: ${TRIVY_VERSION}"; then
  ok "Trivy ${TRIVY_VERSION} already installed"
else
  case "$(dpkg --print-architecture)" in
    amd64) arch="64bit" ;;
    arm64) arch="ARM64" ;;
    *) die "unsupported CPU architecture for Trivy" ;;
  esac
  deb="trivy_${TRIVY_VERSION}_Linux-${arch}.deb"
  tmp="$(mktemp -d)"
  base="https://github.com/aquasecurity/trivy/releases/download/v${TRIVY_VERSION}"
  curl -fsSL -o "${tmp}/${deb}" "${base}/${deb}"
  curl -fsSL -o "${tmp}/checksums.txt" "${base}/trivy_${TRIVY_VERSION}_checksums.txt"
  (cd "${tmp}" && grep " ${deb}\$" checksums.txt | sha256sum -c - >/dev/null) || die "Trivy checksum mismatch"
  dpkg -i "${tmp}/${deb}" >/dev/null
  rm -rf "${tmp}"
  ok "$(trivy --version | head -n 1)"
fi
if sudo -u jenkins -H trivy image --download-db-only --no-progress >/dev/null 2>&1; then
  ok "vulnerability database cached for the jenkins user"
else
  warn "could not pre-download the Trivy database; the first pipeline run will download it"
fi

step "SonarQube Community Build + PostgreSQL"
printf 'vm.max_map_count=524288\nfs.file-max=131072\n' > /etc/sysctl.d/99-sonarqube.conf
sysctl --system >/dev/null
install -d -m 0750 /opt/sonarqube
if [[ ! -f /opt/sonarqube/.env ]]; then
  printf 'SONAR_DB_PASSWORD=%s\n' "$(openssl rand -hex 24)" > /opt/sonarqube/.env
  chmod 600 /opt/sonarqube/.env
fi
cat > /opt/sonarqube/compose.yml <<'EOF'
# SonarQube Community Build with PostgreSQL. Pin the image to the version shown in the UI footer.
services:
  sonarqube:
    image: sonarqube:community
    depends_on: [db]
    environment:
      SONAR_JDBC_URL: jdbc:postgresql://db:5432/sonar
      SONAR_JDBC_USERNAME: sonar
      SONAR_JDBC_PASSWORD: ${SONAR_DB_PASSWORD}
    ports:
      - "9000:9000"
    ulimits:
      nofile: { soft: 131072, hard: 131072 }
      nproc: 8192
    volumes:
      - sonarqube_data:/opt/sonarqube/data
      - sonarqube_extensions:/opt/sonarqube/extensions
      - sonarqube_logs:/opt/sonarqube/logs
    restart: unless-stopped
  db:
    image: postgres:16
    environment:
      POSTGRES_USER: sonar
      POSTGRES_PASSWORD: ${SONAR_DB_PASSWORD}
      POSTGRES_DB: sonar
    volumes:
      - postgresql:/var/lib/postgresql/data
    restart: unless-stopped
volumes:
  sonarqube_data:
  sonarqube_extensions:
  sonarqube_logs:
  postgresql:
EOF
docker compose -f /opt/sonarqube/compose.yml up -d >/dev/null 2>&1
for _ in $(seq 1 60); do
  curl -fs http://localhost:9000/api/system/status 2>/dev/null | grep -q '"status":"UP"' && break
  sleep 5
done
if curl -fs http://localhost:9000/api/system/status 2>/dev/null | grep -q '"status":"UP"'; then
  ok "SonarQube is UP on port 9000"
else
  warn "SonarQube is not UP yet; check: sudo docker compose -f /opt/sonarqube/compose.yml logs sonarqube"
fi

step "Deploy key: Jenkins -> Swarm leader (${SWARM_LEADER_IP})"
keydir=/root/sunrise-deploy-key
if [[ ! -f ${keydir}/id_ed25519 ]]; then
  install -d -m 700 "${keydir}"
  ssh-keygen -q -t ed25519 -N "" -C jenkins-deploy -f "${keydir}/id_ed25519"
fi
install -d -m 700 -o jenkins -g jenkins /var/lib/jenkins/.ssh
known=/var/lib/jenkins/.ssh/known_hosts
touch "${known}"
if ssh-keygen -F "${SWARM_LEADER_IP}" -f "${known}" >/dev/null 2>&1; then
  ok "leader host key already trusted"
elif ssh-keyscan -T 5 -t ed25519 "${SWARM_LEADER_IP}" > "${keydir}/leader_hostkey" 2>/dev/null && [[ -s ${keydir}/leader_hostkey ]]; then
  cat "${keydir}/leader_hostkey" >> "${known}"
  ok "leader host key trusted: $(ssh-keygen -lf "${keydir}/leader_hostkey" | awk '{print $2}')"
  echo "    Compare with the leader: sudo ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub"
else
  warn "could not reach ${SWARM_LEADER_IP}:22; the leader must accept SSH from this host (on AWS: its security group), then rerun"
fi
chown jenkins:jenkins "${known}"
chmod 600 "${known}"

step "Restart Jenkins"
systemctl restart jenkins
for _ in $(seq 1 60); do
  curl -s -o /dev/null "http://localhost:${JENKINS_PORT}/login" && break
  sleep 5
done
ok "Jenkins is $(systemctl is-active jenkins) on port ${JENKINS_PORT}"

step "Next"
echo "    1. Public key for the leader (safe to share):"
echo "         $(cat "${keydir}/id_ed25519.pub")"
echo "       On the leader: sudo bash infra/swarm-leader-setup.sh \"<that whole line>\""
echo "    2. Jenkins:   http://<this host's public IP>:${JENKINS_PORT}"
echo "       Unlock password: sudo cat /var/lib/jenkins/secrets/initialAdminPassword"
echo "       In the wizard choose 'Select plugins to install' -> None: the plugins are already installed."
echo "    3. SonarQube: http://<this host's public IP>:9000  (admin / admin, change it at once)"
echo "    4. The private key for the Jenkins credential 'swarm-deploy-ssh':"
echo "         sudo cat ${keydir}/id_ed25519"
echo "       After saving it in Jenkins: sudo shred -u ${keydir}/id_ed25519"
