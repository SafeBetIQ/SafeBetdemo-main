<#
M1B-P2B.4 -- Trusted governed launcher for the Pilot CodeBuild.

HONEST SCOPE / BYPASS SURFACE
  This launcher makes a CORRECT governed build easy and an INCORRECT one fail closed BEFORE
  StartBuild. It is NOT a security boundary by itself. The MFA provisioner REMAINS a trusted
  deployment principal that holds codebuild:StartBuild / UpdateProject on the project and can
  therefore bypass this launcher entirely (AWS API/Console). An unrestricted administrator can
  ALWAYS bypass it -- this pack does NOT and cannot claim to prevent that. The enforceable controls
  are: identity scoping (provisioner-only, exact project ARN -- see provisioner-policy-proposed.json),
  the in-build buildspec guards (SAFEBET_GIT_COMMIT==SAFEBET_APP_COMMIT, exact Pilot URL, no secret
  build vars), a VERSIONED source with the exact version pinned here, and a post-build gitCommit check.

Fixed, NON-overridable: project, source bucket, region, service role, Supabase URL (callers may not
substitute another). Read-only by default (prints the plan). Pass -Apply to StartBuild.
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][string]$ReviewedSha,            # merged feat HEAD (application authority)
  [Parameter(Mandatory = $true)][string]$ExpectedArchiveSha256,  # independently-computed source zip SHA-256
  [Parameter(Mandatory = $true)][string]$ExpectedSourceVersionId,# the approved S3 object version (no "latest")
  [Parameter(Mandatory = $true)][string]$PilotAnonKey,           # PUBLIC anon key -- never printed
  [Parameter(Mandatory = $true)][string]$DeploymentVersion,      # SAFEBET_EB_VERSION label
  [switch]$Apply
)
. "$PSScriptRoot/../lib/_guard.ps1"
. "$PSScriptRoot/../lib/_verify.ps1"

# Fixed Pilot constants (from _verify.ps1); not caller-overridable.
$Project = $script:PILOT_PROJECT; $SourceBucket = $script:PILOT_SOURCE_BUCKET; $Region = 'eu-west-1'
$SourceKey = "pilot/source/$ReviewedSha.zip"; $acct = '046276255259'

try {
  Write-Host "== Governed Pilot build launcher (plan) =="

  # identity / inputs
  Assert-Identity provisioner
  Assert-Sha40 $ReviewedSha 'ReviewedSha'
  if ($ExpectedArchiveSha256 -notmatch '^[0-9a-f]{64}$') { Fail "ExpectedArchiveSha256 must be 64-hex" }
  if ([string]::IsNullOrWhiteSpace($ExpectedSourceVersionId)) { Fail "ExpectedSourceVersionId is required" }
  if ([string]::IsNullOrWhiteSpace($PilotAnonKey)) { Fail "PilotAnonKey is required" }
  if ([string]::IsNullOrWhiteSpace($DeploymentVersion)) { Fail "DeploymentVersion is required" }

  # exact project config incl. project-level SAFEBET_APP_COMMIT == ReviewedSha, runtime image,
  # artifacts, service role, source location/buildspec, no secret plaintext vars
  $proj = (Invoke-AwsJson codebuild batch-get-projects --names $Project --region $Region --output json).projects[0]
  Assert-PilotProjectConfig $proj $ReviewedSha

  # explicitly-approved S3 object version (do NOT discover latest). Confirm it exists + matches.
  $head = Invoke-AwsJson s3api head-object --bucket $SourceBucket --key $SourceKey --version-id $ExpectedSourceVersionId --expected-bucket-owner $acct --region $Region --output json
  Assert-SourceVersion $ExpectedSourceVersionId $head.VersionId

  # download THAT version; verify SHA-256 + reviewed git-tree contents
  $tmp = Join-Path ([IO.Path]::GetTempPath()) "pilot-src-$ReviewedSha.zip"
  Invoke-AwsJson s3api get-object --bucket $SourceBucket --key $SourceKey --version-id $ExpectedSourceVersionId --expected-bucket-owner $acct --region $Region $tmp | Out-Null
  $actualSha = (Get-FileHash -Algorithm SHA256 $tmp).Hash.ToLower()
  Assert-Sha256 'archive' $actualSha $ExpectedArchiveSha256
  Write-Host "[source] version $ExpectedSourceVersionId SHA-256 verified"

  $refZip = Join-Path ([IO.Path]::GetTempPath()) "pilot-ref-$ReviewedSha.zip"
  & git archive --format=zip -o $refZip "$ReviewedSha`:SafeBetdemo-main"
  if ($LASTEXITCODE -ne 0) { Fail "git archive failed for the reviewed commit (checkout it locally first)" }
  Add-Type -AssemblyName System.IO.Compression.FileSystem
  function Manifest($zip) {
    $z = [IO.Compression.ZipFile]::OpenRead($zip)
    try { $z.Entries | Where-Object { -not $_.FullName.EndsWith('/') } | ForEach-Object {
        $s = $_.Open(); $h = (Get-FileHash -InputStream $s -Algorithm SHA256).Hash.ToLower(); $s.Close()
        "{0}`t{1}" -f $_.FullName, $h } | Sort-Object
    } finally { $z.Dispose() }
  }
  $bsText = $null
  $z = [IO.Compression.ZipFile]::OpenRead($tmp)
  try {
    $bs = $z.Entries | Where-Object { $_.FullName -eq 'deploy/buildspec-pilot.yml' }
    if (-not $bs) { Fail "deploy/buildspec-pilot.yml missing from uploaded source" }
    $sr = New-Object IO.StreamReader($bs.Open()); $bsText = $sr.ReadToEnd(); $sr.Close()
  } finally { $z.Dispose() }
  if (Compare-Object (Manifest $tmp) (Manifest $refZip)) { Fail "uploaded archive contents differ from the reviewed source tree" }
  if ($bsText -notmatch [regex]::Escape($script:PILOT_SUPABASE_URL)) { Fail "buildspec does not pin the exact Pilot Supabase URL" }
  if ($bsText -notmatch 'SAFEBET_APP_COMMIT') { Fail "buildspec missing app-commit guard" }
  Remove-Item $tmp,$refZip -ErrorAction SilentlyContinue
  Write-Host "[source] contents match reviewed tree; buildspec guards present"

  # Approved StartBuild overrides ONLY (never SAFEBET_APP_COMMIT; never a runtime secret).
  $overrides = @{
    SAFEBET_GIT_COMMIT            = $ReviewedSha
    NEXT_PUBLIC_SUPABASE_URL      = $script:PILOT_SUPABASE_URL
    NEXT_PUBLIC_SUPABASE_ANON_KEY = $PilotAnonKey
    SAFEBET_EB_VERSION            = $DeploymentVersion
  }
  Assert-StartBuildOverrides $overrides
  Write-Host "[overrides] approved set only (anon key withheld from output)"

  if (-not (Confirm-Apply -Apply:$Apply -What "StartBuild $Project @ $ReviewedSha (version $ExpectedSourceVersionId)")) { return }

  # Build the --environment-variables-override JSON; the anon key value is used but never echoed.
  $ovr = @(
    @{ name='SAFEBET_GIT_COMMIT'; value=$ReviewedSha; type='PLAINTEXT' },
    @{ name='NEXT_PUBLIC_SUPABASE_URL'; value=$script:PILOT_SUPABASE_URL; type='PLAINTEXT' },
    @{ name='NEXT_PUBLIC_SUPABASE_ANON_KEY'; value=$PilotAnonKey; type='PLAINTEXT' },
    @{ name='SAFEBET_EB_VERSION'; value=$DeploymentVersion; type='PLAINTEXT' }
  ) | ConvertTo-Json -Compress
  $build = Invoke-AwsJson codebuild start-build --project-name $Project --region $Region `
    --source-version $ExpectedSourceVersionId --environment-variables-override $ovr --output json
  $buildId = $build.build.id
  Write-Host "[started] build id = $buildId"
  Write-Evidence "build-$ReviewedSha.json" @{ project=$Project; reviewedSha=$ReviewedSha; sourceVersionId=$ExpectedSourceVersionId; archiveSha256=$actualSha; deploymentVersion=$DeploymentVersion; buildId=$buildId; startedBy=(Get-CallerArn); anonKey=(Redact $PilotAnonKey) }
  Write-Host "After completion: assert artifact version.json.gitCommit == $ReviewedSha before promoting."
}
catch {
  # Error reporting must not echo configuration values (anon key, overrides, secrets).
  Write-Error "[launcher] FAILED: $($_.Exception.Message -replace [regex]::Escape($PilotAnonKey),'<redacted>')"
  exit 1
}
