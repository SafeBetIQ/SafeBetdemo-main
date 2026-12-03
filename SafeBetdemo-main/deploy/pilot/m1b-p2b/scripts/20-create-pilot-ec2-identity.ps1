<#
M1B-P2B.4 -- Phase 3C (IAM admin): create the dedicated Pilot EB EC2 role + instance profile with a
CUSTOMER-MANAGED least-privilege runtime policy (AWSElasticBeanstalkWebTier deliberately NOT
attached). Optional permissions boundary.

Bootstrap safety (correction 4): the stage-1 runtime policy's EB-platform S3 access is restricted by
an explicit Deny of every EXISTING non-Pilot (Production/Demo/other) environment resource prefix,
resolved live from describe-environments and substituted into DenyNonPilotEbEnvResources. The Pilot
SECRET-READ policy is NOT attached by this step: runtime secret injection stays DISABLED until the
environment id is known, the runtime policy is narrowed (stage2-ec2-env-scope.ps1) and permissions
are verified -- then re-run this script with -EnableSecretRead.

Existing-resource handling (correction 6): if the role/profile already exist, their trust, tags,
attached+inline policies, boundary and profile membership are reconciled against the expected shape
and the script ABORTS on any drift. An AccessDenied probe is NEVER treated as absence.
#>
[CmdletBinding()] param([switch]$Apply, [switch]$WithBoundary, [switch]$EnableSecretRead)
. "$PSScriptRoot/lib/_guard.ps1"
. "$PSScriptRoot/lib/_verify.ps1"
Assert-Identity iam-admin

$polDir  = Join-Path $PSScriptRoot '..' 'policies'
$role    = 'safebet-iq-pilot-eb-ec2-role'
$instProfile = 'safebet-iq-pilot-eb-ec2-role'   # P2C.2A Option A: same-name instance profile as the role
$acct    = '046276255259'

# ---- resolve the concrete stage-1 runtime policy (deny all non-Pilot EB env prefixes) ----
function Build-Stage1Runtime {
  $envs = Invoke-AwsJson elasticbeanstalk describe-environments --region eu-west-1 --query "Environments[?Status!='Terminated'].{n:EnvironmentName,id:EnvironmentId}" --output json
  $nonPilot = @($envs | Where-Object { $_.n -ne 'safebet-iq-pilot' } | ForEach-Object { "arn:aws:s3:::elasticbeanstalk-eu-west-1-046276255259/resources/environments/$($_.id)/*" })
  $doc = Get-Content (Join-Path $polDir 'pilot-ec2-runtime.json') -Raw | ConvertFrom-Json
  foreach ($st in $doc.Statement) {
    if ($st.Sid -eq 'DenyNonPilotEbEnvResources') {
      if ($nonPilot.Count -gt 0) { $st.Resource = $nonPilot }
      else { $st.Resource = @('arn:aws:s3:::elasticbeanstalk-eu-west-1-046276255259/resources/environments/__none__/*') }
    }
  }
  $out = Join-Path ([IO.Path]::GetTempPath()) 'pilot-ec2-runtime.stage1.json'
  ($doc | ConvertTo-Json -Depth 30) | Out-File -Encoding utf8 $out
  return $out
}

# ---- EnableSecretRead path: attach PilotSecretRead ONLY after narrowing + verification ----
if ($EnableSecretRead) {
  if ((Get-AwsEntityState @('iam','get-role','--role-name',$role)) -ne 'present') { Fail "role $role absent -- run the create step first." }
  $runtime = Invoke-AwsJson iam get-role-policy --role-name $role --policy-name PilotRuntime --query "PolicyDocument" --output json | ConvertTo-Json -Depth 30
  if ($runtime -match '__NONPILOT_ENV_ID_' -or $runtime -match 'resources/environments/\*') {
    Fail "PilotRuntime is still stage-1 (broad/placeholder). Narrow via stage2-ec2-env-scope.ps1 and verify BEFORE enabling secret read."
  }
  if (-not (Confirm-Apply -Apply:$Apply -What "attach PilotSecretRead to $role (enable runtime secret injection)")) { return }
  Invoke-AwsJson iam put-role-policy --role-name $role --policy-name PilotSecretRead --policy-document "file://$polDir/pilot-ec2-secret-read.json" | Out-Null
  Write-Host "[OK] PilotSecretRead attached -- runtime secret injection enabled."
  return
}

if (-not (Confirm-Apply -Apply:$Apply -What "create $role + $instProfile (least-priv; NO managed web-tier; secret-read DISABLED)")) { return }

# ---- role: reconcile if present, else create ----
$roleState = Get-AwsEntityState @('iam','get-role','--role-name',$role)
if ($roleState -eq 'denied') { Fail "get-role $role => AccessDenied (NOT absence) -- abort." }
if ($roleState -eq 'present') {
  $existing = Invoke-AwsJson iam get-role --role-name $role --query "Role" --output json
  $expectTrust = (Get-Content (Join-Path $polDir 'pilot-ec2-trust.json') -Raw | ConvertFrom-Json | ConvertTo-Json -Depth 20 -Compress)
  $haveTrust   = ($existing.AssumeRolePolicyDocument | ConvertTo-Json -Depth 20 -Compress)
  if ($haveTrust -ne $expectTrust) { Fail "existing role trust policy differs from pilot-ec2-trust.json -- refuse to overwrite." }
  $recon = @{
    Tags            = $existing.Tags
    attachedManaged = (Invoke-AwsJson iam list-attached-role-policies --role-name $role --query "AttachedPolicies[].PolicyName" --output json)
    inline          = (Invoke-AwsJson iam list-role-policies --role-name $role --query "PolicyNames" --output json)
  }
  $boundary = (Invoke-AwsJson iam get-role --role-name $role --query "Role.PermissionsBoundary.PermissionsBoundaryArn" --output text)
  # Expected inline depends on whether secret-read has been enabled yet.
  $expectInline = if (@($recon.inline) -contains 'PilotSecretRead') { @('PilotRuntime','PilotSecretRead') } else { @('PilotRuntime') }
  Assert-ExistingRoleMatches $recon $expectInline @('AWSElasticBeanstalkWebTier','AmazonS3FullAccess','AdministratorAccess')
  Write-Host "[idempotent] existing role reconciled OK (trust/tags/inline/managed); boundary=$boundary"
} else {
  Invoke-AwsJson iam create-role --role-name $role --assume-role-policy-document "file://$polDir/pilot-ec2-trust.json" --tags (Get-PilotOwnershipTag) --max-session-duration 3600 | Out-Null
}

# P2B.5 one-way latch: never re-apply the broad stage-1 PilotRuntime once stage-2 has narrowed it
# (re-running the create path must NOT silently widen the live runtime policy back to bootstrap breadth).
if ((Get-AwsEntityState @('iam','get-role-policy','--role-name',$role,'--policy-name','PilotRuntime')) -eq 'present') {
  $currentRuntime = (Invoke-AwsJson iam get-role-policy --role-name $role --policy-name PilotRuntime --query "PolicyDocument" --output json | ConvertTo-Json -Depth 30)
  Assert-Stage1NotNarrowed $currentRuntime
}

# stage-1 runtime (deny non-Pilot env prefixes); secret-read intentionally NOT attached here
$stage1 = Build-Stage1Runtime
Invoke-AwsJson iam put-role-policy --role-name $role --policy-name PilotRuntime --policy-document "file://$stage1" | Out-Null

$attached = Invoke-AwsJson iam list-attached-role-policies --role-name $role --query "AttachedPolicies[].PolicyName" --output json
if ($attached -contains 'AWSElasticBeanstalkWebTier' -or $attached -contains 'AmazonS3FullAccess') { Fail "broad managed policy attached to $role -- remove it." }

if ($WithBoundary) {
  $bArn = "arn:aws:iam::046276255259:policy/SafeBetIqPilotEc2Boundary"
  if ((Get-AwsEntityState @('iam','get-policy','--policy-arn',$bArn)) -ne 'present') {
    Invoke-AwsJson iam create-policy --policy-name SafeBetIqPilotEc2Boundary --policy-document "file://$polDir/pilot-ec2-boundary.json" | Out-Null
  }
  Invoke-AwsJson iam put-role-permissions-boundary --role-name $role --permissions-boundary $bArn | Out-Null
  Write-Host "[boundary] attached $bArn"
}

# instance profile (reconcile membership)
$profState = Get-AwsEntityState @('iam','get-instance-profile','--instance-profile-name',$instProfile)
if ($profState -eq 'denied') { Fail "get-instance-profile => AccessDenied (NOT absence) -- abort." }
if ($profState -eq 'absent') { Invoke-AwsJson iam create-instance-profile --instance-profile-name $instProfile | Out-Null }
$roles = Invoke-AwsJson iam get-instance-profile --instance-profile-name $instProfile --query "InstanceProfile.Roles[].RoleName" --output json
if (@($roles | Where-Object { $_ -ne $role }).Count -gt 0) { Fail "instance profile has UNEXPECTED role membership -- abort." }
if ($roles -notcontains $role) { Invoke-AwsJson iam add-role-to-instance-profile --instance-profile-name $instProfile --role-name $role | Out-Null }

Write-Evidence 'after-20-pilot-ec2-identity.json' @{
  attachedManaged = (Invoke-AwsJson iam list-attached-role-policies --role-name $role --query "AttachedPolicies[].PolicyName" --output json)
  inline          = (Invoke-AwsJson iam list-role-policies --role-name $role --query "PolicyNames" --output json)
  profileRoles    = (Invoke-AwsJson iam get-instance-profile --instance-profile-name $instProfile --query "InstanceProfile.Roles[].RoleName" --output json)
  secretReadEnabled = $false
}
Write-Host "[OK] dedicated Pilot EC2 identity created (least-priv, non-Pilot EB env prefixes DENIED, secret-read DISABLED)."
Write-Host "Next: create env -> stage2-ec2-env-scope.ps1 (narrow) -> 50-verify -> re-run 20 with -EnableSecretRead."
