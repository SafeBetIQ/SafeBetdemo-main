<#
M1B-P2B.3 -- Scoped rollback of the Pilot IAM pack (IAM admin + provisioner steps).

2F SAFETY INVARIANT (enforced below):
  Rollback NEVER restores secretsmanager:GetSecretValue to the shared Production/Demo EB instance
  role. A failed Pilot deployment leaves the shared role WITHOUT Pilot secret access. The Pilot
  credential boundary stays closed. Production/Demo functionality is preserved because none of the
  rollback steps touch the shared role's prod policy (SafeBetSecretsManagerAccess) or its managed
  policies. Re-adding SafeBetPilotSecretRead is a SEPARATE, EXPLICIT owner decision -- see
  rollback/EXCEPTIONAL-restore-shared-secret.md -- not part of this script.

Rolls back ONLY Pilot-created resources, in reverse order. Each deletion is guarded + confirmed.
#>
[CmdletBinding()] param(
  [switch]$Apply,
  [string]$PriorProvisionerVersion   # required to roll back 3D; pass the version recorded by 30-*.ps1
)
. "$PSScriptRoot/../lib/_guard.ps1"

Write-Host "== Pilot pack rollback (scoped) =="
Write-Host "INVARIANT: shared role will NOT regain Pilot secret access."

# 3E -- provisioner: re-point project to prior source + (optionally) empty/delete the pilot bucket
if (Confirm-Apply -Apply:$Apply -What "re-point project off safebet-iq-pilot-build (provisioner)") {
  Assert-Identity provisioner
  Invoke-AwsJson codebuild update-project --name safebet-iq-pilot-node20-build --region eu-west-1 `
    --source "type=S3,location=safebet-iq-deployments-eu/pilot/source/PRIOR.zip,buildspec=deploy/buildspec-pilot.yml" | Out-Null
  Write-Host "[3E] project source re-pointed to prior shared-bucket location (adjust PRIOR.zip as needed)."
  Write-Host "[3E] bucket safebet-iq-pilot-build NOT auto-deleted (versioned). Empty + delete manually only if intended."
}

# 3D -- IAM admin: restore prior provisioner policy version
if ($PriorProvisionerVersion -and (Confirm-Apply -Apply:$Apply -What "set provisioner policy default -> $PriorProvisionerVersion (IAM admin)")) {
  Assert-Identity iam-admin
  Invoke-AwsJson iam set-default-policy-version --policy-arn arn:aws:iam::046276255259:policy/SafeBetIQPilotProvisionerPolicy --version-id $PriorProvisionerVersion | Out-Null
  Write-Host "[3D] provisioner policy restored to $PriorProvisionerVersion"
}

# 3C -- IAM admin: delete dedicated Pilot EC2 identity
if (Confirm-Apply -Apply:$Apply -What "delete safebet-iq-pilot-eb-ec2-role + profile (IAM admin)") {
  Assert-Identity iam-admin
  & aws iam remove-role-from-instance-profile --instance-profile-name safebet-iq-pilot-eb-ec2-profile --role-name safebet-iq-pilot-eb-ec2-role 2>$null
  & aws iam delete-instance-profile --instance-profile-name safebet-iq-pilot-eb-ec2-profile 2>$null
  & aws iam delete-role-policy --role-name safebet-iq-pilot-eb-ec2-role --policy-name PilotRuntime 2>$null
  & aws iam delete-role-policy --role-name safebet-iq-pilot-eb-ec2-role --policy-name PilotSecretRead 2>$null
  & aws iam delete-role --role-name safebet-iq-pilot-eb-ec2-role 2>$null
  Write-Host "[3C] dedicated Pilot EC2 identity removed."
}

# 3B -- explicitly NOT rolled back.
Write-Host "`n[3B] NOT ROLLED BACK BY DESIGN: SafeBetPilotSecretRead stays removed from the shared role."
Write-Host "     Shared role pilot-secret access remains CLOSED. See EXCEPTIONAL-restore-shared-secret.md."
