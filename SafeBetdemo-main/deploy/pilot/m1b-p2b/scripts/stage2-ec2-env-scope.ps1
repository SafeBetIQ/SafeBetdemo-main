<#
M1B-P2B.3 -- Two-stage completion (IAM admin): after the Pilot EB environment exists, read its
concrete environment id and narrow the EC2 role's S3 statements from resources/environments/* to
resources/environments/<environment-id>/* (removes the transient stage-1 breadth). Emits the
substituted stage-2 policy and (optionally) applies it as the PilotRuntime inline policy.
#>
[CmdletBinding()] param([switch]$Apply)
. "$PSScriptRoot/lib/_guard.ps1"
Assert-Identity iam-admin

$env = Invoke-AwsJson elasticbeanstalk describe-environments --region eu-west-1 --environment-names safebet-iq-pilot --query "Environments[?Status!='Terminated']|[0]" --output json
if (-not $env) { Fail "pilot environment not found -- create it before stage 2." }
$envId  = $env.EnvironmentId
$envArn = $env.EnvironmentArn
if ($envId -notmatch '^e-[a-z0-9]+$') { Fail "unexpected environment id '$envId'" }
Write-Host "[env] id=$envId arn=$envArn"

$tpl = Get-Content (Join-Path $PSScriptRoot '..' 'policies' 'pilot-ec2-runtime-stage2.template.json') -Raw
$doc = $tpl.Replace('__ENVIRONMENT_ID__', $envId).Replace('__ENVIRONMENT_ARN__', $envArn)
$out = Join-Path ([IO.Path]::GetTempPath()) "pilot-ec2-runtime-stage2.$envId.json"
$doc | Out-File -Encoding utf8 $out
Write-Host "[emitted] $out"

# Build the full narrowed runtime policy = stage-2 S3/health statements + the unchanged logs/pilot-build statements.
# (The operator reviews $out, merges with the Logs + PilotBuildArtifactReadOnly statements, then applies.)
if (-not (Confirm-Apply -Apply:$Apply -What "replace PilotRuntime inline policy on safebet-iq-pilot-eb-ec2-role with env-scoped stage-2")) { return }
Invoke-AwsJson iam put-role-policy --role-name safebet-iq-pilot-eb-ec2-role --policy-name PilotRuntime --policy-document "file://$out" | Out-Null
Write-Evidence "after-stage2-$envId.json" @{ environmentId=$envId; applied=$true }
Write-Host "[OK] EC2 S3 scope narrowed to resources/environments/$envId/*"
