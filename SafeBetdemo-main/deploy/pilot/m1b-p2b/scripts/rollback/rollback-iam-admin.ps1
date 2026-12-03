<#
M1B-P2B.4 -- Rollback STAGE B (IAM-ADMIN session). Run under the dedicated MFA IAM administrator.
Separate from STAGE A because it needs a different authenticated session.

Order: (1) restore the prior provisioner policy default version (if supplied); (2) delete the
dedicated Pilot EC2 identity -- but ONLY after verifying ownership and that no Pilot workload depends
on it. Every AWS call is checked. S3 evidence is retained. The shared Production/Demo role NEVER
regains Pilot secret access (3B is not reversed here; see EXCEPTIONAL-restore-shared-secret.md).
#>
[CmdletBinding()] param(
  [string]$PriorProvisionerVersion,   # version id captured by 30-*.ps1; required to roll back 3D
  [switch]$DeleteIdentity,            # explicit opt-in to delete the dedicated EC2 role + profile
  [switch]$Apply
)
. "$PSScriptRoot/../lib/_guard.ps1"
Assert-Identity iam-admin

$role = 'safebet-iq-pilot-eb-ec2-role'
$instProfile = 'safebet-iq-pilot-eb-ec2-role'   # P2C.2A Option A: same-name instance profile as the role
$provArn = 'arn:aws:iam::046276255259:policy/SafeBetIQPilotProvisionerPolicy'

Write-Host "== Rollback STAGE B (iam-admin) =="

# (1) restore prior provisioner policy version (no version deletion)
if ($PriorProvisionerVersion) {
  if (Confirm-Apply -Apply:$Apply -What "set provisioner policy default -> $PriorProvisionerVersion") {
    Invoke-AwsJson iam set-default-policy-version --policy-arn $provArn --version-id $PriorProvisionerVersion | Out-Null
    Write-Host "[3D] provisioner policy restored to $PriorProvisionerVersion (no version deleted)."
  }
} else { Write-Host "[3D] skipped (no -PriorProvisionerVersion supplied)." }

# (2) delete dedicated Pilot EC2 identity -- guarded
if ($DeleteIdentity) {
  $roleState = Get-AwsEntityState @('iam','get-role','--role-name',$role)
  if ($roleState -eq 'denied') { Fail "get-role $role => AccessDenied (NOT absence) -- abort." }
  if ($roleState -eq 'absent') { Write-Host "[3C] role already absent -- nothing to delete." ; return }

  # ownership: only delete our tagged role
  $tags = Invoke-AwsJson iam list-role-tags --role-name $role --query "Tags[?Key=='project'].Value" --output json
  if (@($tags) -notcontains 'safebet-iq-pilot') { Fail "role $role is not tagged project=safebet-iq-pilot -- refuse to delete an unexpected role." }

  # dependency: no running Pilot workload may depend on the instance profile
  $envStatus = Invoke-AwsJson elasticbeanstalk describe-environments --region eu-west-1 --environment-names safebet-iq-pilot --query "Environments[?Status!='Terminated'].Status" --output json
  if (@($envStatus).Count -gt 0) { Fail "Pilot EB environment is present/active ($($envStatus -join ',')) -- terminate it before deleting the instance role." }

  if (-not (Confirm-Apply -Apply:$Apply -What "delete $role + $instProfile (no running Pilot workload)")) { return }

  # detach inline policies (both may exist), remove from profile, delete profile, delete role
  foreach ($p in @('PilotRuntime','PilotSecretRead')) {
    if ((Get-AwsEntityState @('iam','get-role-policy','--role-name',$role,'--policy-name',$p)) -eq 'present') {
      Invoke-AwsJson iam delete-role-policy --role-name $role --policy-name $p | Out-Null
    }
  }
  $bnd = Invoke-AwsJson iam get-role --role-name $role --query "Role.PermissionsBoundary.PermissionsBoundaryArn" --output text
  if ("$bnd" -and "$bnd" -ne 'None') { Invoke-AwsJson iam delete-role-permissions-boundary --role-name $role | Out-Null }
  if ((Get-AwsEntityState @('iam','get-instance-profile','--instance-profile-name',$instProfile)) -eq 'present') {
    $members = Invoke-AwsJson iam get-instance-profile --instance-profile-name $instProfile --query "InstanceProfile.Roles[].RoleName" --output json
    if (@($members) -contains $role) { Invoke-AwsJson iam remove-role-from-instance-profile --instance-profile-name $instProfile --role-name $role | Out-Null }
    Invoke-AwsJson iam delete-instance-profile --instance-profile-name $instProfile | Out-Null
  }
  Invoke-AwsJson iam delete-role --role-name $role | Out-Null
  Write-Host "[3C] dedicated Pilot EC2 identity deleted (ownership + no-workload verified)."
} else { Write-Host "[3C] skipped (pass -DeleteIdentity to remove the dedicated EC2 role + profile)." }

Write-Host "`n[3B] NOT REVERSED BY DESIGN: the shared Prod/Demo role does NOT regain Pilot secret access."
Write-Host "[retain] S3 artefact bucket + versions retained as evidence."
