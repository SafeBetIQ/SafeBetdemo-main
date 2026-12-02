<#
M1B-P2B.4 -- Post-apply permission verification (read-only) + redacted evidence.

Runs the EXPECTED allow/deny matrix with simulate-principal-policy, supplying the relevant condition
context per check (eu-west-1 for Pilot resources; af-south-1 for the actual Production secret). An
ALLOW expectation requires EvalDecision == 'allowed' EXACTLY; a DENY requires a *Deny decision; a
MISSING/empty result is treated as FAILURE (never success) -- see Test-MatrixDecision.

Correction 5:
  * The shared Production/Demo role's EXISTING Production secret access is a known B-IAM-1 finding and
    is PRESERVED by this narrowly-scoped remediation -- it is expected to remain ALLOW (simulated with
    aws:RequestedRegion=af-south-1), NOT denied.
  * Provisioner: exact Pilot CodeBuild project ops ALLOW; an UNRELATED project mutation DENY.
  * Pilot roles: unrelated S3 DENY.

LIMITATIONS: simulate-principal-policy evaluates IDENTITY policies (+ boundaries) only -- it does NOT
evaluate S3 bucket policies, KMS key policies, or SCPs, and ignores conditions without supplied
context. Bucket-policy effects (the shared-role Deny on safebet-iq-pilot-build, source/build write
restrictions) must be confirmed with REAL S3 calls (printed below). This script does NOT assume any
live instance role and does NOT retrieve any secret.
#>
[CmdletBinding()] param()
. "$PSScriptRoot/lib/_guard.ps1"
. "$PSScriptRoot/lib/_verify.ps1"
[void](Get-CallerArn)

$EU = 'ContextKeyName=aws:RequestedRegion,ContextKeyValues=eu-west-1,ContextKeyType=string'
$AF = 'ContextKeyName=aws:RequestedRegion,ContextKeyValues=af-south-1,ContextKeyType=string'
$PILOT_SECRET  = 'arn:aws:secretsmanager:eu-west-1:046276255259:secret:safebet-iq/pilot/supabase-service-role-key-AbCdEf'
$PROD_SECRET   = 'arn:aws:secretsmanager:af-south-1:046276255259:secret:safebet/prod/database-4nmIZg'
$DEMO_SECRET   = 'arn:aws:secretsmanager:eu-west-1:046276255259:secret:safebet/demo/database-XxXxXx'       # representative non-Pilot ARN
$GUARD_SECRET  = 'arn:aws:secretsmanager:eu-west-1:046276255259:secret:safebet/guardian/database-YyYyYy'   # representative non-Pilot ARN
$PILOT_PROJECT_ARN     = 'arn:aws:codebuild:eu-west-1:046276255259:project/safebet-iq-pilot-node20-build'
$UNRELATED_PROJECT_ARN = 'arn:aws:codebuild:eu-west-1:046276255259:project/safebet-iq-demo-node20-build'
$UNRELATED_S3          = 'arn:aws:s3:::safebet-iq-deployments-eu/some/object'

$R_SHARED = 'arn:aws:iam::046276255259:role/aws-elasticbeanstalk-ec2-role'
$R_PILOT  = 'arn:aws:iam::046276255259:role/safebet-iq-pilot-eb-ec2-role'
$R_CB     = 'arn:aws:iam::046276255259:role/safebet-iq-pilot-codebuild-role'
$R_PROV   = 'arn:aws:iam::046276255259:role/SafeBetIQPilotProvisioner'

$script:rows = @()
function Chk([string]$principal, [string]$label, [string[]]$actions, $resources, [string]$ctx, [ValidateSet('allow','deny')][string]$expect) {
  $a = @('iam','simulate-principal-policy','--policy-source-arn',$principal,'--action-names') + $actions
  if ($resources) { $a += '--resource-arns'; $a += $resources }
  if ($ctx) { $a += @('--context-entries',$ctx) }
  $a += @('--query','EvaluationResults[].{a:EvalActionName,d:EvalDecision}','--output','json')
  $res = Invoke-AwsJson @a
  if (-not $res) { $script:rows += [pscustomobject]@{ principal=$label; action=($actions -join ','); decision='<missing>'; expected=$expect; pass=$false }; return }
  foreach ($e in @($res)) {
    $pass = Test-MatrixDecision $expect $e.d
    $script:rows += [pscustomobject]@{ principal=$label; action=$e.a; decision=$e.d; expected=$expect; pass=$pass }
  }
}

# (1) Dedicated Pilot EC2 role
Chk $R_PILOT 'pilot-ec2' @('secretsmanager:GetSecretValue') @($PILOT_SECRET) $EU 'allow'
Chk $R_PILOT 'pilot-ec2' @('secretsmanager:GetSecretValue') @($PROD_SECRET)  $AF 'deny'
Chk $R_PILOT 'pilot-ec2' @('secretsmanager:GetSecretValue') @($DEMO_SECRET)  $EU 'deny'
Chk $R_PILOT 'pilot-ec2' @('secretsmanager:GetSecretValue') @($GUARD_SECRET) $EU 'deny'
Chk $R_PILOT 'pilot-ec2' @('iam:CreateRole','bedrock:InvokeModel','aws-marketplace:Subscribe') $null $EU 'deny'
Chk $R_PILOT 'pilot-ec2' @('s3:GetObject','s3:PutObject') @($UNRELATED_S3) $EU 'deny'
# (2) Shared Prod/Demo EC2 role -- Pilot secret DENY (3B); Production secret PRESERVED (B-IAM-1)
Chk $R_SHARED 'shared-ec2' @('secretsmanager:GetSecretValue') @($PILOT_SECRET) $EU 'deny'
Chk $R_SHARED 'shared-ec2' @('secretsmanager:GetSecretValue') @($PROD_SECRET)  $AF 'allow'
# (3) Pilot CodeBuild role -- no runtime secret, cannot self-start
Chk $R_CB 'pilot-codebuild' @('secretsmanager:GetSecretValue') @($PILOT_SECRET) $EU 'deny'
Chk $R_CB 'pilot-codebuild' @('codebuild:StartBuild') @($PILOT_PROJECT_ARN) $EU 'deny'
# (4) Provisioner -- secret retrieval DENY; exact project ops ALLOW; unrelated project mutation DENY; IAM admin DENY
Chk $R_PROV 'provisioner' @('secretsmanager:GetSecretValue') @($PILOT_SECRET) $EU 'deny'
Chk $R_PROV 'provisioner' @('codebuild:StartBuild','codebuild:UpdateProject') @($PILOT_PROJECT_ARN) $EU 'allow'
Chk $R_PROV 'provisioner' @('codebuild:UpdateProject') @($UNRELATED_PROJECT_ARN) $EU 'deny'
Chk $R_PROV 'provisioner' @('iam:CreateRole','iam:PutRolePolicy') $null $EU 'deny'

$script:rows | Format-Table -AutoSize
Write-Evidence 'matrix-observed.json' @{ note='observed via simulate-principal-policy; identity-policy scope only'; results=$script:rows }
$fail = @($script:rows | Where-Object { -not $_.pass })
if ($fail.Count -gt 0) { Write-Host "`n[FAIL] $($fail.Count) expectation(s) unmet:"; $fail | Format-Table -AutoSize; Fail "permission matrix did not meet expectations" }

Write-Host "`n[OK] all identity-policy expectations met (observed). Expected-only (bucket policy, NOT simulatable) -- confirm with REAL calls:"
Write-Host "   (shared-ec2 session)   aws s3 ls s3://safebet-iq-pilot-build                 # expect AccessDenied"
Write-Host "   (unauthorised session) aws s3api put-object --bucket safebet-iq-pilot-build --key pilot/source/x # expect AccessDenied"
