// =============================================================================
// Jenkinsfile - Sunrise-DevOps-L1 (.NET 10 web app)
// GitHub (GitFlow) -> Jenkins -> SonarQube Quality Gate -> Trivy -> GitHub Container Registry -> Docker Swarm
//
//   feature/*, release/*, hotfix/*, PRs, main : build, test, SAST, scans           (nothing pushed)
//   develop                                   : ... + push develop-<sha> -> staging  (webapp-staging, port 8081)
//   tag vX.Y[.Z] on main                      : ... + push vX.Y -> approval -> prod   (webapp-prod, port 8080)
//
// Agent label 'docker': .NET 10 SDK, dotnet-sonarscanner, Docker CLI + buildx, Trivy, git, curl, ssh.
// Plugins: Pipeline, Git, GitHub Branch Source, Basic Branch Build Strategies, SonarQube Scanner,
//          Credentials Binding, SSH Agent, Lockable Resources, MSTest, Timestamper, AnsiColor, Workspace Cleanup.
// =============================================================================

pipeline {
  agent { label 'docker' }

  options {
    timestamps()
    ansiColor('xterm')
    disableConcurrentBuilds()
    buildDiscarder(logRotator(numToKeepStr: '30', artifactNumToKeepStr: '10'))
    timeout(time: 60, unit: 'MINUTES')
  }

  environment {
    // ---- «CUSTOMIZE» ---------------------------------------------------------
    SOLUTION      = 'WebApp.slnx'
    REGISTRY      = 'ghcr.io'
    IMAGE_REPO    = 'ghcr.io/makarasoungchanserey/sunrise-devops-l1'     // must be lowercase
    SONAR_PROJECT = 'webapp'
    // Swarm leader's private IP: the Jenkins global variable SWARM_LEADER_IP, which
    // infra/ci-host-setup.sh sets (local VMs or AWS); 10.0.0.110 if it is missing.
    SWARM_MANAGER = "${env.SWARM_LEADER_IP ?: '10.0.0.110'}"
    SWARM_USER    = 'deploy'
    STACK_FILE    = 'deploy/docker-stack.yml'
    // ---------------------------------------------------------------------------
    DOTNET_CLI_TELEMETRY_OPTOUT = '1'
    DOTNET_NOLOGO               = '1'
  }

  stages {

    stage('Init: GitFlow policy & version') {
      steps {
        script {
          env.SHORT_SHA = sh(script: 'git rev-parse --short=8 HEAD', returnStdout: true).trim()

          if (env.TAG_NAME) {
            // Production release: vX.Y or vX.Y.Z, and the tagged commit must be on main.
            if (!(env.TAG_NAME ==~ /^v\d+\.\d+(\.\d+)?$/)) {
              error "Tag '${env.TAG_NAME}' is not a release tag (vX.Y or vX.Y.Z)"
            }
            withCredentials([gitUsernamePassword(credentialsId: 'github-checkout', gitToolName: 'Default')]) {
              sh '''
                git fetch --no-tags origin +refs/heads/main:refs/remotes/origin/main
                git merge-base --is-ancestor HEAD origin/main \
                  || { echo "Release tags must point at a commit on main"; exit 1; }
              '''
            }
            env.IMAGE_TAG     = env.TAG_NAME
            env.DEPLOY_TARGET = 'production'
          } else {
            // Branch and pull-request builds: enforce GitFlow names and PR targets.
            def source = env.CHANGE_BRANCH ?: env.BRANCH_NAME
            if (!(source ==~ /^(main|develop|feature\/[A-Za-z0-9._-]+|release\/\d+\.\d+(\.\d+)?|hotfix\/\d+\.\d+(\.\d+)?)$/)) {
              error "Branch '${source}' breaks GitFlow naming: main, develop, feature/<topic>, release/X.Y, hotfix/X.Y.Z"
            }
            if (env.CHANGE_TARGET) {
              def allowed = [feature: ['develop'], release: ['main', 'develop'], hotfix: ['main', 'develop']]
              def kind = source.split('/')[0]
              if (!allowed[kind]?.contains(env.CHANGE_TARGET)) {
                error "GitFlow: a pull request from '${source}' into '${env.CHANGE_TARGET}' is not allowed"
              }
            }
            if (env.BRANCH_NAME == 'develop') {
              env.IMAGE_TAG     = "develop-${env.SHORT_SHA}"
              env.DEPLOY_TARGET = 'staging'
            } else {
              env.IMAGE_TAG     = "ci-${env.SHORT_SHA}"          // built and scanned, never pushed
              env.DEPLOY_TARGET = 'none'
            }
          }
          currentBuild.displayName = "#${env.BUILD_NUMBER} ${env.IMAGE_TAG}"
          echo "Image ${env.IMAGE_REPO}:${env.IMAGE_TAG} -> ${env.DEPLOY_TARGET}"
        }
      }
    }

    stage('Trivy: dependencies, secrets, Dockerfile') {
      steps {
        sh '''
          mkdir -p reports
          trivy fs --scanners vuln,secret,misconfig \
            --severity HIGH,CRITICAL --ignore-unfixed --exit-code 1 \
            --no-progress --format table --output reports/trivy-fs.txt .
        '''
      }
      post { always { sh 'cat reports/trivy-fs.txt 2>/dev/null || true' } }
    }

    stage('Lint, build, test & SonarQube analysis') {
      steps {
        withSonarQubeEnv('SonarQube') {
          sh '''
            set +x                                    # keep the token out of the xtrace output
            export PATH="$PATH:$HOME/.dotnet/tools"
            echo "--- lint (whitespace/formatting)"
            dotnet format whitespace . --folder --verify-no-changes
            echo "--- SonarQube begin"
            # sonar.qualitygate.wait: the end step polls SonarQube for the gate result, so SonarQube
            # needs no webhook back to Jenkins (it refuses private addresses such as 10.x by default).
            dotnet sonarscanner begin /k:"$SONAR_PROJECT" /v:"$IMAGE_TAG" \
              /d:sonar.host.url="$SONAR_HOST_URL" /d:sonar.token="$SONAR_AUTH_TOKEN" \
              /d:sonar.qualitygate.wait=true /d:sonar.qualitygate.timeout=600 \
              /d:sonar.cs.opencover.reportsPaths="TestResults/**/coverage.opencover.xml" \
              /d:sonar.cs.vstest.reportsPaths="TestResults/*.trx"
            echo "--- restore, build, unit tests with coverage"
            dotnet restore "$SOLUTION"
            dotnet build "$SOLUTION" -c Release --no-restore
            dotnet test "$SOLUTION" -c Release --no-build \
              --logger trx --results-directory TestResults \
              --collect:"XPlat Code Coverage;Format=opencover"
          '''
        }
      }
      post {
        always { mstest testResultsFile: 'TestResults/*.trx', keepLongStdio: true, failOnError: false }
      }
    }

    stage('Quality Gate') {
      options { timeout(time: 15, unit: 'MINUTES') }
      steps {
        withSonarQubeEnv('SonarQube') {
          sh '''
            set +x
            export PATH="$PATH:$HOME/.dotnet/tools"
            # Uploads the analysis, then waits for SonarQube's verdict: a failed gate fails this stage.
            dotnet sonarscanner end /d:sonar.token="$SONAR_AUTH_TOKEN"
          '''
        }
      }
    }

    stage('Docker build') {
      steps {
        sh '''
          docker build --pull \
            --build-arg APP_VERSION="$IMAGE_TAG" \
            --label org.opencontainers.image.version="$IMAGE_TAG" \
            --label org.opencontainers.image.revision="$GIT_COMMIT" \
            --label org.opencontainers.image.source="https://github.com/Makarasoungchanserey/Sunrise-DevOps-L1" \
            --label org.opencontainers.image.created="$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
            -t "$IMAGE_REPO:$IMAGE_TAG" .
        '''
      }
    }

    stage('Trivy: image scan') {
      steps {
        sh '''
          # Report: HIGH and CRITICAL, archived with the build
          trivy image --no-progress --severity HIGH,CRITICAL \
            --format table --output reports/trivy-image.txt "$IMAGE_REPO:$IMAGE_TAG"
          # Gate: any CRITICAL with a fix available fails the build
          trivy image --no-progress --skip-db-update --severity CRITICAL --ignore-unfixed \
            --exit-code 1 "$IMAGE_REPO:$IMAGE_TAG"
        '''
      }
      post { always { sh 'cat reports/trivy-image.txt 2>/dev/null || true' } }
    }

    stage('Push to GitHub Container Registry') {
      when { not { environment name: 'DEPLOY_TARGET', value: 'none' } }
      steps {
        withEnv(["DOCKER_CONFIG=${env.WORKSPACE}/.docker"]) {       // per-build login, nothing left in ~/.docker
          withCredentials([usernamePassword(credentialsId: 'ghcr-push',
                                            usernameVariable: 'REG_USER', passwordVariable: 'REG_TOKEN')]) {
            sh '''
              set +x
              printf '%s' "$REG_TOKEN" | docker login "$REGISTRY" -u "$REG_USER" --password-stdin
              if [ "$DEPLOY_TARGET" = production ] && docker manifest inspect "$IMAGE_REPO:$IMAGE_TAG" >/dev/null 2>&1; then
                echo "$IMAGE_TAG already exists: release tags are write-once, deploying the existing image"
              else
                docker push "$IMAGE_REPO:$IMAGE_TAG"
              fi
              docker logout "$REGISTRY"
            '''
          }
        }
      }
    }

    stage('Deploy to staging') {
      when {
        beforeOptions true
        environment name: 'DEPLOY_TARGET', value: 'staging'
      }
      options { lock(resource: 'swarm-webapp-staging') }
      environment {
        STACK                  = 'webapp-staging'
        PUBLISHED_PORT         = '8081'
        REPLICAS               = '1'
        ASPNETCORE_ENVIRONMENT = 'Staging'
        API_KEY_SECRET         = 'webapp_staging_api_key_v1'
      }
      steps { deployToSwarm() }
    }

    stage('Deploy to production') {
      when {
        beforeOptions true
        beforeInput true
        environment name: 'DEPLOY_TARGET', value: 'production'
      }
      options {
        timeout(time: 30, unit: 'MINUTES')          // approval window, then the build aborts
        lock(resource: 'swarm-webapp-prod')
      }
      input {
        message "Deploy ${env.TAG_NAME} to production (webapp-prod, port 8080)?"   // TAG_NAME is set before the stage starts; IMAGE_TAG is not
        ok 'Deploy'
        submitter 'admin'                           // «CUSTOMIZE» Jenkins user IDs allowed to approve
      }
      environment {
        STACK                  = 'webapp-prod'
        PUBLISHED_PORT         = '8080'
        REPLICAS               = '2'
        ASPNETCORE_ENVIRONMENT = 'Production'
        API_KEY_SECRET         = 'webapp_prod_api_key_v1'
      }
      steps { deployToSwarm() }
    }
  }

  post {
    always {
      archiveArtifacts artifacts: 'reports/**', allowEmptyArchive: true
      sh 'docker image rm -f "$IMAGE_REPO:$IMAGE_TAG" >/dev/null 2>&1 || true'
      cleanWs(deleteDirs: true, notFailBuild: true)
    }
    success { echo "Done: ${env.IMAGE_TAG} -> ${env.DEPLOY_TARGET}" }
    failure { echo 'Failed: open the red stage log. GitHub shows the commit status as failed.' }
  }
}

// Shared by both deploy stages: read-only registry token + SSH key to the leader, then the rollout script.
def deployToSwarm() {
  withCredentials([usernamePassword(credentialsId: 'ghcr-pull',
                                    usernameVariable: 'PULL_USER', passwordVariable: 'PULL_TOKEN')]) {
    sshagent(credentials: ['swarm-deploy-ssh']) {
      sh 'bash scripts/deploy.sh'
    }
  }
}
