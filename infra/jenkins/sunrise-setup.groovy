// =============================================================================
// infra/jenkins/sunrise-setup.groovy - one-shot Jenkins configuration for Sunrise-DevOps-L1.
//
// infra/configure-ci.sh copies this to $JENKINS_HOME/init.groovy.d/30-sunrise-setup.groovy, puts the
// secrets in $JENKINS_HOME/sunrise-setup/ (readable by the jenkins user only) and restarts Jenkins.
// At start-up this script:
//   - sets the password of user 'admin', requires login for everything, ends the setup wizard
//   - sets the Jenkins URL
//   - adds or updates the credentials: github-checkout, ghcr-push, ghcr-pull, sonarqube-token,
//     swarm-deploy-ssh
//   - configures the SonarQube server 'SonarQube' (http://localhost:9000)
//   - creates or updates the multibranch job 'sunrise-devops-l1'
// It writes one line per step to sunrise-setup/result.txt, with any secret value masked. When every
// step succeeds it wipes the secrets and deletes itself; otherwise they stay so a rerun can retry.
// Plugin classes are loaded by name, so a missing or changed class fails one step, not the script.
// =============================================================================
import hudson.security.FullControlOnceLoggedInAuthorizationStrategy
import hudson.security.HudsonPrivateSecurityRealm
import hudson.util.Secret
import jenkins.model.Jenkins
import jenkins.model.JenkinsLocationConfiguration

def jenkins = Jenkins.get()
def dir = new File(jenkins.rootDir, 'sunrise-setup')
def secretsFile = new File(dir, 'secrets.b64')
def keyFile = new File(dir, 'deploy_key')
def resultFile = new File(dir, 'result.txt')
def selfFile = new File(jenkins.rootDir, 'init.groovy.d/30-sunrise-setup.groovy')
if (!secretsFile.exists()) {
  return                                    // nothing to apply
}

def s = [:]
secretsFile.eachLine { String line ->
  int i = line.indexOf('=')
  if (i > 0) {
    s[line.substring(0, i)] = new String(line.substring(i + 1).trim().decodeBase64(), 'UTF-8')
  }
}
def mask = { String text ->
  String out = text ?: ''
  s.values().each { String v -> if (v != null && v.length() >= 4) { out = out.replace(v, '***') } }
  out
}
def cls = { String name -> Class.forName(name, true, jenkins.pluginManager.uberClassLoader) }
def lines = []
def failed = false
def step = { String name, Closure body ->
  try {
    body()
    lines << "ok: ${name}"
  } catch (Throwable e) {
    failed = true
    lines << "FAILED: ${name}: ${e.getClass().simpleName}: ${e.message}"
  }
}

step('admin user, login required, setup wizard finished') {
  def realm = (jenkins.securityRealm instanceof HudsonPrivateSecurityRealm) ?
      jenkins.securityRealm : new HudsonPrivateSecurityRealm(false)
  def user = realm.getUser('admin')
  if (user == null) {
    realm.createAccount('admin', s.JENKINS_ADMIN_PASSWORD)
  } else {
    user.addProperty(HudsonPrivateSecurityRealm.Details.fromPlainPassword(s.JENKINS_ADMIN_PASSWORD))
    user.save()
  }
  jenkins.securityRealm = realm
  def auth = new FullControlOnceLoggedInAuthorizationStrategy()
  auth.allowAnonymousRead = false
  jenkins.authorizationStrategy = auth
  jenkins.setInstallState(cls('jenkins.install.InstallState').INITIAL_SETUP_COMPLETED)
  jenkins.save()
  new File(jenkins.rootDir, 'secrets/initialAdminPassword').delete()
}

step('Jenkins URL') {
  def location = JenkinsLocationConfiguration.get()
  location.url = s.JENKINS_URL
  location.save()
}

step('credentials') {
  def scope = cls('com.cloudbees.plugins.credentials.CredentialsScope').GLOBAL
  def store = cls('com.cloudbees.plugins.credentials.SystemCredentialsProvider').getInstance().store
  def domain = cls('com.cloudbees.plugins.credentials.domains.Domain').global()
  def upsert = { c ->
    def existing = store.getCredentials(domain).find { it.id == c.id }
    if (existing) { store.updateCredentials(domain, existing, c) } else { store.addCredentials(domain, c) }
  }
  def userPass = cls('com.cloudbees.plugins.credentials.impl.UsernamePasswordCredentialsImpl')
  upsert(userPass.newInstance(scope, 'github-checkout', 'GitHub: checkout and commit statuses (fine-grained token)',
                              s.GITHUB_USER, s.GITHUB_CHECKOUT_TOKEN))
  upsert(userPass.newInstance(scope, 'ghcr-push', 'GHCR push (classic token, write:packages)',
                              s.GITHUB_USER, s.GHCR_PUSH_TOKEN))
  upsert(userPass.newInstance(scope, 'ghcr-pull', 'GHCR pull (classic token, read:packages)',
                              s.GITHUB_USER, s.GHCR_PULL_TOKEN))
  upsert(cls('org.jenkinsci.plugins.plaincredentials.impl.StringCredentialsImpl').newInstance(
      scope, 'sonarqube-token', 'SonarQube analysis token (project webapp)', Secret.fromString(s.SONAR_TOKEN)))
  def sshKey = cls('com.cloudbees.jenkins.plugins.sshcredentials.impl.BasicSSHUserPrivateKey')
  def keySource = cls('com.cloudbees.jenkins.plugins.sshcredentials.impl.BasicSSHUserPrivateKey$DirectEntryPrivateKeySource')
      .newInstance(keyFile.getText('UTF-8'))
  upsert(sshKey.newInstance(scope, 'swarm-deploy-ssh', 'deploy', keySource, '', 'SSH key for deploy@swarm-leader'))
}

step('SonarQube server "SonarQube" -> http://localhost:9000') {
  def model = cls('org.jenkinsci.plugins.structs.describable.DescribableModel')
  def installationClass = cls('hudson.plugins.sonar.SonarInstallation')
  def args = [name: 'SonarQube', serverUrl: 'http://localhost:9000', credentialsId: 'sonarqube-token']
  def installation
  try {
    installation = model.of(installationClass).instantiate(args + [triggers: cls('hudson.plugins.sonar.model.TriggersConfig').newInstance()])
  } catch (Throwable ignored) {
    installation = model.of(installationClass).instantiate(args)
  }
  def config = jenkins.getDescriptorByType(cls('hudson.plugins.sonar.SonarGlobalConfiguration'))
  def array = java.lang.reflect.Array.newInstance(installationClass, 1)
  array[0] = installation
  config.setInstallations(array)
  config.save()
}

step('multibranch job sunrise-devops-l1') {
  def model = cls('org.jenkinsci.plugins.structs.describable.DescribableModel')
  def sourceClass = cls('org.jenkinsci.plugins.github_branch_source.GitHubSCMSource')
  def source
  try {
    source = sourceClass.newInstance('Makarasoungchanserey', 'Sunrise-DevOps-L1',
                                     'https://github.com/Makarasoungchanserey/Sunrise-DevOps-L1', true)
  } catch (Throwable ignored) {
    source = sourceClass.newInstance('Makarasoungchanserey', 'Sunrise-DevOps-L1')
  }
  source.id = 'sunrise-github'
  source.credentialsId = 'github-checkout'
  source.traits = [
    cls('org.jenkinsci.plugins.github_branch_source.BranchDiscoveryTrait').newInstance(1),           // skip branches that have a PR
    cls('org.jenkinsci.plugins.github_branch_source.OriginPullRequestDiscoveryTrait').newInstance(1), // PR merged with its target
    cls('org.jenkinsci.plugins.github_branch_source.TagDiscoveryTrait').newInstance(),
    // GitFlow: long-lived branches, release/hotfix branches, pull requests and release tags.
    // Feature branches are built through their pull request.
    cls('jenkins.scm.impl.trait.WildcardSCMHeadFilterTrait').newInstance('main develop release/* hotfix/* PR-* v*', ''),
  ]
  def strategies = [
    model.of(cls('jenkins.branch.buildstrategies.basic.BranchBuildStrategyImpl')).instantiate([:]),
    model.of(cls('jenkins.branch.buildstrategies.basic.ChangeRequestBuildStrategyImpl')).instantiate([ignoreTargetOnlyChanges: false]),
    model.of(cls('jenkins.branch.buildstrategies.basic.TagBuildStrategyImpl')).instantiate([atLeastDays: '', atMostDays: '7']),
  ]
  def branchSource = cls('jenkins.branch.BranchSource').newInstance(source)
  branchSource.buildStrategies = strategies

  def job = jenkins.getItem('sunrise-devops-l1')
  if (job == null) {
    job = jenkins.createProject(cls('org.jenkinsci.plugins.workflow.multibranch.WorkflowMultiBranchProject'), 'sunrise-devops-l1')
  }
  job.displayName = 'Sunrise-DevOps-L1'
  job.sourcesList.replaceBy([branchSource])
  job.addTrigger(cls('com.cloudbees.hudson.plugins.folder.computed.PeriodicFolderTrigger').newInstance(s.SCAN_INTERVAL ?: '1m'))
  job.orphanedItemStrategy = cls('com.cloudbees.hudson.plugins.folder.computed.DefaultOrphanedItemStrategy').newInstance(true, '', '20')
  job.save()
  try { job.scheduleBuild() } catch (Throwable ignored) { }   // first scan now; the trigger repeats it
}

if (!failed) {
  [secretsFile, keyFile].each { File f ->
    if (f.exists()) {
      f.bytes = new byte[(int) f.length()]                  // overwrite, then delete
      f.delete()
    }
  }
  selfFile.delete()
}
lines << (failed ? 'DONE: failed (secrets kept for a retry)' : 'DONE: ok (secrets wiped, this setup script removed)')
resultFile.text = lines.collect { mask(it.toString()) }.join('\n') + '\n'
