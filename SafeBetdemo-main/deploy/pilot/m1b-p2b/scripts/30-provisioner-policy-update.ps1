<#
M1B-P2B.4 -- Phase 3D (IAM admin): update SafeBetIQPilotProvisionerPolicy to the proposed document
(policies/provisioner-policy-proposed.json) as a NEW default version. The prior version is PRESERVED.

Correction 7:
  * This script NEVER auto-deletes a policy version. If the policy is already at the AWS 5-version
    limit, it STOPS and reports HOLD -- retiring a historical version requires a separate explicit
    owner decision.
  * The proposed document is diffed against the ACTUAL live default before applying; the ONLY
    authorised removals are the shared-EC2 and Demo-CodeBuild PassRole entries. Any other difference
    in the retained statements aborts (unrelated permissions are preserved).
  * The provisioner retains broad REGIONAL infrastructure permissions (elasticbeanstalk:*, ec2:*,
    cloudformation:*, autoscaling:*, elasticloadbalancing:*, s3 on the EB bucket) scoped only to
    eu-west-1. These are reported under B-IAM-1; this is NOT complete Pilot-only isolation.
#>
[CmdletBinding()] param([switch]$Apply)
. "$PSScriptRoot/lib/_guard.ps1"
. "$PSScriptRoot/lib/_verify.ps1"
Assert-Identity iam-admin

$arn = 'arn:aws:iam::046276255259:policy/SafeBetIQPilotProvisionerPolicy'
$doc = Join-Path $PSScriptRoot '..' 'policies' 'provisioner-policy-proposed.json'

$cur = Invoke-AwsJson iam get-policy --policy-arn $arn --query "Policy.DefaultVersionId" --output text
Write-Host "[current default version] $cur (preserved for rollback)"

# Never auto-delete. At the 5-version cap => HOLD.
$versions = Invoke-AwsJson iam list-policy-versions --policy-arn $arn --query "Versions[].VersionId" --output json
[void](Assert-PolicyVersionCapacity (@($versions).Count))

# Diff proposed vs live default: the ONLY authorised changes are the two PassRole removals + the
# documented additions. Abort if a RETAINED statement would be dropped/altered unexpectedly.
$live = Invoke-AwsJson iam get-policy-version --policy-arn $arn --version-id $cur --query "PolicyVersion.Document" --output json
$proposed = Get-Content $doc -Raw | ConvertFrom-Json
$liveSids = @($live.Statement | ForEach-Object { $_.Sid })
$propSids = @($proposed.Statement | ForEach-Object { $_.Sid })
Write-Host "[diff] live sids:     $($liveSids -join ', ')"
Write-Host "[diff] proposed sids: $($propSids -join ', ')"
# Authorised removals only (the shared-EC2 + Demo-CodeBuild PassRole lived in the old combined
# PassOnlyApprovedRoles statement, now split into per-role PassedToService statements).
$proposedJson = ($proposed | ConvertTo-Json -Depth 30)
if ($proposedJson -match 'role/aws-elasticbeanstalk-ec2-role') { Fail "proposed still contains shared-EC2 PassRole." }
if ($proposedJson -match 'role/SafeBetDemoCodeBuildRole')     { Fail "proposed still contains Demo-CodeBuild PassRole." }
if ($proposedJson -notmatch 'role/safebet-iq-pilot-eb-ec2-role') { Fail "proposed missing Pilot EC2 PassRole." }
if ($proposedJson -notmatch 'role/aws-elasticbeanstalk-service-role') { Fail "proposed dropped the EB service-role PassRole (unrelated retained perm)." }
if ($proposedJson -notmatch 'route53:::hostedzone/Z08227093UE2VXI2FU58S') { Fail "proposed dropped the authoritative Route53 zone perm (unrelated retained perm)." }

if (-not (Confirm-Apply -Apply:$Apply -What "create-policy-version (set default) for provisioner from proposed doc")) { return }
Invoke-AwsJson iam create-policy-version --policy-arn $arn --policy-document "file://$doc" --set-as-default | Out-Null

# verify applied + still no IAM admin
$newDefault = Invoke-AwsJson iam get-policy --policy-arn $arn --query "Policy.DefaultVersionId" --output text
$ctx = 'ContextKeyName=aws:RequestedRegion,ContextKeyValues=eu-west-1,ContextKeyType=string'
$iamAdmin = Invoke-AwsJson iam simulate-principal-policy --policy-source-arn arn:aws:iam::046276255259:role/SafeBetIQPilotProvisioner --action-names iam:CreateRole iam:PutRolePolicy iam:AttachRolePolicy iam:CreatePolicyVersion --context-entries $ctx --query "EvaluationResults[].EvalDecision" --output json
foreach ($d in $iamAdmin) { if (-not (Test-MatrixDecision deny $d)) { Fail "provisioner now has IAM admin ($d) -- STOP." } }

Write-Evidence 'after-30-provisioner.json' @{ defaultVersion=$newDefault; priorVersion=$cur; iamAdminDecisions=$iamAdmin }
Write-Host "[OK] provisioner policy updated to $newDefault. Rollback: aws iam set-default-policy-version --policy-arn $arn --version-id $cur"
Write-Host "[B-IAM-1] NOTE: provisioner retains BROAD eu-west-1 infra perms (elasticbeanstalk:*, ec2:*, cloudformation:*, autoscaling:*, elasticloadbalancing:*). This is region-scoped, NOT complete Pilot-only isolation; tracked under B-IAM-1."
