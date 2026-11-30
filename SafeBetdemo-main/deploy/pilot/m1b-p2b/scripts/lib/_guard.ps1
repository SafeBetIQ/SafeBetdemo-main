# M1B-P2B.3 -- shared fail-closed guards for the Pilot IAM execution pack.
# Dot-source at the top of every script:  . "$PSScriptRoot/lib/_guard.ps1"
# Nothing here mutates AWS. These helpers FAIL CLOSED (throw) on any mismatch.

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$script:ACCOUNT = '046276255259'
$script:REGION  = 'eu-west-1'
$script:PROVISIONER_ARN_PREFIX = 'arn:aws:sts::046276255259:assumed-role/SafeBetIQPilotProvisioner/'
$script:IAMADMIN_ARN_PREFIX    = 'arn:aws:sts::046276255259:assumed-role/SafeBetIQPilotIamAdmin/'
$script:BACKUP_USER_ARN        = 'arn:aws:iam::046276255259:user/safebetiq-backup-user'
$script:SCHEMA_SOURCE_COMMIT   = '379141e45c7f6f9db1888ebaebfa45fbf86a993e'

function Fail([string]$m) { Write-Error "[FAIL-CLOSED] $m"; exit 1 }

function Invoke-AwsJson {
  # Run aws CLI, parse JSON, fail closed on non-zero exit.
  param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Args)
  $raw = & aws @Args 2>&1
  if ($LASTEXITCODE -ne 0) { Fail "aws $($Args -join ' ') -> exit $LASTEXITCODE`n$raw" }
  if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
  try { return ($raw | ConvertFrom-Json) } catch { return $raw }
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
  if (-not $arn.StartsWith($prefix)) { Fail "identity $arn is not the expected '$Kind' (prefix $prefix). Establish the correct MFA session first." }
  Write-Host "[identity] OK: $Kind session ($arn)"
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
  if ([string]::IsNullOrEmpty($s)) { return $s }
  if ($s.Length -le 8) { return '***' }
  return ($s.Substring(0,4) + '...redacted...' + $s.Substring($s.Length-4))
}

function Write-Evidence([string]$name, $obj) {
  $dir = Join-Path $PSScriptRoot '..' | Join-Path -ChildPath 'evidence'
  New-Item -ItemType Directory -Force -Path $dir | Out-Null
  $path = Join-Path $dir $name
  ($obj | ConvertTo-Json -Depth 20) | Out-File -Encoding utf8 $path
  Write-Host "[evidence] $path"
}
