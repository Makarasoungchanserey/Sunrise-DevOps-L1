# Sunrise-DevOps-L1

DevOps final project: a .NET 10 web app delivered by a Jenkins pipeline with GitFlow,
SonarQube, Trivy, GitHub Container Registry (GHCR) and a two-node Docker Swarm.

```
GitHub (GitFlow, PRs) --webhook--> Jenkins --> Trivy fs --> build + test + SonarQube --> Quality Gate
   --> docker build --> Trivy image --> push to GHCR --> Swarm staging (develop) / production (tag + approval)
```

| Git event | Pipeline result |
|---|---|
| PR `feature/*` → `develop`, PR `release/*` or `hotfix/*` → `main` or `develop`, push to `main` | build, test, SonarQube, Trivy; image `ci-<sha8>` built and scanned, never pushed |
| merge into `develop` | image `develop-<sha8>` pushed, deployed to **staging**, `webapp-staging`, port **8081**, 1 replica |
| tag `vX.Y` or `vX.Y.Z` on a commit on `main` | image `vX.Y` pushed (write-once), manual approval, **production**, `webapp-prod`, port **8080**, 2 replicas |

## Repository layout

| Path | Purpose |
|---|---|
| `src/WebApp` | Minimal API: `/` (status page, refreshes every 3 s), `/healthz`, `/version`, `/api/admin/info` (needs `X-Api-Key`) |
| `tests/WebApp.Tests` | xUnit unit and endpoint tests |
| `Jenkinsfile` | Declarative multibranch pipeline |
| `Dockerfile` | Multi-stage build, non-root ASP.NET runtime image |
| `deploy/docker-stack.yml` | One Swarm stack file for staging and production |
| `scripts/deploy.sh` | Rollout, smoke test and rollback, called by Jenkins |
| `infra/*.sh` | Host setup scripts: Swarm nodes, Swarm leader, Jenkins + SonarQube (`ci-host-setup.sh`, run on worker1), health check; `bootstrap.sh` runs them all from your laptop |
| `.trivyignore` | Accepted risks, each with an owner and an expiry date |

## Local development

Requires the .NET 10 SDK.

```bash
dotnet test WebApp.slnx                           # unit + endpoint tests
dotnet format whitespace . --folder --verify-no-changes   # the pipeline's lint step
dotnet run --project src/WebApp                   # prints the local URL
```

To try the admin endpoint, give the app a key the same way Swarm does, as a file named `App__ApiKey`.
`secrets/` is git-ignored, and `SECRETS_DIR` must be an absolute path:

```bash
mkdir -p secrets && printf 'dev-key' > secrets/App__ApiKey
SECRETS_DIR="$PWD/secrets" dotnet run --project src/WebApp
curl -H 'X-Api-Key: dev-key' http://localhost:<port>/api/admin/info
```

## GitFlow rules

| Branch | Created from | Merges into (by PR) | Name pattern |
|---|---|---|---|
| `feature/<topic>` | `develop` | `develop` | `feature/login-page` |
| `release/X.Y` | `develop` | `main`, then `develop` | `release/1.0` |
| `hotfix/X.Y.Z` | `main` | `main`, then `develop` | `hotfix/1.0.1` |

The pipeline's first stage fails any branch whose name breaks this pattern and any PR that targets
the wrong branch. Use **Create a merge commit** for release and hotfix PRs. That keeps the tagged
commit on `main`, which the tag check requires.

## Setup, in order

Two Ubuntu 24.04 (or 22.04) EC2 instances in one VPC. Jenkins and SonarQube run on worker1, next to
the app, so no third instance is needed:

| Host | Public IP | Private IP | Runs |
|---|---|---|---|
| `swarm-leader` | 44.204.103.75 | 10.0.0.110 | Swarm manager, app replicas |
| `swarm-worker1` | 3.85.110.123 | 10.0.1.99 | Swarm worker, app replicas, **Jenkins (8090)**, **SonarQube (9000)** |

Why worker1 and not the leader: a heavy build on the only manager can stall the whole swarm, and on a
worker the `jenkins` user's Docker access cannot change the swarm. Jenkins uses port 8090 because
Swarm publishes the app's 8080 and 8081 on every node.

Worker1 needs **8 GB of RAM (t3.large)** and 20 GB or more of free disk. With 4 GB the setup script
adds a 4 GB swap file and builds are slow; below 4 GB it stops. To resize: stop the instance, change
its instance type, start it. The private IP stays the same; the public IP changes unless the instance
has an Elastic IP, and then the URLs below and the GitHub webhook need the new address.

### 1. Security groups

| On | Port | Source |
|---|---|---|
| both nodes | 22 | your IP |
| leader | 22 | 10.0.1.99/32 (Jenkins deploys over SSH) |
| both nodes | 2377/tcp, 7946/tcp+udp, 4789/udp | the other node |
| both nodes | 8080 (production), 8081 (staging) | your IP and users; 10.0.1.99/32 (smoke test) |
| worker1 | 8090 (Jenkins) | your IP and GitHub's hook ranges (see step 6) |
| worker1 | 9000 (SonarQube) | your IP |

### 2. Run the scripts

**One command from your laptop** (macOS or Linux) runs every step below over SSH, in order, and
saves the output to `bootstrap.log` (no secrets in it):

```bash
git clone -b develop https://github.com/Makarasoungchanserey/Sunrise-DevOps-L1.git
cd Sunrise-DevOps-L1
bash infra/bootstrap.sh ~/path/to/your-ec2-key.pem      # SSH user: ubuntu (SSH_USER=... to change)
```

Or run them by hand: clone this repository on both nodes (`git clone https://github.com/Makarasoungchanserey/Sunrise-DevOps-L1.git`),
`cd` into it, then:

```bash
# both nodes
sudo bash infra/swarm-node-setup.sh swarm-leader      # on the leader
sudo bash infra/swarm-node-setup.sh swarm-worker1     # on worker1

# worker1: Jenkins (8090), plugins, .NET SDK, SonarScanner, Trivy, SonarQube (9000); prints a public key
sudo bash infra/ci-host-setup.sh

# leader: swarm, token rotation, deploy user, API-key secrets
sudo bash infra/swarm-leader-setup.sh "ssh-ed25519 AAAA... jenkins-deploy"

# worker1: only if it is not in the swarm yet, run the join command the leader printed

# both nodes: a report that is safe to share
sudo bash infra/check-host.sh
```

Each script can run again safely. The leader script saves the two API keys to
`/var/lib/sunrise-devops/api-keys.txt` (root only): copy them to a password manager, then
`sudo shred -u` the file. The join command it prints holds a secret token, so don't paste it anywhere.

### 3. SonarQube (http://3.85.110.123:9000)

1. Log in as `admin` / `admin` and set a new password.
2. Create a local project with the key `webapp` and main branch `main`.
3. Under the project's settings, open **New Code** and pick **Number of days: 30**. Every build has
   its own version, so the default "previous version" would only look at the latest change.
4. **My Account → Security**: generate a token for the project. This is the `sonarqube-token` credential.

No SonarQube webhook is needed. The pipeline's Quality Gate stage asks SonarQube for the result
(`sonar.qualitygate.wait`) instead of waiting for a callback, which current SonarQube versions refuse
to send to private addresses such as 10.0.1.99 unless you loosen a security setting.

Community Build analyses one branch per project, so every branch's results land in the same project.
The Quality Gate still blocks each build.

### 4. GitHub tokens

| Token | Type | Permissions | Jenkins credential |
|---|---|---|---|
| checkout + PR status | fine-grained, this repo only | Contents: read, Pull requests: read, Commit statuses: read and write | `github-checkout` |
| image push | classic | `write:packages`. GitHub ticks `repo` along with it; untick it | `ghcr-push` |
| image pull | classic | `read:packages` only | `ghcr-pull` |

Give every token an expiry date and note it in your calendar.

### 5. Jenkins (http://3.85.110.123:8090)

1. Unlock with `sudo cat /var/lib/jenkins/secrets/initialAdminPassword`. Choose **Select plugins to
   install → None**, because the script installed them. Create the admin user with the ID `admin`,
   or change `submitter` in the Jenkinsfile to match.
2. **Manage Jenkins → Credentials → System → Global**:

   | ID | Kind | Value |
   |---|---|---|
   | `github-checkout` | Username with password | GitHub username + fine-grained token |
   | `github-webhook-secret` | Secret text | random, also entered in the GitHub webhook |
   | `ghcr-push` | Username with password | GitHub username + push token |
   | `ghcr-pull` | Username with password | GitHub username + pull token |
   | `sonarqube-token` | Secret text | SonarQube token |
   | `swarm-deploy-ssh` | SSH Username with private key | user `deploy`, key from `sudo cat /root/sunrise-deploy-key/id_ed25519` |

   Then delete the key file on worker1: `sudo shred -u /root/sunrise-deploy-key/id_ed25519`.
3. **Manage Jenkins → System**:
   - **SonarQube servers**: name `SonarQube` (the Jenkinsfile uses this name), URL `http://localhost:9000`,
     token `sonarqube-token`.
   - **GitHub → Advanced → Shared secrets**: add `github-webhook-secret`.
   - **Jenkins URL**: `http://3.85.110.123:8090/`.
4. **New Item → Multibranch Pipeline**, name `sunrise-devops-l1`:
   - Branch source **GitHub**, credentials `github-checkout`,
     URL `https://github.com/Makarasoungchanserey/Sunrise-DevOps-L1`.
   - Behaviours:
     - **Discover branches**: exclude branches that are also filed as PRs.
     - **Discover pull requests from origin**: merge with the target branch.
     - Remove **Discover pull requests from forks**. A fork's PR would otherwise run code on a host
       where builds can use Docker.
     - Add **Discover tags**.
   - Build strategies (add all three or branches stop building):
     - **Regular branches**
     - **Change requests**
     - **Tags**, ignoring tags older than 7 days
   - Scan trigger: periodically, 1 day. The webhook does the real triggering.

The built-in node already has the `docker` label that the Jenkinsfile needs. The setup script adds it
at every Jenkins start.

### 6. GitHub repository settings

- **Webhook** (Settings → Webhooks):
  - Payload URL: `http://3.85.110.123:8090/github-webhook/`, type `application/json`.
  - Secret: the `github-webhook-secret` value.
  - Events: pushes, pull requests, and branch or tag creation and deletion.
  - Allow GitHub's hook ranges into port 8090 on worker1. Current list: `curl -s https://api.github.com/meta | jq .hooks`.
    In November 2026 it was 192.30.252.0/22, 185.199.108.0/22, 140.82.112.0/20, 143.55.64.0/20,
    9.234.98.160/28, 9.234.98.176/28 and 9.234.106.48/28.
- **Rulesets** (Settings → Rules). These need a public repository, or GitHub Pro for a private one:
  - `main-develop`, targeting `main` and `develop`:
    - require a pull request;
    - require the status check `continuous-integration/jenkins/pr-merge`. Add it after the first PR build has reported;
    - block force pushes;
    - restrict deletions.
  - `release-tags`, targeting tags `v*`:
    - restrict creations, updates and deletions;
    - bypass list: Repository admin.

## First release

```bash
# 1. feature work: open a PR feature/<topic> -> develop; merge when Jenkins is green
#    -> develop-<sha8> runs on http://44.204.103.75:8081 (staging; any node's IP works)
git switch develop && git pull
git switch -c release/0.1 && git push -u origin release/0.1
# 2. open a PR release/0.1 -> main, merge it with a merge commit, then tag main:
git switch main && git pull
git tag -a v0.1 -m "Release 0.1" && git push origin v0.1
# 3. Jenkins builds v0.1 and waits. Approve "Deploy" -> http://44.204.103.75:8080 (production)
# 4. open a PR release/0.1 -> develop so develop gets the release changes
```

## Runbook

| Situation | Action |
|---|---|
| A rollout fails | Nothing to do: Swarm rolls back on failed health checks, and `deploy.sh` rolls back if the smoke test fails. Read the red stage log. |
| Bad release already live | `docker service rollback webapp-prod_webapp` on the leader, or rebuild an older tag's build in Jenkins. Tags are write-once, so it redeploys the image that was released. |
| Check what runs | `curl http://44.204.103.75:8080/version`; on the leader, `docker stack ps webapp-prod` |
| Builds are slow or killed | Worker1 is short of memory: `free -h`, `docker stats --no-stream`. Resize it to t3.large, or run one build at a time |
| Quality Gate stage fails | Open the SonarQube link in the stage log for the failed conditions. A timeout means SonarQube is down: `sudo docker compose -f /opt/sonarqube/compose.yml ps` on worker1 |
| Rotate an API key | `openssl rand -hex 24 \| docker secret create webapp_prod_api_key_v2 -`, set `API_KEY_SECRET` to v2 in the Jenkinsfile, release, then `docker secret rm webapp_prod_api_key_v1` |
| Trivy finding with no fix yet | Add it to `.trivyignore` with an owner, reason and `exp:` date, through a PR |
| Token expires | Create a new token, update the Jenkins credential, revoke the old one |

## Later improvements

- Lock NuGet versions: add `<RestorePackagesWithLockFile>true</RestorePackagesWithLockFile>` to
  `Directory.Build.props`, run `dotnet restore`, commit the `packages.lock.json` files, and add
  `--locked-mode` to the restore commands in the Jenkinsfile and Dockerfile.
- Move Jenkins and SonarQube to their own instance (`infra/ci-host-setup.sh` works there unchanged),
  run builds on a separate agent instead of the controller, and put Jenkins behind HTTPS.
- Use a GitHub App instead of the fine-grained token.
- Run three manager nodes. With one manager the swarm can't be changed while the leader is down;
  three managers survive the loss of one.
- Produce an SBOM (`trivy image --format cyclonedx`) and sign images with cosign.
