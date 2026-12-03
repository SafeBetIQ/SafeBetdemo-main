# M1B-P2B.4 -- pure, side-effect-free verification helpers shared by the apply scripts and the
# mocked unit tests (tests/pilot/execPack.Tests.ps1). No AWS calls, no file I/O. Each FAILS CLOSED
# (throws via Fail, from _guard.ps1) on any mismatch so the same logic is exercised in tests.

# ---- fixed, non-overridable Pilot constants (callers may NOT substitute these) ----
$script:PILOT_PROJECT       = 'safebet-iq-pilot-node20-build'
$script:PILOT_PROJECT_ARN   = 'arn:aws:codebuild:eu-west-1:046276255259:project/safebet-iq-pilot-node20-build'
$script:PILOT_SOURCE_BUCKET = 'safebet-iq-pilot-build'
$script:PILOT_REGION        = 'eu-west-1'
$script:PILOT_SUPABASE_URL  = 'https://umejmtnzxbmezraercdj.supabase.co'
$script:PILOT_CB_SERVICE_ROLE = 'arn:aws:iam::046276255259:role/safebet-iq-pilot-codebuild-role'
$script:PILOT_BUILDSPEC     = 'deploy/buildspec-pilot.yml'
# Runtime-secret variable names that must NEVER be a CodeBuild build input (any var type).
$script:FORBIDDEN_BUILD_VARS = @('SUPABASE_SERVICE_ROLE_KEY','SERVICE_ROLE_KEY','DATABASE_URL','PILOT_DB_URL','SUPABASE_JWT_SECRET','DB_PASSWORD')
# The ONLY StartBuild environment overrides the launcher may pass.
$script:APPROVED_START_OVERRIDES = @('SAFEBET_GIT_COMMIT','NEXT_PUBLIC_SUPABASE_URL','NEXT_PUBLIC_SUPABASE_ANON_KEY','SAFEBET_EB_VERSION')

# P2C.2A -- AWS CLI shorthand-argument builders. Each returns a SINGLE string so PowerShell binds it
# as ONE argument token. (An inline unquoted comma such as Key=name,Values=... is parsed by
# PowerShell as an ARRAY separator and splits the shorthand into multiple tokens, malforming the AWS
# request -- the defect this corrects.) Exercised by the AWS-argument-integrity tests.
function Get-PilotSecretNameFilter { return 'Key=name,Values=safebet-iq/pilot/supabase-service-role-key' }
function Get-PilotOwnershipTag     { return 'Key=project,Value=safebet-iq-pilot' }
function Get-PilotPabConfig        { return 'BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true' }

# Assert a CodeBuild project object matches the approved Pilot configuration AND that its
# project-level SAFEBET_APP_COMMIT equals the reviewed SHA. Pure (takes the parsed project object).
function Assert-PilotProjectConfig($proj, [string]$ReviewedSha) {
  if (-not $proj) { Fail "project not found" }
  if ($proj.name -ne $script:PILOT_PROJECT) { Fail "wrong project '$($proj.name)'" }
  if ($proj.serviceRole -ne $script:PILOT_CB_SERVICE_ROLE) { Fail "wrong service role '$($proj.serviceRole)'" }
  if ($proj.source.type -ne 'S3') { Fail "source type '$($proj.source.type)' != S3" }
  if ($proj.source.buildspec -ne $script:PILOT_BUILDSPEC) { Fail "wrong buildspec '$($proj.source.buildspec)'" }
  $expectedLoc = "$($script:PILOT_SOURCE_BUCKET)/pilot/source/$ReviewedSha.zip"
  if ($proj.source.location -ne $expectedLoc) { Fail "source location '$($proj.source.location)' != '$expectedLoc'" }
  if (-not $proj.environment -or -not $proj.environment.image) { Fail "project environment/runtime image missing" }
  if ($proj.artifacts.type -ne 'S3' -or $proj.artifacts.location -ne $script:PILOT_SOURCE_BUCKET) { Fail "wrong artifacts config" }
  # project-level SAFEBET_APP_COMMIT must equal ReviewedSha
  $appCommit = $null
  foreach ($ev in @($proj.environment.environmentVariables)) {
    if ($ev.name -eq 'SAFEBET_APP_COMMIT') { $appCommit = $ev.value }
    if ($ev.type -eq 'PLAINTEXT') { Assert-NotSecretVarName $ev.name }
  }
  if (-not $appCommit) { Fail "project SAFEBET_APP_COMMIT not set" }
  if ($appCommit -ne $ReviewedSha) { Fail "project SAFEBET_APP_COMMIT '$appCommit' != ReviewedSha '$ReviewedSha' (stale application authority)" }
}

function Assert-NotSecretVarName([string]$name) {
  foreach ($f in $script:FORBIDDEN_BUILD_VARS) { if ($name -match $f) { Fail "forbidden secret-bearing build variable '$name'" } }
}

# The launcher's StartBuild overrides: exactly the approved set, no forbidden names, URL fixed.
function Assert-StartBuildOverrides([hashtable]$overrides) {
  foreach ($k in $overrides.Keys) {
    if ($script:APPROVED_START_OVERRIDES -notcontains $k) { Fail "unapproved StartBuild override '$k'" }
    Assert-NotSecretVarName $k
  }
  if ($overrides['NEXT_PUBLIC_SUPABASE_URL'] -ne $script:PILOT_SUPABASE_URL) { Fail "NEXT_PUBLIC_SUPABASE_URL override is not the exact Pilot URL" }
  foreach ($req in @('SAFEBET_GIT_COMMIT','NEXT_PUBLIC_SUPABASE_URL','NEXT_PUBLIC_SUPABASE_ANON_KEY','SAFEBET_EB_VERSION')) {
    if (-not $overrides.ContainsKey($req) -or [string]::IsNullOrWhiteSpace([string]$overrides[$req])) { Fail "missing required StartBuild override '$req'" }
  }
  if ($overrides.ContainsKey('SAFEBET_APP_COMMIT')) { Fail "SAFEBET_APP_COMMIT must never be overridden at StartBuild" }
}

function Assert-Sha256([string]$label, [string]$actual, [string]$expected) {
  if ($expected -notmatch '^[0-9a-f]{64}$') { Fail "$label expected is not 64-hex" }
  if ($actual -ne $expected) { Fail "$label SHA-256 mismatch: actual '$actual' != expected '$expected'" }
}

# The explicitly-approved S3 object version must be used; refuse if caller passes none or if the
# resolved version does not match the approved one.
function Assert-SourceVersion([string]$expectedVersionId, [string]$resolvedVersionId) {
  if ([string]::IsNullOrWhiteSpace($expectedVersionId) -or $expectedVersionId -eq 'null') { Fail "ExpectedSourceVersionId is required (do not trust latest)" }
  if ($resolvedVersionId -ne $expectedVersionId) { Fail "S3 object version '$resolvedVersionId' != approved '$expectedVersionId'" }
}

# Expected vs observed simulation decision. ALLOW requires EvalDecision == 'allowed' EXACTLY; a
# missing/empty decision is a FAILURE (never treated as success). DENY requires a *Deny decision.
function Test-MatrixDecision([ValidateSet('allow','deny')][string]$expected, [string]$decision) {
  if ([string]::IsNullOrWhiteSpace($decision)) { return $false }  # missing result != success
  if ($expected -eq 'allow') { return ($decision -eq 'allowed') }
  return ($decision -match 'Deny')   # implicitDeny or explicitDeny
}

# 30-: never auto-delete versions. At the 5-version cap, STOP (HOLD) and require a separate owner
# decision. Returns $true if there is room to create a new version.
function Assert-PolicyVersionCapacity([int]$versionCount) {
  if ($versionCount -ge 5) {
    Fail "provisioner policy already has $versionCount versions (AWS max 5). HOLD: historical version retirement requires a separate explicit owner decision. This pack will NOT auto-delete a version."
  }
  return $true
}

# rollback: the captured pre-update CodeBuild config must be present and complete before restoring.
function Assert-CapturedProjectConfig($cfg) {
  if (-not $cfg) { Fail "captured pre-update config is missing -- cannot roll back without it" }
  foreach ($f in @('name','source','artifacts','environment')) {
    if (($cfg.PSObject.Properties.Name -notcontains $f) -or ($null -eq $cfg.$f)) { Fail "captured config missing '$f'" }
  }
}

# P2B.5 -- phase-aware expectation for the dedicated Pilot EC2 role's access to the Pilot secret.
# During BOOTSTRAP the PilotSecretRead policy is NOT yet attached (runtime secret injection disabled),
# so the role must be DENIED the Pilot secret. During RUNTIME (after 20 -EnableSecretRead) it is ALLOW.
function Get-PilotSecretExpectation([ValidateSet('bootstrap','runtime')][string]$phase) {
  if ($phase -eq 'runtime') { return 'allow' }
  return 'deny'
}

# P2B.5 -- is the PilotRuntime inline policy already NARROWED (stage-2)? True only when it contains an
# env-id-scoped prefix and NO broad resources/environments/* wildcard and NO unresolved placeholder.
function Test-RuntimeIsNarrowed([string]$policyJson) {
  if ([string]::IsNullOrWhiteSpace($policyJson)) { return $false }
  if ($policyJson -match 'resources/environments/\*') { return $false }
  if ($policyJson -match '__NONPILOT_ENV_ID_|__ENVIRONMENT_') { return $false }
  return ($policyJson -match 'resources/environments/e-[a-z0-9]+/')
}

# P2B.5 -- prevent stage-1 (broad) PilotRuntime from being RE-APPLIED after stage-2 narrowing, which
# would silently widen the live runtime policy back to the bootstrap breadth. Fails closed if narrowed.
function Assert-Stage1NotNarrowed([string]$currentRuntimeJson) {
  if (Test-RuntimeIsNarrowed $currentRuntimeJson) {
    Fail "PilotRuntime is already NARROWED (stage-2 applied). Refusing to re-apply the broad stage-1 policy (would widen live permissions). Re-narrow via stage2-ec2-env-scope.ps1 if a change is required."
  }
}

# 20-: reconcile an existing dedicated role against the expected shape; abort on any drift.
function Assert-ExistingRoleMatches($role, [string[]]$expectedInline, [string[]]$forbiddenManaged) {
  if (-not $role) { Fail "existing-role reconcile called with null role" }
  $tags = @(); if ($role.Tags) { $tags = @($role.Tags | ForEach-Object { "$($_.Key)=$($_.Value)" }) }
  if ($tags -notcontains 'project=safebet-iq-pilot') { Fail "existing role missing ownership tag project=safebet-iq-pilot -- refuse to adopt an unexpected role" }
  foreach ($m in @($role.attachedManaged)) { if ($forbiddenManaged -contains $m) { Fail "existing role has forbidden managed policy '$m'" } }
  foreach ($need in $expectedInline) { if (@($role.inline) -notcontains $need) { Fail "existing role missing expected inline policy '$need'" } }
  foreach ($have in @($role.inline)) { if ($expectedInline -notcontains $have) { Fail "existing role has UNEXPECTED inline policy '$have' -- refuse to overwrite" } }
}
