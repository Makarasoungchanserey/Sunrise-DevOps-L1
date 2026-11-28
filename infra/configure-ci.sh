#!/usr/bin/env bash
# =============================================================================
# infra/configure-ci.sh - configure SonarQube and Jenkins in one go, from your laptop.
#
#   mac$ bash infra/configure-ci.sh
#
# It asks for (typing is hidden; nothing is printed, logged or put on a command line):
#   - a new SonarQube admin password and a Jenkins admin password
#   - three GitHub tokens; it opens the GitHub pages for them with the settings filled in
# Then:
#   GitHub     checks each token's access and reads your username from it
#   SonarQube  changes the admin password, creates project 'webapp' (main branch main, new code =
#              last 30 days) and generates an analysis token for Jenkins            (Web API)
#   Jenkins    ends the setup wizard, sets user 'admin', adds the credentials github-checkout,
#              ghcr-push, ghcr-pull, sonarqube-token and swarm-deploy-ssh, the SonarQube server
#              and the multibranch job 'sunrise-devops-l1', which scans GitHub every minute
#              (infra/jenkins/sunrise-setup.groovy, run once at Jenkins start-up)
#
# Reads the machines from local-vms.env (written by infra/local-vms.sh). For AWS, set
# WORKER=<worker1 public IP> KEY=<.pem> [SSH_USER=ubuntu] [SCAN_INTERVAL=1d] instead.
# Safe to run again (for example to change a password or replace a token).
# Works with the bash 3.2 that ships with macOS.
# =============================================================================
set -Eeuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GITHUB_API="${GITHUB_API:-https://api.github.com}"
OWNER="Makarasoungchanserey"
REPO="Sunrise-DevOps-L1"
SSH_USER="${SSH_USER:-ubuntu}"
if [[ -f ${ROOT}/local-vms.env ]]; then
  # shellcheck disable=SC1091
  . "${ROOT}/local-vms.env"
  SCAN_INTERVAL="${SCAN_INTERVAL:-1m}"   # GitHub cannot reach VMs on the Mac: poll every minute
fi
SCAN_INTERVAL="${SCAN_INTERVAL:-1d}"     # on AWS the GitHub webhook triggers builds
WORKER="${WORKER:-}"
KEY="${KEY:-}"

die()  { printf '\nERROR: %s\n' "$*" >&2; exit 1; }
step() { printf '\n==> %s\n' "$*"; }
ok()   { printf '    ok: %s\n' "$*"; }
warn() { printf '    WARNING: %s\n' "$*"; }

[[ -n ${WORKER} && -n ${KEY} && -f ${KEY} ]] \
  || die "run infra/local-vms.sh first (it writes local-vms.env), or set WORKER=<worker1 address> KEY=<ssh key file>"
JENKINS="http://${WORKER}:8090"
SONAR="http://${WORKER}:9000"

# Secrets travel to curl in a private config file and to the VM over SSH standard input,
# so they never appear in a process list or in shell history.
CFG="$(mktemp)"
chmod 600 "${CFG}"
trap 'rm -f "${CFG}"' EXIT
quote() { local v="${1//\\/\\\\}"; v="${v//\"/\\\"}"; printf '"%s"' "${v}"; }
curl_cfg() {   # $1: curl config lines (may hold secrets); the rest: curl arguments
  printf '%s\n' "$1" > "${CFG}"
  local rc=0
  curl -sS --max-time 30 -K "${CFG}" "${@:2}" || rc=$?
  : > "${CFG}"
  return "${rc}"
}
wssh() { ssh -i "${KEY}" -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 \
             -o LogLevel=ERROR "${SSH_USER}@${WORKER}" "$@"; }
ask_secret() {   # $1: variable name, $2: prompt, $3: "confirm" to ask twice
  local a b
  while true; do
    read -r -s -p "    $2: " a; echo
    [[ -n ${a} ]] || { echo "    (empty, try again)"; continue; }
    if [[ ${3:-} == confirm ]]; then
      read -r -s -p "    again, to confirm: " b; echo
      [[ ${a} == "${b}" ]] || { echo "    (they differ, try again)"; continue; }
    fi
    break
  done
  printf -v "$1" '%s' "${a}"
}
b64() { printf '%s' "$1" | base64 | tr -d '\n'; }

step "Checking the machines"
[[ "$(curl -s --max-time 10 "${SONAR}/api/system/status" | sed -n 's/.*"status": *"\([A-Z]*\)".*/\1/p')" == "UP" ]] \
  || die "SonarQube at ${SONAR} is not UP (is worker1 running? multipass start --all)"
ok "SonarQube is UP at ${SONAR}"
curl -s -o /dev/null --max-time 10 "${JENKINS}/login" || die "Jenkins at ${JENKINS} does not answer"
ok "Jenkins answers at ${JENKINS}"
wssh "sudo test -f /root/sunrise-deploy-key/id_ed25519" || die "deploy key missing on worker1; run infra/local-vms.sh again"
ok "SSH to worker1 works and the deploy key is there"

step "GitHub tokens"
fine_url="https://github.com/settings/personal-access-tokens/new?name=sunrise-jenkins&description=Jenkins%3A+checkout+and+commit+statuses+for+${REPO}&expires_in=90&contents=read&pull_requests=read&statuses=write"
push_url="https://github.com/settings/tokens/new?scopes=write:packages&description=sunrise-ghcr-push"
pull_url="https://github.com/settings/tokens/new?scopes=read:packages&description=sunrise-ghcr-pull"
cat <<EOF
    Create three tokens (90-day expiry), copying each one when GitHub shows it:
      1. sunrise-jenkins (fine-grained): under "Repository access" choose "Only select repositories"
         -> ${REPO}. Contents: read, Pull requests: read, Commit statuses: read and write are filled in.
         ${fine_url}
      2. sunrise-ghcr-push (classic): only write:packages (with the read:packages it includes).
         If "repo" is ticked as well, untick it.
         ${push_url}
      3. sunrise-ghcr-pull (classic): only read:packages.
         ${pull_url}
EOF
if [[ "$(uname -s)" == "Darwin" ]]; then
  read -r -p "    Press Enter to open the three pages in your browser (or type s to skip): " answer
  if [[ ${answer} != s ]]; then
    open "${fine_url}"
    open "${push_url}"
    open "${pull_url}"
  fi
fi
echo
gh_get() {   # $1: token, $2: API path -> prints "HTTP-status scopes login"
  local headers body code scopes login
  headers="$(mktemp)"
  body="$(curl_cfg "header = $(quote "Authorization: Bearer $1")" -D "${headers}" -H "Accept: application/vnd.github+json" \
            -w '\n%{http_code}' "${GITHUB_API}$2" || true)"
  code="$(printf '%s' "${body}" | tail -n 1)"
  scopes="$(tr -d '\r' < "${headers}" | sed -n 's/^[Xx]-[Oo][Aa]uth-[Ss]copes: *//p' | tr -d ' ')"
  login="$(printf '%s' "${body}" | sed -n 's/.*"login": *"\([^"]*\)".*/\1/p' | head -n 1)"
  rm -f "${headers}"
  printf '%s %s %s' "${code:-000}" "${scopes:--}" "${login:--}"
}
refused() {   # $1: token, $2: expected prefix, $3: HTTP status. Shows only the length and the prefix.
  if [[ $3 == 000 ]]; then
    echo "    Could not reach GitHub (no answer). Check the Mac's internet connection."
    return
  fi
  echo "    GitHub did not accept this token (HTTP $3). What you pasted is ${#1} characters long and starts"
  echo "    with '${1:0:4}'; it should start with '$2' (fine-grained tokens are 93 characters, classic ones 40)."
  echo "    Copy the token again: GitHub shows it only once, so if"
  echo "    that page is closed, open the token in GitHub settings and click Regenerate."
}

echo "    Paste each token when asked. Each one is checked right away; you can paste it again if needed."
while true; do
  ask_secret GH_CHECKOUT "Token 1, sunrise-jenkins (github_pat_...)"
  read -r code scopes GH_USER <<< "$(gh_get "${GH_CHECKOUT}" /user)"
  if [[ ${code} != 200 || ${GH_USER} == "-" ]]; then refused "${GH_CHECKOUT}" github_pat_ "${code}"; continue; fi
  if [[ ${scopes} != "-" || ${GH_CHECKOUT} != github_pat_* ]]; then
    echo "    This is a classic token (scopes: ${scopes}). Token 1 must be the fine-grained sunrise-jenkins token,"
    echo "    limited to ${REPO}, so that Jenkins cannot touch your other repositories. Make it here:"
    echo "    ${fine_url}"
    continue
  fi
  read -r code _ _ <<< "$(gh_get "${GH_CHECKOUT}" "/repos/${OWNER}/${REPO}")"
  if [[ ${code} == 200 ]]; then break; fi
  echo "    The token is valid but cannot read ${OWNER}/${REPO} (HTTP ${code}): give it access to that repository."
done
ok "token 1 works for ${OWNER}/${REPO} (user ${GH_USER})"

extra_scopes() {   # $1: allowed scopes, $2: the token's scopes (both comma lists) -> prints the others
  local out="" sc IFS=,
  for sc in $2; do
    [[ ",$1," == *",${sc},"* ]] || out="${out:+${out}, }${sc}"
  done
  printf '%s' "${out}"
}

while true; do
  ask_secret GH_PUSH "Token 2, sunrise-ghcr-push (ghp_...)"
  if [[ ${GH_PUSH} == "${GH_CHECKOUT}" ]]; then echo "    That is token 1 again. Token 2 is a separate classic token."; continue; fi
  read -r code scopes _ <<< "$(gh_get "${GH_PUSH}" /user)"
  if [[ ${code} != 200 ]]; then refused "${GH_PUSH}" ghp_ "${code}"; continue; fi
  if [[ ",${scopes}," != *",write:packages,"* ]]; then
    echo "    This token lacks write:packages (it has: ${scopes}). Make one with write:packages, then paste it."
    continue
  fi
  extra="$(extra_scopes "write:packages,read:packages" "${scopes}")"
  [[ -z ${extra} ]] && break
  echo "    This token can also do: ${extra}."
  echo "    Jenkins needs only write:packages; a narrower token limits the damage if it ever leaks."
  read -r -p "    Use it anyway? [y/N] " answer
  [[ ${answer} == [yY] ]] && break
done
ok "token 2 has write:packages"

while true; do
  ask_secret GH_PULL "Token 3, sunrise-ghcr-pull (ghp_...)"
  if [[ ${GH_PULL} == "${GH_CHECKOUT}" || ${GH_PULL} == "${GH_PUSH}" ]]; then echo "    That token was already used above. Token 3 is a separate read-only token."; continue; fi
  read -r code scopes _ <<< "$(gh_get "${GH_PULL}" /user)"
  if [[ ${code} != 200 ]]; then refused "${GH_PULL}" ghp_ "${code}"; continue; fi
  [[ ${scopes} == "read:packages" ]] && break
  if [[ ",${scopes}," != *",read:packages,"* && ",${scopes}," != *",write:packages,"* ]]; then
    echo "    This token cannot read packages (it has: ${scopes}). Make one with read:packages, then paste it."
  else
    echo "    This token can do more than pull images: $(extra_scopes "read:packages" "${scopes}")."
    echo "    The pull token is handed to the Swarm nodes, so it must have read:packages and nothing else."
    echo "    Make one here, then paste it: ${pull_url}"
  fi
done
ok "token 3 has read:packages"

step "Passwords"
echo "    SonarQube requires 12+ characters with upper and lower case, a digit and a special character."
upper='[A-Z]'; lower='[a-z]'; digit='[0-9]'; special='[^A-Za-z0-9]'
while true; do
  ask_secret SONAR_PW "New SonarQube admin password" confirm
  if (( ${#SONAR_PW} >= 12 )) && [[ ${SONAR_PW} =~ ${upper} && ${SONAR_PW} =~ ${lower} && ${SONAR_PW} =~ ${digit} && ${SONAR_PW} =~ ${special} ]]; then
    break
  fi
  echo "    (too weak for SonarQube, try again)"
done
ask_secret JENKINS_PW "Jenkins password for user 'admin'" confirm

step "SonarQube: admin password, project 'webapp', analysis token"
sq_valid() { curl_cfg "user = $(quote "admin:$1")" "${SONAR}/api/authentication/validate" | grep -Eq '"valid": *true'; }
if sq_valid "${SONAR_PW}"; then
  ok "admin password already set to this one"
elif sq_valid "admin"; then
  code="$(curl_cfg "user = $(quote "admin:admin")
data-urlencode = $(quote "password=${SONAR_PW}")" -o /dev/null -w '%{http_code}' \
          --data-urlencode login=admin --data-urlencode previousPassword=admin "${SONAR}/api/users/change_password")"
  [[ ${code} == 204 ]] || die "SonarQube refused the new password (HTTP ${code})"
  ok "admin password changed"
else
  die "SonarQube's admin password is neither 'admin' nor the one you typed; run again with the current one"
fi
AUTH="user = $(quote "admin:${SONAR_PW}")"
if curl_cfg "${AUTH}" "${SONAR}/api/projects/search?projects=webapp" | grep -Eq '"key": *"webapp"'; then
  ok "project webapp exists"
else
  code="$(curl_cfg "${AUTH}" -o /dev/null -w '%{http_code}' --data project=webapp --data name=webapp --data mainBranch=main \
            "${SONAR}/api/projects/create")"
  [[ ${code} == 200 ]] || die "could not create project webapp (HTTP ${code})"
  ok "project webapp created (main branch: main)"
fi
code="$(curl_cfg "${AUTH}" -o /dev/null -w '%{http_code}' --data project=webapp --data type=NUMBER_OF_DAYS --data value=30 \
          "${SONAR}/api/new_code_periods/set")"
if [[ ${code} == 204 || ${code} == 200 ]]; then ok "new code = last 30 days"; else warn "could not set the new code period (HTTP ${code}); set it in the project settings"; fi
curl_cfg "${AUTH}" -o /dev/null --data name=jenkins "${SONAR}/api/user_tokens/revoke" || true
SONAR_TOKEN="$(curl_cfg "${AUTH}" --data name=jenkins --data type=PROJECT_ANALYSIS_TOKEN --data projectKey=webapp \
                 "${SONAR}/api/user_tokens/generate" | sed -n 's/.*"token": *"\([^"]*\)".*/\1/p')"
[[ -n ${SONAR_TOKEN} ]] || die "SonarQube did not return an analysis token"
ok "analysis token 'jenkins' generated for project webapp (goes straight to Jenkins)"

step "Jenkins: credentials, SonarQube server, job (applied at the next start-up)"
{
  echo "JENKINS_ADMIN_PASSWORD=$(b64 "${JENKINS_PW}")"
  echo "JENKINS_URL=$(b64 "${JENKINS}/")"
  echo "SCAN_INTERVAL=$(b64 "${SCAN_INTERVAL}")"
  echo "GITHUB_USER=$(b64 "${GH_USER}")"
  echo "GITHUB_CHECKOUT_TOKEN=$(b64 "${GH_CHECKOUT}")"
  echo "GHCR_PUSH_TOKEN=$(b64 "${GH_PUSH}")"
  echo "GHCR_PULL_TOKEN=$(b64 "${GH_PULL}")"
  echo "SONAR_TOKEN=$(b64 "${SONAR_TOKEN}")"
} | wssh "set -e
  d=/var/lib/jenkins/sunrise-setup
  sudo install -d -m 700 -o jenkins -g jenkins \$d
  sudo rm -f \$d/result.txt
  sudo sh -c 'umask 077; cat > /var/lib/jenkins/sunrise-setup/secrets.b64'
  sudo install -m 600 -o jenkins -g jenkins /root/sunrise-deploy-key/id_ed25519 \$d/deploy_key
  sudo chown jenkins:jenkins \$d/secrets.b64"
ok "secrets stored on worker1 for the jenkins user only"
wssh "sudo sh -c 'cat > /var/lib/jenkins/init.groovy.d/30-sunrise-setup.groovy' && sudo chown jenkins:jenkins /var/lib/jenkins/init.groovy.d/30-sunrise-setup.groovy" \
  < "${ROOT}/infra/jenkins/sunrise-setup.groovy"
wssh "sudo mkdir -p /etc/systemd/system/jenkins.service.d && printf '[Service]\nEnvironment=\"JAVA_OPTS=-Djava.awt.headless=true -Djenkins.install.runSetupWizard=false\"\n' \
      | sudo tee /etc/systemd/system/jenkins.service.d/10-sunrise.conf >/dev/null && sudo systemctl daemon-reload && sudo systemctl restart jenkins"
ok "Jenkins restarting"

result=""
for _ in $(seq 1 60); do
  result="$(wssh "sudo cat /var/lib/jenkins/sunrise-setup/result.txt 2>/dev/null" || true)"
  [[ ${result} == *"DONE:"* ]] && break
  sleep 5
done
[[ -n ${result} ]] || die "Jenkins did not report back in 5 minutes. Look at: ssh to worker1, then sudo journalctl -u jenkins -n 100"
printf '%s\n' "${result}" | sed 's/^/    /'
[[ ${result} == *"DONE: ok"* ]] || die "some Jenkins steps failed (above). Send me those lines; rerunning after a fix is safe."

step "Verifying as user admin"
for _ in $(seq 1 24); do
  code="$(curl_cfg "user = $(quote "admin:${JENKINS_PW}")" -o /dev/null -w '%{http_code}' "${JENKINS}/job/sunrise-devops-l1/api/json" || true)"
  [[ ${code} == 200 ]] && break
  sleep 5
done
[[ ${code} == 200 ]] || die "could not open the job as admin (HTTP ${code})"
ok "logged in as admin; job sunrise-devops-l1 exists"
anon="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "${JENKINS}/job/sunrise-devops-l1/api/json" || true)"
if [[ ${anon} == 403 || ${anon} == 401 ]]; then ok "anonymous access is refused (HTTP ${anon})"; else warn "anonymous access returned HTTP ${anon}"; fi

cat <<EOF

==> Done
Jenkins    ${JENKINS}            user admin
           The job scans GitHub now and then every ${SCAN_INTERVAL}; develop builds first
           and deploys to staging: http://${LEADER:-<leader>}:8081
SonarQube  ${SONAR}            user admin, project webapp
Next:      GitHub settings (README section 6): the rulesets for main, develop and v* tags.
EOF
