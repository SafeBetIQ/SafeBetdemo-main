# M1B-P2B.4 -- shared fail-closed guards for the Pilot IAM execution pack.
# Dot-source at the top of every script:  . "$PSScriptRoot/lib/_guard.ps1"
# Nothing here mutates AWS. These helpers FAIL CLOSED (throw) on any mismatch.
#
# TESTABILITY: Fail THROWS (it does not call exit), so a script run via `powershell -File`
# still returns a non-zero exit code on an uncaught throw, while the mocked unit tests can catch
# it. AWS invocation goes through $script:AwsInvoker, which the tests replace with a deterministic
# mock (no live calls). See tests/pilot/execPack.Tests.ps1.

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$script:ACCOUNT = '046276255259'
$script:REGION  = 'eu-west-1'
$script:PROVISIONER_ARN_PREFIX = 'arn:aws:sts::046276255259:assumed-role/SafeBetIQPilotProvisioner/'
$script:IAMADMIN_ARN_PREFIX    = 'arn:aws:sts::046276255259:assumed-role/SafeBetIQPilotIamAdmin/'
$script:BACKUP_USER_ARN        = 'arn:aws:iam::046276255259:user/safebetiq-backup-user'
$script:SCHEMA_SOURCE_COMMIT   = '379141e45c7f6f9db1888ebaebfa45fbf86a993e'

# Tests assign a scriptblock here: param($argList) -> @{ Out=<string>; Code=<int> }. Null => real aws.
$script:AwsInvoker = $null

function Fail([string]$m) { throw "[FAIL-CLOSED] $m" }

function Invoke-AwsRaw {
  param([string[]]$ArgList)
  if ($null -ne $script:AwsInvoker) { return (& $script:AwsInvoker $ArgList) }
  $out = & aws @ArgList 2>&1
  return @{ Out = ($out | Out-String); Code = $LASTEXITCODE }
}

function Invoke-AwsJson {
  # Run aws CLI, parse JSON, fail closed on non-zero exit.
  param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Args)
  $r = Invoke-AwsRaw $Args
  if ($r.Code -ne 0) { Fail "aws $($Args -join ' ') -> exit $($r.Code)`n$($r.Out)" }
  $t = "$($r.Out)"
  if ([string]::IsNullOrWhiteSpace($t)) { return $null }
  try { return ($t | ConvertFrom-Json) } catch { return $t.Trim() }
}

# Classify a read probe: 'present' (exit 0), 'absent' (NoSuchEntity/NotFound/404), or 'denied'
# (AccessDenied/403). A DENIED probe must NOT be treated as absence -- the caller aborts.
function Get-AwsEntityState {
  param([string[]]$ArgList)
  $r = Invoke-AwsRaw $ArgList
  if ($r.Code -eq 0) { return 'present' }
  $o = "$($r.Out)"
  if ($o -match 'NoSuchEntity|NotFound|Not Found|404|does not exist|ResourceNotFoundException') { return 'absent' }
  if ($o -match 'AccessDenied|not authorized|403|Forbidden') { return 'denied' }
  return "error: $o"
}

function Get-CallerArn {
  $id = Invoke-AwsJson sts get-caller-identity --output json
  if ($id.Account -ne $script:ACCOUNT) { Fail "wrong account $($id.Account); expected $script:ACCOUNT" }
  return $id.Arn
}

function Assert-Account { [void](Get-CallerArn) }

function Assert-NotBackupUser {
  $arn = Get-CallerArn
  if ($arn -eq $script:BACKUP_USER_ARN) {
    Fail "refusing to run as the long-lived admin backup-user ($arn). Use the MFA provisioner / dedicated IAM admin."
  }
}

function Assert-Identity([ValidateSet('provisioner','iam-admin')][string]$Kind) {
  $arn = Get-CallerArn
  if ($arn -eq $script:BACKUP_USER_ARN) { Fail "backup-user is not permitted for '$Kind' actions." }
  $prefix = if ($Kind -eq 'provisioner') { $script:PROVISIONER_ARN_PREFIX } else { $script:IAMADMIN_ARN_PREFIX }
  # An assumed-role session ARN is arn:aws:sts::<acct>:assumed-role/<role>/<session> -- the prefix
  # match also enforces that an MFA-governed role session (not a bare user) is in effect.
  if (-not $arn.StartsWith($prefix)) { Fail "identity $arn is not the expected '$Kind' (prefix $prefix). Establish the correct MFA session first." }
  Write-Host "[identity] OK: $Kind session ($arn)"
  return $arn
}

function Assert-Sha40([string]$sha, [string]$label) {
  if ($sha -notmatch '^[0-9a-f]{40}$') { Fail "$label is not a 40-char lowercase hex SHA: '$sha'" }
  if ($sha -eq $script:SCHEMA_SOURCE_COMMIT) { Fail "$label must not equal the schema-source commit ($script:SCHEMA_SOURCE_COMMIT)" }
}

function Confirm-Apply([switch]$Apply, [string]$What) {
  # Mutation gate. Without -Apply this is a read-only PLAN. With -Apply the operator must
  # type the exact confirmation phrase; no silent or defaulted 'yes'.
  if (-not $Apply) { Write-Host "[PLAN] (read-only) would: $What`n       re-run with -Apply to execute." ; return $false }
  $phrase = "APPLY $What"
  $typed  = Read-Host "Type exactly to proceed:  $phrase"
  if ($typed -ne $phrase) { Fail "confirmation mismatch; aborting without changes." }
  return $true
}

function Redact([string]$s) {
  if ([string]::IsNullOrEmpty($s)) { return '***' }
  if ($s.Length -le 8) { return '***' }
  return ($s.Substring(0,4) + '...redacted...' + $s.Substring($s.Length-4))
}

# Assert the caller owns the bucket (fail closed on a different owner / name-squat) and that it is
# in eu-west-1, BEFORE modifying an existing bucket. Uses --expected-bucket-owner (403 on mismatch).
function Assert-BucketOwnedAndRegion([string]$bucket) {
  $state = Get-AwsEntityState @('s3api','head-bucket','--bucket',$bucket,'--expected-bucket-owner',$script:ACCOUNT)
  if ($state -eq 'denied') { Fail "bucket $bucket is not owned by $script:ACCOUNT (or access denied) -- refuse to modify." }
  if ($state -ne 'present') { Fail "bucket $bucket ownership probe inconclusive: $state" }
  $loc = Invoke-AwsJson s3api get-bucket-location --bucket $bucket --expected-bucket-owner $script:ACCOUNT --query 'LocationConstraint' --output text
  if ("$loc" -ne 'eu-west-1') { Fail "bucket $bucket region is '$loc', expected eu-west-1." }
}

function Write-Evidence([string]$name, $obj) {
  $dir = Join-Path $PSScriptRoot '..' | Join-Path -ChildPath 'evidence'
  New-Item -ItemType Directory -Force -Path $dir | Out-Null
  $path = Join-Path $dir $name
  ($obj | ConvertTo-Json -Depth 30) | Out-File -Encoding utf8 $path
  Write-Host "[evidence] $path"
}
