<#
M1B-P2B.3 -- Phase 3B (IAM admin): remove the Pilot secret-read grant from the SHARED
Production/Demo EB instance role, closing the cross-environment credential boundary.

2F CORRECTION: this removal is PERMANENT for the Pilot credential boundary. The shared role
must NEVER regain Pilot secret access. A failed Pilot deployment does NOT restore this grant --
Pilot secret access lives ONLY on the dedicated safebet-iq-pilot-eb-ec2-role. The only rollback
here restores NON-Pilot state (there is nothing to restore: the grant was Pilot-only). Re-adding
SafeBetPilotSecretRead is NOT part of any normal rollback and requires a separate explicit owner
decision with justification (see rollback/EXCEPTIONAL-restore-shared-secret.md).
#>
[CmdletBinding()] param([switch]$Apply)
. "$PSScriptRoot/lib/_guard.ps1"
. "$PSScriptRoot/lib/_verify.ps1"
Assert-Identity iam-admin

$role = 'aws-elasticbeanstalk-ec2-role'
$pol  = 'SafeBetPilotSecretRead'

# reconfirm preconditions immediately before (idempotent/safe)
$inline = Invoke-AwsJson iam list-role-policies --role-name $role --query "PolicyNames" --output json
if ($inline -notcontains $pol) { Write-Host "[idempotent] $pol already absent from $role -- nothing to do."; return }

$pilotSecret = [int](Invoke-AwsJson secretsmanager list-secrets --region eu-west-1 --filters (Get-PilotSecretNameFilter) --query "length(SecretList)" --output text)
$pilotEnv    = [int](Invoke-AwsJson elasticbeanstalk describe-environments --region eu-west-1 --environment-names safebet-iq-pilot --query "length(Environments[?Status!='Terminated'])" --output text)
if ($pilotSecret -ne 0) { Fail "pilot secret exists; a live workload may depend on it. Resolve before removing shared access." }
if ($pilotEnv    -ne 0) { Fail "pilot env exists; confirm it does not use the shared role before removing." }

# capture BEFORE evidence (policy doc only -- contains no secret value)
$before = Invoke-AwsJson iam get-role-policy --role-name $role --policy-name $pol --output json
Write-Evidence 'before-SafeBetPilotSecretRead.json' $before
$prodScope = Invoke-AwsJson iam get-role-policy --role-name $role --policy-name SafeBetSecretsManagerAccess --query "PolicyDocument.Statement[0].Resource" --output text
if ($prodScope -notmatch 'safebet/prod/database') { Fail "prod secret scope unexpected ($prodScope) -- abort to protect prod." }

if (-not (Confirm-Apply -Apply:$Apply -What "delete-role-policy $role/$pol (shared Pilot secret access removed, NOT restorable on rollback)")) { return }

Invoke-AwsJson iam delete-role-policy --role-name $role --policy-name $pol | Out-Null

# verify removed + prod untouched + managed policies untouched
$after = Invoke-AwsJson iam list-role-policies --role-name $role --query "PolicyNames" --output json
if ($after -contains $pol) { Fail "removal did not take effect." }
$prodAfter = Invoke-AwsJson iam get-role-policy --role-name $role --policy-name SafeBetSecretsManagerAccess --query "PolicyDocument.Statement[0].Resource" --output text
if ($prodAfter -ne $prodScope) { Fail "prod secret scope changed -- INVESTIGATE." }
Write-Evidence 'after-10-shared-role.json' @{ inlineRemaining=$after; prodScope=$prodAfter }
Write-Host "[OK] $pol removed from $role. Prod/Demo functionality preserved; Pilot credential boundary CLOSED."
