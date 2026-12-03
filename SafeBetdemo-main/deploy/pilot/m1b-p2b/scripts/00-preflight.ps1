<#
M1B-P2B.3 -- Phase 0: READ-ONLY preflight + plan. No mutations. Safe to run with the
provisioner session OR any read-only session. Fails closed if a precondition that the
apply steps depend on is not met, and prints the exact ordered plan.
#>
[CmdletBinding()] param()
. "$PSScriptRoot/lib/_guard.ps1"
. "$PSScriptRoot/lib/_verify.ps1"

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
$plan.pilotSecretCount = [int](Invoke-AwsJson secretsmanager list-secrets --region eu-west-1 --filters (Get-PilotSecretNameFilter) --query "length(SecretList)" --output text)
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
Write-Host "`n[OK] Preconditions satisfied. Approved P2C execution sequence (secret-read + SafeBet app + runtime"
Write-Host "credentials stay DISABLED until stage-2 narrowing and bootstrap verification are complete):"
@(
  "  A. 10-rollback-shared-secret.ps1     (iam-admin)   DONE in P2C.1 -- shared-role Pilot secret removed; DO NOT restore.",
  "  B. 20-create-pilot-ec2-identity.ps1  (iam-admin)   dedicated role + SAME-NAME instance profile (safebet-iq-pilot-eb-ec2-role),",
  "                                                       customer-managed stage-1 PilotRuntime (NO managed policy); PilotSecretRead NOT attached.",
  "  C. 30-provisioner-policy-update.ps1  (iam-admin)   new provisioner policy version (remove shared-EC2 + Demo-CB PassRole; add Pilot EC2 PassRole).",
  "  D. 40-create-bucket-and-repoint.ps1  (provisioner) dedicated versioned/owner-enforced/PAB bucket + policy; upload governed source;",
  "                                                       re-point project source+artifacts; set project SAFEBET_APP_COMMIT = reviewed SHA.",
  "  E. launch/start-governed-build.ps1   (provisioner) governed application build (public anon key + app commit only; NO runtime secret).",
  "  F. (owner)                            isolated EB BOOTSTRAP env -- harmless bootstrap app, NO SafeBet app, NO secret reference; EB assigns env id.",
  "  G. stage2-ec2-env-scope.ps1          (iam-admin)   narrow PilotRuntime S3 to resources/environments/<env-id>/*; verify statements preserved.",
  "  H. 50-verify-and-evidence.ps1 -Phase bootstrap      confirm Pilot EC2 role -> Pilot secret = DENY (secret-read still disabled).",
  "  I. 20-create-pilot-ec2-identity.ps1 -EnableSecretRead (iam-admin) attach PilotSecretRead (refused unless already narrowed).",
  "  J. (owner, Console)                   create the real Pilot service-role secret securely; set EB environmentsecrets reference.",
  "  K. 50-verify-and-evidence.ps1 -Phase runtime        confirm Pilot EC2 role -> Pilot secret = ALLOW; shared role still DENY; Prod preserved.",
  "  L. launch/start-governed-build.ps1   (provisioner) deploy verified SafeBet application version; assert version.json.gitCommit.",
  "  Rollback: rollback-provisioner.ps1 (provisioner) + rollback-iam-admin.ps1 (iam-admin); shared-role Pilot secret is NEVER restored."
) | ForEach-Object { Write-Host $_ }
