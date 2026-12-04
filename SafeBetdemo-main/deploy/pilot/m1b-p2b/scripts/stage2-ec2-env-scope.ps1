<#
M1B-P2B.4 -- Two-stage completion (IAM admin): after the Pilot EB environment exists, read its
concrete environment id and REPLACE the EC2 role's PilotRuntime inline policy with the COMPLETE
stage-2 policy (all runtime statements, with the EB-platform S3 + health statements narrowed to
resources/environments/<environment-id>/*). This removes the stage-1 breadth and the non-Pilot Deny
placeholders in one atomic replacement.

Correction 4: after applying, this verifies the narrowed policy PRESERVES every required runtime
statement (health, logs, EB-bucket get/put/list, Pilot build artefact read) and contains no broad
resources/environments/* wildcard and no unresolved placeholder.
#>
[CmdletBinding()] param([switch]$Apply)
. "$PSScriptRoot/lib/_guard.ps1"
. "$PSScriptRoot/lib/_verify.ps1"
Assert-Identity iam-admin

$role = 'safebet-iq-pilot-eb-ec2-role'
$pilotEnv = Invoke-AwsJson elasticbeanstalk describe-environments --region eu-west-1 --environment-names safebet-iq-pilot --query "Environments[?Status!='Terminated']|[0]" --output json
if (-not $pilotEnv) { Fail "pilot environment not found -- create it before stage 2." }
$envId  = $pilotEnv.EnvironmentId
$envArn = $pilotEnv.EnvironmentArn
if ($envId -notmatch '^e-[a-z0-9]+$') { Fail "unexpected environment id '$envId'" }
Write-Host "[env] id=$envId arn=$envArn"

$tpl = Get-Content (Join-Path $PSScriptRoot '..' 'policies' 'pilot-ec2-runtime-stage2.template.json') -Raw
$doc = $tpl.Replace('__ENVIRONMENT_ID__', $envId).Replace('__ENVIRONMENT_ARN__', $envArn)
if ($doc -match '__ENVIRONMENT_(ID|ARN)__') { Fail "placeholder substitution incomplete." }
$out = Join-Path ([IO.Path]::GetTempPath()) "pilot-ec2-runtime-stage2.$envId.json"
$doc | Out-File -Encoding utf8 $out
Write-Host "[emitted] $out"

if (-not (Confirm-Apply -Apply:$Apply -What "replace PilotRuntime on $role with env-scoped stage-2 ($envId)")) { return }
Invoke-AwsJson iam put-role-policy --role-name $role --policy-name PilotRuntime --policy-document "file://$out" | Out-Null

# verify the narrowed policy PRESERVES all required statements and dropped the stage-1 breadth
$applied = Invoke-AwsJson iam get-role-policy --role-name $role --policy-name PilotRuntime --query "PolicyDocument" --output json
$sids = @($applied.Statement | ForEach-Object { $_.Sid })
$required = @('EbEnhancedHealthReportingPilotEnvExact','EbHealthDescribeReadOnly','CloudWatchLogsOwnGroupOnly','EbPlatformBucketPilotEnvExact','EbPlatformBucketListPilotEnvExact','EbPlatformBucketLocation','PilotBuildArtifactReadOnly')
foreach ($r in $required) { if ($sids -notcontains $r) { Fail "stage-2 narrowed policy is MISSING required statement '$r' -- do not proceed." } }
$appliedJson = ($applied | ConvertTo-Json -Depth 30)
if ($appliedJson -match 'resources/environments/\*') { Fail "stage-2 still contains broad resources/environments/* -- narrowing failed." }
if ($appliedJson -match '__NONPILOT_ENV_ID_|__ENVIRONMENT_') { Fail "stage-2 contains an unresolved placeholder." }
if ($appliedJson -notmatch [regex]::Escape("resources/environments/$envId/")) { Fail "stage-2 not scoped to env $envId." }

Write-Evidence "after-stage2-$envId.json" @{ environmentId=$envId; statements=$sids; applied=$true }
Write-Host "[OK] PilotRuntime narrowed to env $envId; all required statements preserved. Now run 50-verify, then 20 -EnableSecretRead."
