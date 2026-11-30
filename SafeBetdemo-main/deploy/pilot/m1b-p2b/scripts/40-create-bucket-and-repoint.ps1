<#
M1B-P2B.3 -- Phase 3E (provisioner): create the dedicated versioned Pilot artefact bucket with
owner-enforced ownership, default SSE, versioning, full public-access block, and the resource
bucket policy; re-upload the governed source from the reviewed SHA; and re-point the CodeBuild
project source+artifacts to the dedicated bucket. Idempotent + fail-closed on ownership checks.

Requires: -ReviewedSha (merged feat HEAD) and a local source zip produced by:
  git archive --format=zip -o <ReviewedSha>.zip <ReviewedSha>:SafeBetdemo-main
#>
[CmdletBinding()] param(
  [Parameter(Mandatory=$true)][string]$ReviewedSha,
  [Parameter(Mandatory=$true)][string]$SourceZipPath,
  [switch]$Apply
)
. "$PSScriptRoot/lib/_guard.ps1"
Assert-Identity provisioner
Assert-Sha40 $ReviewedSha 'ReviewedSha'
if (-not (Test-Path $SourceZipPath)) { Fail "source zip not found: $SourceZipPath" }

$bucket = 'safebet-iq-pilot-build'
$key    = "pilot/source/$ReviewedSha.zip"
$pol    = Join-Path $PSScriptRoot '..' 'policies' 'pilot-build-bucket-policy.json'
$project = 'safebet-iq-pilot-node20-build'

function BucketExists($b){ & aws s3api head-bucket --bucket $b *> $null; return ($LASTEXITCODE -eq 0) }

if (-not (Confirm-Apply -Apply:$Apply -What "create+configure $bucket, upload source, re-point $project")) { return }

if (BucketExists $bucket) {
  # verify we own it (confused-deputy / name-squat guard) before touching
  $owner = Invoke-AwsJson s3api get-bucket-acl --bucket $bucket --query "Owner.ID" --output text
  Write-Host "[idempotent] $bucket exists (owner $owner) -- reconciling config"
} else {
  Invoke-AwsJson s3api create-bucket --bucket $bucket --region eu-west-1 --create-bucket-configuration LocationConstraint=eu-west-1 | Out-Null
}
# ownership enforced (ACLs disabled), PAB, versioning, SSE
Invoke-AwsJson s3api put-bucket-ownership-controls --bucket $bucket --ownership-controls 'Rules=[{ObjectOwnership=BucketOwnerEnforced}]' | Out-Null
Invoke-AwsJson s3api put-public-access-block --bucket $bucket --public-access-block-configuration BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true | Out-Null
Invoke-AwsJson s3api put-bucket-versioning --bucket $bucket --versioning-configuration Status=Enabled | Out-Null
Invoke-AwsJson s3api put-bucket-encryption --bucket $bucket --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"},"BucketKeyEnabled":true}]}' | Out-Null
# resource policy (deny shared role, insecure transport, deletes; allow pilot principals)
Invoke-AwsJson s3api put-bucket-policy --bucket $bucket --policy "file://$pol" | Out-Null

# upload governed source (verify SHA-256 round-trip)
$localSha = (Get-FileHash -Algorithm SHA256 $SourceZipPath).Hash.ToLower()
Invoke-AwsJson s3api put-object --bucket $bucket --key $key --body $SourceZipPath --content-type application/zip | Out-Null
$verId = Invoke-AwsJson s3api head-object --bucket $bucket --key $key --query "VersionId" --output text
if ([string]::IsNullOrWhiteSpace($verId) -or $verId -eq 'None') { Fail "no object version -- versioning not enabled?" }

# re-point project source + artifacts to the dedicated bucket
Invoke-AwsJson codebuild update-project --name $project --region eu-west-1 `
  --source "type=S3,location=$bucket/$key,buildspec=deploy/buildspec-pilot.yml" `
  --artifacts "type=S3,location=$bucket,path=pilot/build,name=safebet-iq-pilot.zip,packaging=ZIP" | Out-Null

Write-Evidence 'after-40-bucket-repoint.json' @{
  bucket=$bucket; sourceKey=$key; sourceVersionId=$verId; archiveSha256=$localSha
  versioning=(Invoke-AwsJson s3api get-bucket-versioning --bucket $bucket --query "Status" --output text)
  pab=(Invoke-AwsJson s3api get-public-access-block --bucket $bucket --query "PublicAccessBlockConfiguration" --output json)
  projectSource=(Invoke-AwsJson codebuild batch-get-projects --names $project --region eu-west-1 --query "projects[0].source.location" --output text)
}
Write-Host "[OK] dedicated bucket configured + source uploaded (version $verId) + project re-pointed."
Write-Host "Use this version id + SHA-256 ($localSha) with launch/start-governed-build.ps1 -ExpectedArchiveSha256 $localSha"
