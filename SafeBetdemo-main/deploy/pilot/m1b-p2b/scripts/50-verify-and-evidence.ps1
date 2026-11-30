<#
M1B-P2B.3 -- Post-apply verification + permission matrix (read-only) + redacted evidence.
Re-runs the expected allow/deny matrix with simulate-principal-policy (region context supplied),
and writes redacted evidence. Prints PASS/FAIL per expectation. Mutates nothing.

LIMITATION (documented in MATRIX.md): simulate-principal-policy evaluates IDENTITY policies (and
permissions boundaries) only. It does NOT evaluate S3 bucket policies, KMS key policies, or SCPs,
and it ignores conditions unless the relevant context key is supplied (we supply aws:RequestedRegion).
Bucket-policy effects (e.g. DenySharedProdDemoEc2Role on safebet-iq-pilot-build) must be verified
separately with real calls after apply.
#>
[CmdletBinding()] param()
. "$PSScriptRoot/lib/_guard.ps1"
[void](Get-CallerArn)

$ctx = 'ContextKeyName=aws:RequestedRegion,ContextKeyValues=eu-west-1,ContextKeyType=string'
$PILOT_SECRET = 'arn:aws:secretsmanager:eu-west-1:046276255259:secret:safebet-iq/pilot/supabase-service-role-key-AbCdEf'
$PROD_SECRET  = 'arn:aws:secretsmanager:af-south-1:046276255259:secret:safebet/prod/database-4nmIZg'
$script:results = @()

function Check([string]$principalArn, [string]$label, [string[]]$actions, [string[]]$resources, [ValidateSet('allow','deny')][string]$expect) {
  $a = @('iam','simulate-principal-policy','--policy-source-arn',$principalArn,'--action-names') + $actions
  if ($resources -and $resources.Count -gt 0) { $a += '--resource-arns'; $a += $resources }
  $a += @('--context-entries',$ctx,'--query','EvaluationResults[].{a:EvalActionName,d:EvalDecision}','--output','json')
  foreach ($e in (Invoke-AwsJson @a)) {
    $deny = ($e.d -match 'Deny')
    $pass = if ($expect -eq 'deny') { $deny } else { -not $deny }
    $script:results += [pscustomobject]@{ principal=$label; action=$e.a; decision=$e.d; expected=$expect; pass=$pass }
  }
}

# (1) Dedicated Pilot EC2 role
Check 'arn:aws:iam::046276255259:role/safebet-iq-pilot-eb-ec2-role' 'pilot-ec2' @('secretsmanager:GetSecretValue') @($PILOT_SECRET) 'allow'
Check 'arn:aws:iam::046276255259:role/safebet-iq-pilot-eb-ec2-role' 'pilot-ec2' @('secretsmanager:GetSecretValue') @($PROD_SECRET) 'deny'
Check 'arn:aws:iam::046276255259:role/safebet-iq-pilot-eb-ec2-role' 'pilot-ec2' @('iam:CreateRole','bedrock:InvokeModel','aws-marketplace:Subscribe') $null 'deny'
# (2) Shared Prod/Demo EC2 role -- pilot secret denied AFTER 3B; prod denied too
Check 'arn:aws:iam::046276255259:role/aws-elasticbeanstalk-ec2-role' 'shared-ec2' @('secretsmanager:GetSecretValue') @($PILOT_SECRET) 'deny'
Check 'arn:aws:iam::046276255259:role/aws-elasticbeanstalk-ec2-role' 'shared-ec2' @('secretsmanager:GetSecretValue') @($PROD_SECRET) 'deny'
# (3) Pilot CodeBuild role -- cannot StartBuild, cannot read any secret
Check 'arn:aws:iam::046276255259:role/safebet-iq-pilot-codebuild-role' 'pilot-codebuild' @('codebuild:StartBuild') $null 'deny'
Check 'arn:aws:iam::046276255259:role/safebet-iq-pilot-codebuild-role' 'pilot-codebuild' @('secretsmanager:GetSecretValue') @($PILOT_SECRET) 'deny'
# (4) Provisioner -- StartBuild allowed; IAM admin denied (no self-elevation)
Check 'arn:aws:iam::046276255259:role/SafeBetIQPilotProvisioner' 'provisioner' @('codebuild:StartBuild','codebuild:UpdateProject') $null 'allow'
Check 'arn:aws:iam::046276255259:role/SafeBetIQPilotProvisioner' 'provisioner' @('iam:CreateRole','iam:PutRolePolicy','iam:AttachRolePolicy','iam:CreatePolicyVersion') $null 'deny'

$script:results | Format-Table -AutoSize
Write-Evidence 'matrix-observed.json' $script:results
$fail = $script:results | Where-Object { -not $_.pass }
if ($fail) { Write-Host "`n[FAIL] $($fail.Count) expectation(s) not met:"; $fail | Format-Table -AutoSize; exit 1 }
Write-Host "`n[OK] all identity-policy expectations met. Now verify bucket-policy denial with a REAL call, e.g.:"
Write-Host "  (as shared-ec2 session) aws s3 ls s3://safebet-iq-pilot-build  # expect AccessDenied"
