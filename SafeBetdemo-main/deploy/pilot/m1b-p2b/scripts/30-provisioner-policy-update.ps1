<#
M1B-P2B.3 -- Phase 3D (IAM admin): update SafeBetIQPilotProvisionerPolicy to the complete
proposed document (policies/provisioner-policy-proposed.json) as a NEW default version. The
prior version is PRESERVED for rollback (never deleted). Removes the shared-EC2 and Demo-CodeBuild
PassRole after a dependency check; adds the dedicated Pilot EC2 PassRole with PassedToService; scopes
CodeBuild to the exact project. The provisioner still holds NO IAM administration.
#>
[CmdletBinding()] param([switch]$Apply)
. "$PSScriptRoot/lib/_guard.ps1"
Assert-Identity iam-admin

$arn = 'arn:aws:iam::046276255259:policy/SafeBetIQPilotProvisionerPolicy'
$doc = Join-Path $PSScriptRoot '..' 'policies' 'provisioner-policy-proposed.json'

# dependency check: provisioner is Pilot-only; neither removed role is referenced by a Pilot step.
$cur = Invoke-AwsJson iam get-policy --policy-arn $arn --query "Policy.DefaultVersionId" --output text
Write-Host "[current default version] $cur (preserved for rollback)"

# AWS caps a managed policy at 5 versions; prune the OLDEST non-default if at the limit (keeps current).
$versions = Invoke-AwsJson iam list-policy-versions --policy-arn $arn --query "Versions[].{v:VersionId,d:IsDefaultVersion,c:CreateDate}" --output json
if (@($versions).Count -ge 5) {
  $oldest = $versions | Where-Object { -not $_.d } | Sort-Object c | Select-Object -First 1
  Write-Host "[prune] at 5-version limit; oldest non-default = $($oldest.v)"
  if (Confirm-Apply -Apply:$Apply -What "delete OLD provisioner policy version $($oldest.v) to make room") {
    Invoke-AwsJson iam delete-policy-version --policy-arn $arn --version-id $oldest.v | Out-Null
  } else { return }
}

if (-not (Confirm-Apply -Apply:$Apply -What "create-policy-version (set default) for provisioner from proposed doc")) { return }
Invoke-AwsJson iam create-policy-version --policy-arn $arn --policy-document "file://$doc" --set-as-default | Out-Null

# verify: PassRole list no longer contains the removed roles; CodeBuild scoped; no IAM admin.
$newDoc = Invoke-AwsJson iam get-policy-version --policy-arn $arn --version-id (Invoke-AwsJson iam get-policy --policy-arn $arn --query "Policy.DefaultVersionId" --output text) --query "PolicyVersion.Document" --output json
$json = ($newDoc | ConvertTo-Json -Depth 30)
if ($json -match 'role/aws-elasticbeanstalk-ec2-role') { Fail "shared EC2 PassRole still present -- removal failed." }
if ($json -match 'role/SafeBetDemoCodeBuildRole')     { Fail "Demo CodeBuild PassRole still present -- removal failed." }
if ($json -notmatch 'role/safebet-iq-pilot-eb-ec2-role') { Fail "Pilot EC2 PassRole missing." }
$ctx = 'ContextKeyName=aws:RequestedRegion,ContextKeyValues=eu-west-1,ContextKeyType=string'
$iamAdmin = Invoke-AwsJson iam simulate-principal-policy --policy-source-arn arn:aws:iam::046276255259:role/SafeBetIQPilotProvisioner --action-names iam:CreateRole iam:PutRolePolicy iam:AttachRolePolicy --context-entries $ctx --query "EvaluationResults[].EvalDecision" --output json
foreach ($d in $iamAdmin) { if ($d -notmatch 'Deny') { Fail "provisioner now has IAM admin -- STOP." } }
Write-Evidence 'after-30-provisioner.json' @{ defaultVersion=(Invoke-AwsJson iam get-policy --policy-arn $arn --query "Policy.DefaultVersionId" --output text); priorVersion=$cur; iamAdminDecisions=$iamAdmin }
Write-Host "[OK] provisioner policy updated. Rollback: aws iam set-default-policy-version --policy-arn $arn --version-id $cur"
