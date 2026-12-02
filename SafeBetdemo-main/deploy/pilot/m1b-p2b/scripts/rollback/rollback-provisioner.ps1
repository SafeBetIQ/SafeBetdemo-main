<#
M1B-P2B.4 -- Rollback STAGE A (PROVISIONER session). Run under the MFA provisioner.

Restores the CodeBuild project to the EXACT pre-update configuration captured by
40-create-bucket-and-repoint.ps1 in evidence/pre-40-codebuild-project.json (source, artifacts,
environment -- including the prior SAFEBET_APP_COMMIT). There are NO executable placeholders.

Retains the versioned S3 artefact bucket and all S3 object versions as evidence (NOT deleted here).
Never touches IAM (that is STAGE B, a different session). Never restores Pilot secret access to the
shared role. Every AWS call is checked (Invoke-AwsJson fails closed on a non-zero exit).
#>
[CmdletBinding()] param(
  [Parameter(Mandatory=$true)][string]$PreUpdateConfigPath,
  [switch]$Apply
)
. "$PSScriptRoot/../lib/_guard.ps1"
. "$PSScriptRoot/../lib/_verify.ps1"
Assert-Identity provisioner

if (-not (Test-Path $PreUpdateConfigPath)) { Fail "pre-update config not found: $PreUpdateConfigPath (cannot roll back without the captured configuration)." }
$pre = Get-Content $PreUpdateConfigPath -Raw | ConvertFrom-Json
Assert-CapturedProjectConfig $pre
$project = $pre.name

Write-Host "== Rollback STAGE A (provisioner): restore CodeBuild project '$project' to captured pre-update config =="
if (-not (Confirm-Apply -Apply:$Apply -What "restore CodeBuild project $project source/artifacts/environment from $PreUpdateConfigPath")) { return }

$srcJson = ($pre.source | ConvertTo-Json -Depth 20 -Compress)
$artJson = ($pre.artifacts | ConvertTo-Json -Depth 20 -Compress)
$envJson = ($pre.environment | ConvertTo-Json -Depth 20 -Compress)
Invoke-AwsJson codebuild update-project --name $project --region eu-west-1 `
  --source $srcJson --artifacts $artJson --environment $envJson | Out-Null

# verify restore
$post = (Invoke-AwsJson codebuild batch-get-projects --names $project --region eu-west-1 --output json).projects[0]
if ($post.source.location -ne $pre.source.location) { Fail "source location not restored ($($post.source.location))." }
Write-Evidence 'after-rollbackA-provisioner.json' @{ project=$project; restoredSource=$post.source.location }
Write-Host "[OK] project restored to pre-update source $($post.source.location)."
Write-Host "[retain] safebet-iq-pilot-build + all object versions retained as evidence (delete only under separate authorisation)."
