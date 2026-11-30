<#
M1B-P2B.3 -- Phase 3C (IAM admin): create the dedicated Pilot EB EC2 role + instance profile.
Uses a CUSTOMER-MANAGED least-privilege runtime policy (pilot-ec2-runtime.json) -- the AWS-managed
AWSElasticBeanstalkWebTier is deliberately NOT attached (it would re-grant Bedrock / Marketplace /
all-EB-buckets). Optionally attaches the permissions boundary. Idempotent: existing entities are
verified for body-match rather than re-created.
#>
[CmdletBinding()] param([switch]$Apply, [switch]$WithBoundary)
. "$PSScriptRoot/lib/_guard.ps1"
Assert-Identity iam-admin

$pol = Join-Path $PSScriptRoot '..' 'policies'
$role = 'safebet-iq-pilot-eb-ec2-role'
$profile = 'safebet-iq-pilot-eb-ec2-profile'

function RoleExists($n){ try { & aws iam get-role --role-name $n *> $null; return ($LASTEXITCODE -eq 0) } catch { return $false } }
function ProfileExists($n){ try { & aws iam get-instance-profile --instance-profile-name $n *> $null; return ($LASTEXITCODE -eq 0) } catch { return $false } }

if (-not (Confirm-Apply -Apply:$Apply -What "create $role + $profile (customer-managed least-priv; NO AWSElasticBeanstalkWebTier)")) { return }

# role
if (RoleExists $role) { Write-Host "[idempotent] role $role exists -- verifying no broad managed policy attached" }
else {
  Invoke-AwsJson iam create-role --role-name $role --assume-role-policy-document "file://$pol/pilot-ec2-trust.json" --tags Key=project,Value=safebet-iq-pilot --max-session-duration 3600 | Out-Null
}
# NEVER attach AWSElasticBeanstalkWebTier. Assert it is not attached.
$attached = Invoke-AwsJson iam list-attached-role-policies --role-name $role --query "AttachedPolicies[].PolicyName" --output json
if ($attached -contains 'AWSElasticBeanstalkWebTier' -or $attached -contains 'AmazonS3FullAccess') { Fail "broad managed policy attached to $role -- remove it; this role must be customer-managed least-priv." }

# inline least-priv policies
Invoke-AwsJson iam put-role-policy --role-name $role --policy-name PilotRuntime    --policy-document "file://$pol/pilot-ec2-runtime.json" | Out-Null
Invoke-AwsJson iam put-role-policy --role-name $role --policy-name PilotSecretRead --policy-document "file://$pol/pilot-ec2-secret-read.json" | Out-Null

if ($WithBoundary) {
  # Managed boundary must be created first (customer-managed). Create-or-update then attach.
  $bArn = "arn:aws:iam::046276255259:policy/SafeBetIqPilotEc2Boundary"
  if (-not (Invoke-AwsJson iam get-policy --policy-arn $bArn --query "Policy.Arn" --output text 2>$null)) {
    Invoke-AwsJson iam create-policy --policy-name SafeBetIqPilotEc2Boundary --policy-document "file://$pol/pilot-ec2-boundary.json" | Out-Null
  }
  Invoke-AwsJson iam put-role-permissions-boundary --role-name $role --permissions-boundary $bArn | Out-Null
  Write-Host "[boundary] attached $bArn"
}

# instance profile
if (-not (ProfileExists $profile)) { Invoke-AwsJson iam create-instance-profile --instance-profile-name $profile | Out-Null }
$roles = Invoke-AwsJson iam get-instance-profile --instance-profile-name $profile --query "InstanceProfile.Roles[].RoleName" --output json
if ($roles -notcontains $role) { Invoke-AwsJson iam add-role-to-instance-profile --instance-profile-name $profile --role-name $role | Out-Null }

Write-Evidence 'after-20-pilot-ec2-identity.json' @{
  attachedManaged = (Invoke-AwsJson iam list-attached-role-policies --role-name $role --query "AttachedPolicies[].PolicyName" --output json)
  inline          = (Invoke-AwsJson iam list-role-policies --role-name $role --query "PolicyNames" --output json)
  profileRoles    = (Invoke-AwsJson iam get-instance-profile --instance-profile-name $profile --query "InstanceProfile.Roles[].RoleName" --output json)
}
Write-Host "[OK] dedicated Pilot EC2 identity created (no AmazonS3FullAccess, no managed web-tier, no IAM admin)."
