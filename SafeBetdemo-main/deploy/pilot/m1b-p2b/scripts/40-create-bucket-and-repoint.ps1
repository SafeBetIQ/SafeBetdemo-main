<#
M1B-P2B.4 -- Phase 3E (provisioner): create the dedicated versioned Pilot artefact bucket
(owner-enforced, SSE, versioning, full PAB, resource policy); upload the governed source from the
reviewed SHA; and re-point the CodeBuild project source + artifacts + project-level
SAFEBET_APP_COMMIT to the dedicated bucket / reviewed SHA -- preserving the approved runtime image,
compute and all other reviewed settings. The COMPLETE pre-update project config is captured first
for rollback. Fail-closed; no runtime secrets are placed in CodeBuild.

Requires: -ReviewedSha and a local source zip produced by:
  git archive --format=zip -o <ReviewedSha>.zip <ReviewedSha>:SafeBetdemo-main
#>
[CmdletBinding()] param(
  [Parameter(Mandatory=$true)][string]$ReviewedSha,
  [Parameter(Mandatory=$true)][string]$SourceZipPath,
  [switch]$Apply
)
. "$PSScriptRoot/lib/_guard.ps1"
. "$PSScriptRoot/lib/_verify.ps1"
Assert-Identity provisioner
Assert-Sha40 $ReviewedSha 'ReviewedSha'
if (-not (Test-Path $SourceZipPath)) { Fail "source zip not found: $SourceZipPath" }

$acct    = '046276255259'
$bucket  = $script:PILOT_SOURCE_BUCKET
$key     = "pilot/source/$ReviewedSha.zip"
$pol     = Join-Path $PSScriptRoot '..' 'policies' 'pilot-build-bucket-policy.json'
$project = $script:PILOT_PROJECT

# ---- capture COMPLETE pre-update project config for rollback (BEFORE any change) ----
$preProject = (Invoke-AwsJson codebuild batch-get-projects --names $project --region eu-west-1 --output json).projects[0]
if (-not $preProject) { Fail "project $project not found" }
Write-Evidence 'pre-40-codebuild-project.json' $preProject

if (-not (Confirm-Apply -Apply:$Apply -What "create+configure $bucket, upload source, re-point $project to $ReviewedSha")) { return }

# ---- bucket: create or (if present) verify ownership + region before modifying ----
$state = Get-AwsEntityState @('s3api','head-bucket','--bucket',$bucket,'--expected-bucket-owner',$acct)
if ($state -eq 'present') { Assert-BucketOwnedAndRegion $bucket; Write-Host "[idempotent] $bucket present, owned, eu-west-1 -- reconciling config" }
elseif ($state -eq 'absent') { Invoke-AwsJson s3api create-bucket --bucket $bucket --region eu-west-1 --create-bucket-configuration LocationConstraint=eu-west-1 | Out-Null }
else { Fail "bucket $bucket probe = $state -- refuse (AccessDenied is NOT absence)." }

Invoke-AwsJson s3api put-bucket-ownership-controls --bucket $bucket --expected-bucket-owner $acct --ownership-controls 'Rules=[{ObjectOwnership=BucketOwnerEnforced}]' | Out-Null
Invoke-AwsJson s3api put-public-access-block --bucket $bucket --expected-bucket-owner $acct --public-access-block-configuration BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true | Out-Null
Invoke-AwsJson s3api put-bucket-versioning --bucket $bucket --expected-bucket-owner $acct --versioning-configuration Status=Enabled | Out-Null
Invoke-AwsJson s3api put-bucket-encryption --bucket $bucket --expected-bucket-owner $acct --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"},"BucketKeyEnabled":true}]}' | Out-Null
Invoke-AwsJson s3api put-bucket-policy --bucket $bucket --expected-bucket-owner $acct --policy "file://$pol" | Out-Null

# ---- upload governed source; capture the version id DIRECTLY from PutObject; verify bytes ----
$localSha = (Get-FileHash -Algorithm SHA256 $SourceZipPath).Hash.ToLower()
$put = Invoke-AwsJson s3api put-object --bucket $bucket --key $key --body $SourceZipPath --content-type application/zip --expected-bucket-owner $acct --output json
$verId = $put.VersionId
if ([string]::IsNullOrWhiteSpace($verId) -or $verId -eq 'null') { Fail "PutObject returned no VersionId -- versioning not enabled?" }
# verify the UPLOADED version's actual bytes match the local SHA-256 (download that exact version)
$verifyTmp = Join-Path ([IO.Path]::GetTempPath()) "pilot-verify-$ReviewedSha.zip"
Invoke-AwsJson s3api get-object --bucket $bucket --key $key --version-id $verId --expected-bucket-owner $acct --region eu-west-1 $verifyTmp | Out-Null
$roundTrip = (Get-FileHash -Algorithm SHA256 $verifyTmp).Hash.ToLower()
Remove-Item $verifyTmp -ErrorAction SilentlyContinue
Assert-Sha256 'uploaded-source' $roundTrip $localSha

# ---- re-point source + artifacts AND update project-level SAFEBET_APP_COMMIT, preserving the
#      approved runtime image / compute / other environment settings ----
$envObj = $preProject.environment | ConvertTo-Json -Depth 20 | ConvertFrom-Json   # deep copy
$vars = @()
$found = $false
foreach ($ev in @($envObj.environmentVariables)) {
  Assert-NotSecretVarName $ev.name                        # never carry a runtime secret
  if ($ev.name -eq 'SAFEBET_APP_COMMIT') { $ev.value = $ReviewedSha; $ev.type = 'PLAINTEXT'; $found = $true }
  $vars += $ev
}
if (-not $found) { $vars += [pscustomobject]@{ name='SAFEBET_APP_COMMIT'; value=$ReviewedSha; type='PLAINTEXT' } }
$envObj.environmentVariables = $vars
$envJson = ($envObj | ConvertTo-Json -Depth 20 -Compress)

Invoke-AwsJson codebuild update-project --name $project --region eu-west-1 `
  --source "type=S3,location=$bucket/$key,buildspec=deploy/buildspec-pilot.yml" `
  --artifacts "type=S3,location=$bucket,path=pilot/build,name=safebet-iq-pilot.zip,packaging=ZIP" `
  --environment $envJson | Out-Null

# ---- re-read + verify the full post-update config, incl. SAFEBET_APP_COMMIT == ReviewedSha ----
$post = (Invoke-AwsJson codebuild batch-get-projects --names $project --region eu-west-1 --output json).projects[0]
Assert-PilotProjectConfig $post $ReviewedSha
if ($post.environment.image -ne $preProject.environment.image) { Fail "runtime image changed ($($preProject.environment.image) -> $($post.environment.image)) -- preserve it." }
if ($post.environment.computeType -ne $preProject.environment.computeType) { Fail "computeType changed -- preserve it." }

Write-Evidence 'after-40-bucket-repoint.json' @{
  bucket=$bucket; sourceKey=$key; sourceVersionId=$verId; archiveSha256=$localSha
  versioning=(Invoke-AwsJson s3api get-bucket-versioning --bucket $bucket --expected-bucket-owner $acct --query "Status" --output text)
  appCommit=(@($post.environment.environmentVariables) | Where-Object { $_.name -eq 'SAFEBET_APP_COMMIT' } | Select-Object -First 1).value
  runtimeImage=$post.environment.image
}
Write-Host "[OK] bucket configured + source uploaded (version $verId, sha $localSha) + project re-pointed + SAFEBET_APP_COMMIT=$ReviewedSha."
Write-Host "Next: launch/start-governed-build.ps1 -ReviewedSha $ReviewedSha -ExpectedArchiveSha256 $localSha -ExpectedSourceVersionId $verId ..."
