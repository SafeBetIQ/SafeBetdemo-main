<#
M1B-P2B.3 -- Phase 0: READ-ONLY preflight + plan. No mutations. Safe to run with the
provisioner session OR any read-only session. Fails closed if a precondition that the
apply steps depend on is not met, and prints the exact ordered plan.
#>
[CmdletBinding()] param()
. "$PSScriptRoot/lib/_guard.ps1"

Write-Host "== M1B-P2B.3 preflight (read-only) =="
$arn = Get-CallerArn
Write-Host "[identity] $arn"
if ($arn -eq $script:BACKUP_USER_ARN) { Write-Host "[warn] running as backup-user; preflight is read-only but DO NOT use backup-user for the apply steps." }

$plan = [ordered]@{}

# shared role still used by demo+prod (must remain on its own instance profile)
$plan.demoProfile = Invoke-AwsJson elasticbeanstalk describe-configuration-settings --application-name safebet-iq-app --environment-name safebet-iq-demo --region eu-west-1 --query "ConfigurationSettings[0].OptionSettings[?OptionName=='IamInstanceProfile'].Value|[0]" --output text
$plan.prodProfile = Invoke-AwsJson elasticbeanstalk describe-configuration-settings --application-name safebet-iq-app --environment-name safebet-iq-prod --region eu-west-1 --query "ConfigurationSettings[0].OptionSettings[?OptionName=='IamInstanceProfile'].Value|[0]" --output text

# pilot env + secret must NOT exist yet
$plan.pilotEnvCount = [int](Invoke-AwsJson elasticbeanstalk describe-environments --region eu-west-1 --environment-names safebet-iq-pilot --query "length(Environments[?Status!='Terminated'])" --output text)
$plan.pilotSecretCount = [int](Invoke-AwsJson secretsmanager list-secrets --region eu-west-1 --filters Key=name,Values=safebet-iq/pilot/supabase-service-role-key --query "length(SecretList)" --output text)
$plan.pilotBucketExists = $true
try { & aws s3api head-bucket --bucket safebet-iq-pilot-build 2>&1 | Out-Null; if ($LASTEXITCODE -ne 0) { $plan.pilotBucketExists = $false } } catch { $plan.pilotBucketExists = $false }

# shared-role Pilot-only inline policy that 3B will remove; prod policy that must stay
$plan.sharedRoleInline = Invoke-AwsJson iam list-role-policies --role-name aws-elasticbeanstalk-ec2-role --query "PolicyNames" --output json
$plan.prodSecretScope = Invoke-AwsJson iam get-role-policy --role-name aws-elasticbeanstalk-ec2-role --policy-name SafeBetSecretsManagerAccess --query "PolicyDocument.Statement[0].Resource" --output text

# provisioner must NOT hold IAM admin (no self-elevation)
$ctx = 'ContextKeyName=aws:RequestedRegion,ContextKeyValues=eu-west-1,ContextKeyType=string'
$plan.provisionerIamAdmin = Invoke-AwsJson iam simulate-principal-policy `
  --policy-source-arn arn:aws:iam::046276255259:role/SafeBetIQPilotProvisioner `
  --action-names iam:CreateRole iam:CreateInstanceProfile iam:PutRolePolicy iam:AttachRolePolicy iam:CreatePolicyVersion `
  --context-entries $ctx --query "EvaluationResults[].{a:EvalActionName,d:EvalDecision}" --output json

Write-Host ($plan | ConvertTo-Json -Depth 8)

# fail-closed assertions the apply steps rely on
if ($plan.pilotEnvCount -ne 0)    { Fail "pilot EB environment already exists ($($plan.pilotEnvCount)); abort." }
if ($plan.pilotSecretCount -ne 0) { Fail "pilot secret already exists; abort (do not create duplicate)." }
if ($plan.prodSecretScope -notmatch 'safebet/prod/database') { Fail "shared prod secret scope unexpected: $($plan.prodSecretScope)" }
foreach ($r in $plan.provisionerIamAdmin) { if ($r.d -ne 'implicitDeny' -and $r.d -ne 'explicitDeny') { Fail "provisioner unexpectedly allowed IAM admin action $($r.a) -- STOP, self-elevation risk." } }

Write-Evidence 'preflight.json' $plan
Write-Host "`n[OK] Preconditions satisfied. Ordered plan:"
@(
  "  10-rollback-shared-secret.ps1     (IAM admin) remove SafeBetPilotSecretRead from shared role -- NOT restored on rollback (2F)",
  "  20-create-pilot-ec2-identity.ps1  (IAM admin) create dedicated role+profile w/ customer-managed runtime policy (NO managed policy), secret-read, boundary",
  "  30-provisioner-policy-update.ps1  (IAM admin) new provisioner policy version (remove shared-EC2 + Demo-CB PassRole; add Pilot EC2 PassRole; scope CodeBuild)",
  "  40-create-bucket-and-repoint.ps1  (provisioner) create versioned/encrypted/owner-enforced/PAB bucket + bucket policy; re-upload source; re-point project",
  "  (owner, Console) enter the Pilot secret -- ONLY after 10+20 complete",
  "  launch/start-governed-build.ps1   (provisioner) governed build",
  "  stage2-ec2-env-scope.ps1          (IAM admin) narrow EC2 S3 to resources/environments/<env-id>/* after env exists",
  "  50-verify-and-evidence.ps1        post-apply permission matrix + redacted evidence"
) | ForEach-Object { Write-Host $_ }
