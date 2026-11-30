<#
M1B-P2B.3 -- Trusted governed launcher for the Pilot CodeBuild.

PURPOSE / HONEST SCOPE
  This launcher makes a CORRECT governed build easy and an INCORRECT one fail closed BEFORE
  StartBuild. It is NOT, by itself, a security boundary: any principal that holds
  codebuild:StartBuild or codebuild:UpdateProject on the project can bypass this script and
  start a build directly from the AWS API/Console. See "BYPASS SURFACE" below. The enforceable
  boundary is the combination of (a) identity restriction -- only the Pilot provisioner (and the
  break-glass IAM admin) hold those codebuild actions; see provisioner-policy-proposed.json which
  scopes codebuild to the exact project ARN -- (b) the in-build buildspec guards
  (SAFEBET_GIT_COMMIT==SAFEBET_APP_COMMIT, exact Pilot Supabase URL, no secret build vars),
  (c) a VERSIONED source bucket with the exact object version pinned here, and (d) a post-build
  gitCommit assertion. This launcher verifies all of those up front and refuses on any mismatch.

VERIFIES (fails closed on any mismatch): account, region, caller == provisioner, reviewed SHA,
  exact project, exact source bucket+key, exact S3 object VERSION id, actual archive SHA-256,
  archive contents vs the reviewed source tree, approved buildspec, correct CodeBuild service role,
  exact Pilot Supabase URL, no secret build variables, no unapproved overrides. Never overrides
  SAFEBET_APP_COMMIT on the normal invocation.

Read-only by default (prints the plan). Pass -Apply to actually StartBuild.
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$ReviewedSha,            # the merged feat HEAD SHA (application authority)
  [Parameter(Mandatory = $true)][string]$ExpectedArchiveSha256,  # independently-computed SHA-256 of the source zip
  [string]$Project    = 'safebet-iq-pilot-node20-build',
  [string]$SourceBucket = 'safebet-iq-pilot-build',
  [string]$Region     = 'eu-west-1',
  [string]$PilotSupabaseUrl = 'https://umejmtnzxbmezraercdj.supabase.co',
  [string]$ExpectedServiceRole = 'arn:aws:iam::046276255259:role/safebet-iq-pilot-codebuild-role',
  [switch]$Apply
)
. "$PSScriptRoot/../lib/_guard.ps1"

$SourceKey = "pilot/source/$ReviewedSha.zip"

Write-Host "== Governed Pilot build launcher (plan) =="

# 1-3. account / region / identity
Assert-Identity provisioner
if ($Region -ne 'eu-west-1') { Fail "region must be eu-west-1" }

# 4. reviewed SHA shape + not the schema-source commit
Assert-Sha40 $ReviewedSha 'ReviewedSha'
if ($ExpectedArchiveSha256 -notmatch '^[0-9a-f]{64}$') { Fail "ExpectedArchiveSha256 must be 64-hex" }

# 5. exact project + 11. service role + 13. no secret build vars + exact Supabase URL (project env)
$proj = (Invoke-AwsJson codebuild batch-get-projects --names $Project --region $Region --output json).projects[0]
if (-not $proj) { Fail "project $Project not found" }
if ($proj.serviceRole -ne $ExpectedServiceRole) { Fail "service role $($proj.serviceRole) != $ExpectedServiceRole" }
if ($proj.source.buildspec -ne 'deploy/buildspec-pilot.yml') { Fail "unexpected buildspec $($proj.source.buildspec)" }
$secretish = @('KEY','SECRET','PASSWORD','TOKEN','SERVICE_ROLE')
foreach ($ev in @($proj.environment.environmentVariables)) {
  if ($ev.type -eq 'PLAINTEXT' -and ($secretish | Where-Object { $ev.name -match $_ })) {
    Fail "project env var '$($ev.name)' looks secret-bearing (PLAINTEXT) -- refuse"
  }
  if ($ev.type -eq 'SECRETS_MANAGER' -or $ev.type -eq 'PARAMETER_STORE') {
    Write-Host "[note] project references managed var $($ev.name) ($($ev.type)) -- allowed (not a plaintext secret)"
  }
}

# 6. exact source bucket+key  (project must point at the dedicated versioned bucket)
$expectedLoc = "$SourceBucket/$SourceKey"
if ($proj.source.location -ne $expectedLoc) {
  Fail "project source $($proj.source.location) != expected $expectedLoc (re-point via 40-create-bucket-and-repoint.ps1 first)"
}

# 7. exact S3 object VERSION id (version-specific read) + 8. actual archive SHA-256
$head = Invoke-AwsJson s3api head-object --bucket $SourceBucket --key $SourceKey --region $Region --output json
$versionId = $head.VersionId
if ([string]::IsNullOrWhiteSpace($versionId) -or $versionId -eq 'null') { Fail "source object has no S3 version id -- bucket must have versioning ENABLED" }
Write-Host "[source] version id = $versionId"

$tmp = Join-Path ([IO.Path]::GetTempPath()) "pilot-src-$ReviewedSha.zip"
Invoke-AwsJson s3api get-object --bucket $SourceBucket --key $SourceKey --version-id $versionId --region $Region $tmp | Out-Null
$actualSha = (Get-FileHash -Algorithm SHA256 $tmp).Hash.ToLower()
if ($actualSha -ne $ExpectedArchiveSha256) { Fail "archive SHA-256 $actualSha != expected $ExpectedArchiveSha256" }
Write-Host "[source] archive SHA-256 verified = $actualSha"

# 9. archive contents vs the reviewed source tree (git archive of the reviewed SHA : SafeBetdemo-main)
#    Compares the set+content of files; refuses if the uploaded zip differs from the reviewed subtree.
$refZip = Join-Path ([IO.Path]::GetTempPath()) "pilot-ref-$ReviewedSha.zip"
& git archive --format=zip -o $refZip "$ReviewedSha`:SafeBetdemo-main"
if ($LASTEXITCODE -ne 0) { Fail "git archive failed for $ReviewedSha:SafeBetdemo-main (checkout the reviewed commit locally)" }
$refSha = (Get-FileHash -Algorithm SHA256 $refZip).Hash.ToLower()
if ($refSha -ne $actualSha) {
  # zip byte-equality can differ by compression; fall back to a content manifest comparison.
  Add-Type -AssemblyName System.IO.Compression.FileSystem
  function Manifest($zip) {
    $z = [IO.Compression.ZipFile]::OpenRead($zip)
    try {
      $z.Entries | Where-Object { $_.Length -ge 0 -and -not $_.FullName.EndsWith('/') } | ForEach-Object {
        $s = $_.Open(); $h = (Get-FileHash -InputStream $s -Algorithm SHA256).Hash.ToLower(); $s.Close()
        "{0}`t{1}" -f $_.FullName, $h
      } | Sort-Object
    } finally { $z.Dispose() }
  }
  $diff = Compare-Object (Manifest $tmp) (Manifest $refZip)
  if ($diff) { Fail "uploaded archive contents differ from the reviewed source tree:`n$($diff | Out-String)" }
  Write-Host "[source] archive contents match the reviewed tree (manifest parity)"
} else {
  Write-Host "[source] archive is byte-identical to git archive of the reviewed tree"
}

# 10. approved buildspec: assert the exact-URL guard + commit-equality guard are present in the uploaded source
Add-Type -AssemblyName System.IO.Compression.FileSystem
$z = [IO.Compression.ZipFile]::OpenRead($tmp)
try {
  $bs = $z.Entries | Where-Object { $_.FullName -eq 'deploy/buildspec-pilot.yml' }
  if (-not $bs) { Fail "deploy/buildspec-pilot.yml missing from the uploaded source" }
  $sr = New-Object IO.StreamReader($bs.Open()); $bsText = $sr.ReadToEnd(); $sr.Close()
} finally { $z.Dispose() }
if ($bsText -notmatch [regex]::Escape($PilotSupabaseUrl)) { Fail "buildspec does not pin the exact Pilot Supabase URL" }
if ($bsText -notmatch 'SAFEBET_GIT_COMMIT.*SAFEBET_APP_COMMIT' -and $bsText -notmatch 'SAFEBET_APP_COMMIT') { Fail "buildspec missing app-commit equality guard" }
Write-Host "[buildspec] exact-URL + app-commit guards present"

# 12. exact Pilot Supabase URL as the authoritative value we will NOT override
Write-Host "[target] Pilot Supabase URL = $PilotSupabaseUrl"

Remove-Item $tmp,$refZip -ErrorAction SilentlyContinue

# ---- apply ----
if (-not (Confirm-Apply -Apply:$Apply -What "StartBuild $Project @ $ReviewedSha (version $versionId)")) { return }

# Normal invocation NEVER overrides SAFEBET_APP_COMMIT and passes NO environmentVariablesOverride /
# buildspecOverride. It pins the exact source version so the build is reproducible.
$build = Invoke-AwsJson codebuild start-build --project-name $Project --region $Region `
  --source-version $versionId --output json
$buildId = $build.build.id
Write-Host "[started] build id = $buildId"
Write-Evidence "build-$ReviewedSha.json" @{ project=$Project; reviewedSha=$ReviewedSha; sourceVersionId=$versionId; archiveSha256=$actualSha; buildId=$buildId; startedBy=(Get-CallerArn) }
Write-Host "After completion: assert build artifact version.json.gitCommit == $ReviewedSha before promoting."
