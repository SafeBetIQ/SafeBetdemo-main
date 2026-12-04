<#
M1B-P2B.4 -- Deterministic mocked unit tests for the Pilot execution-pack guards and verification
logic. NO live AWS calls, NO mutations: AWS is replaced by a mock $script:AwsInvoker that returns
canned @{Out;Code} responses. Run with Windows PowerShell or pwsh:
    powershell -ExecutionPolicy Bypass -File execPack.Tests.ps1
Exit code 0 = all passed; non-zero = failures. (node --test cannot run .ps1, so these are run
directly, not via `npm test`; app regression stays in tests/*.mjs.)
#>
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../lib/_guard.ps1"
. "$PSScriptRoot/../lib/_verify.ps1"

$script:pass = 0; $script:fail = 0
function Mock([scriptblock]$sb) { $script:AwsInvoker = $sb }
function Ok($name)   { $script:pass++; Write-Host "  ok   $name" }
function Bad($name,$why) { $script:fail++; Write-Host "  FAIL $name -- $why" }
function ShouldThrow($name,[scriptblock]$sb) {
  try { & $sb; Bad $name "expected throw, none" } catch { if ("$($_.Exception.Message)" -match 'FAIL-CLOSED|HOLD') { Ok $name } else { Bad $name "threw non-guard: $($_.Exception.Message)" } }
}
function ShouldNotThrow($name,[scriptblock]$sb) { try { & $sb; Ok $name } catch { Bad $name "unexpected throw: $($_.Exception.Message)" } }
function ShouldBe($name,$actual,$expected) { if ($actual -eq $expected) { Ok $name } else { Bad $name "got '$actual' expected '$expected'" } }

function IdentityMock([string]$arn,[string]$account='046276255259') {
  Mock { param($a) @{ Out = (@{ Account = $account; Arn = $arn } | ConvertTo-Json); Code = 0 } }.GetNewClosure()
}

Write-Host "== execPack mocked tests =="

# 1. Wrong AWS account
IdentityMock 'arn:aws:sts::046276255259:assumed-role/SafeBetIQPilotProvisioner/s' '999999999999'
ShouldThrow '1 wrong AWS account' { Get-CallerArn }

# 2. Wrong caller identity (role name mismatch)
IdentityMock 'arn:aws:sts::046276255259:assumed-role/SomeOtherRole/s'
ShouldThrow '2 wrong caller identity' { Assert-Identity provisioner }

# 3. Missing MFA-governed role session (bare IAM user, not assumed-role)
IdentityMock 'arn:aws:iam::046276255259:user/safebetiq-backup-user'
ShouldThrow '3 missing MFA role session (backup-user)' { Assert-Identity iam-admin }
# and a plain user that is not an assumed-role session
IdentityMock 'arn:aws:iam::046276255259:user/someone'
ShouldThrow '3b non-assumed-role identity' { Assert-Identity provisioner }
# correct provisioner session passes
IdentityMock 'arn:aws:sts::046276255259:assumed-role/SafeBetIQPilotProvisioner/sess'
ShouldNotThrow '3c correct provisioner session' { Assert-Identity provisioner }

# helper: a valid reviewed SHA + a baseline good project object
$GOOD_SHA = '1111111111111111111111111111111111111111'
function GoodProject([string]$appCommit) {
  [pscustomobject]@{
    name='safebet-iq-pilot-node20-build'
    serviceRole='arn:aws:iam::046276255259:role/safebet-iq-pilot-codebuild-role'
    source=[pscustomobject]@{ type='S3'; buildspec='deploy/buildspec-pilot.yml'; location="safebet-iq-pilot-build/pilot/source/$GOOD_SHA.zip" }
    artifacts=[pscustomobject]@{ type='S3'; location='safebet-iq-pilot-build' }
    environment=[pscustomobject]@{ image='aws/codebuild/standard:7.0'; computeType='BUILD_GENERAL1_SMALL'; environmentVariables=@([pscustomobject]@{ name='SAFEBET_APP_COMMIT'; value=$appCommit; type='PLAINTEXT' }) }
  }
}

# 4. Stale application authority (project SAFEBET_APP_COMMIT != ReviewedSha)
ShouldThrow '4 stale application authority' { Assert-PilotProjectConfig (GoodProject '2222222222222222222222222222222222222222') $GOOD_SHA }
ShouldNotThrow '4b matching app commit passes' { Assert-PilotProjectConfig (GoodProject $GOOD_SHA) $GOOD_SHA }

# 5. Wrong S3 version
ShouldThrow '5 wrong S3 version' { Assert-SourceVersion 'ver-APPROVED' 'ver-OTHER' }
ShouldThrow '5b empty approved version' { Assert-SourceVersion '' 'ver' }
ShouldNotThrow '5c correct version' { Assert-SourceVersion 'ver-APPROVED' 'ver-APPROVED' }

# 6. Archive hash mismatch
$H='a'*64
ShouldThrow '6 archive hash mismatch' { Assert-Sha256 'archive' ('b'*64) $H }
ShouldNotThrow '6b archive hash match' { Assert-Sha256 'archive' $H $H }

# 7. Wrong Supabase URL (override)
$baseOv = @{ SAFEBET_GIT_COMMIT=$GOOD_SHA; NEXT_PUBLIC_SUPABASE_URL='https://umejmtnzxbmezraercdj.supabase.co'; NEXT_PUBLIC_SUPABASE_ANON_KEY='pub'; SAFEBET_EB_VERSION='v1' }
$badUrl = @{} + $baseOv; $badUrl['NEXT_PUBLIC_SUPABASE_URL']='https://uexdjngogzunjxkpxwll.supabase.co'
ShouldThrow '7 wrong Supabase URL override' { Assert-StartBuildOverrides $badUrl }

# 8. Missing mandatory build inputs
$missing = @{ SAFEBET_GIT_COMMIT=$GOOD_SHA; NEXT_PUBLIC_SUPABASE_URL='https://umejmtnzxbmezraercdj.supabase.co' }
ShouldThrow '8 missing mandatory build inputs' { Assert-StartBuildOverrides $missing }
ShouldNotThrow '8b full approved overrides pass' { Assert-StartBuildOverrides $baseOv }

# 9. Unapproved build variable + forbidden secret var
$extra = @{} + $baseOv; $extra['SOMETHING_ELSE']='x'
ShouldThrow '9 unapproved build variable' { Assert-StartBuildOverrides $extra }
$secretOv = @{} + $baseOv; $secretOv['SUPABASE_SERVICE_ROLE_KEY']='x'
ShouldThrow '9b forbidden secret override' { Assert-StartBuildOverrides $secretOv }
$projSecret = GoodProject $GOOD_SHA
$projSecret.environment.environmentVariables += [pscustomobject]@{ name='DATABASE_URL'; value='x'; type='PLAINTEXT' }
ShouldThrow '9c forbidden plaintext secret in project' { Assert-PilotProjectConfig $projSecret $GOOD_SHA }
# never override SAFEBET_APP_COMMIT
$ovApp = @{} + $baseOv; $ovApp['SAFEBET_APP_COMMIT']=$GOOD_SHA
ShouldThrow '9d SAFEBET_APP_COMMIT override rejected' { Assert-StartBuildOverrides $ovApp }

# 10. Unexpected existing IAM role
$roleBadTag = @{ Tags=@(); attachedManaged=@(); inline=@('PilotRuntime') }
ShouldThrow '10 existing role missing ownership tag' { Assert-ExistingRoleMatches $roleBadTag @('PilotRuntime') @('AmazonS3FullAccess') }
$roleExtra = @{ Tags=@([pscustomobject]@{Key='project';Value='safebet-iq-pilot'}); attachedManaged=@(); inline=@('PilotRuntime','Unexpected') }
ShouldThrow '10b existing role unexpected inline' { Assert-ExistingRoleMatches $roleExtra @('PilotRuntime') @('AmazonS3FullAccess') }
$roleBadMgd = @{ Tags=@([pscustomobject]@{Key='project';Value='safebet-iq-pilot'}); attachedManaged=@('AmazonS3FullAccess'); inline=@('PilotRuntime') }
ShouldThrow '10c existing role forbidden managed' { Assert-ExistingRoleMatches $roleBadMgd @('PilotRuntime') @('AmazonS3FullAccess') }
$roleOk = @{ Tags=@([pscustomobject]@{Key='project';Value='safebet-iq-pilot'}); attachedManaged=@(); inline=@('PilotRuntime') }
ShouldNotThrow '10d matching existing role passes' { Assert-ExistingRoleMatches $roleOk @('PilotRuntime') @('AmazonS3FullAccess') }

# 11. AccessDenied vs resource-not-found
Mock { param($a) @{ Out='An error occurred (AccessDenied) when calling ...'; Code=254 } }
ShouldBe '11 AccessDenied classified denied' (Get-AwsEntityState @('iam','get-role','--role-name','x')) 'denied'
Mock { param($a) @{ Out='An error occurred (NoSuchEntity) ...'; Code=254 } }
ShouldBe '11b NoSuchEntity classified absent' (Get-AwsEntityState @('iam','get-role','--role-name','x')) 'absent'
Mock { param($a) @{ Out=''; Code=0 } }
ShouldBe '11c exit0 classified present' (Get-AwsEntityState @('iam','get-role','--role-name','x')) 'present'

# 12. IAM five-version limit
ShouldThrow '12 five-version limit = HOLD' { Assert-PolicyVersionCapacity 5 }
ShouldNotThrow '12b four versions ok' { [void](Assert-PolicyVersionCapacity 4) }

# 13. Incorrect permission-simulation result + missing != success
ShouldBe '13 allow vs allowed = pass'       (Test-MatrixDecision allow 'allowed')      $true
ShouldBe '13b allow vs implicitDeny = fail'  (Test-MatrixDecision allow 'implicitDeny') $false
ShouldBe '13c deny vs allowed = fail'        (Test-MatrixDecision deny 'allowed')       $false
ShouldBe '13d deny vs explicitDeny = pass'   (Test-MatrixDecision deny 'explicitDeny')  $true
ShouldBe '13e missing result != success (allow)' (Test-MatrixDecision allow '')         $false
ShouldBe '13f missing result != success (deny)'  (Test-MatrixDecision deny $null)       $false

# 14. Rollback missing / incomplete prior configuration
ShouldThrow '14 rollback null captured config' { Assert-CapturedProjectConfig $null }
$incomplete = [pscustomobject]@{ name='p'; source=@{} }  # missing artifacts/environment
ShouldThrow '14b rollback incomplete captured config' { Assert-CapturedProjectConfig $incomplete }
$complete = [pscustomobject]@{ name='p'; source=@{x=1}; artifacts=@{x=1}; environment=@{x=1} }
ShouldNotThrow '14c rollback complete captured config' { Assert-CapturedProjectConfig $complete }

# 15. (P2B.5) Phase-separated Pilot-secret expectation: bootstrap=DENY, runtime=ALLOW
ShouldBe '15 bootstrap pilot-secret expectation = deny' (Get-PilotSecretExpectation bootstrap) 'deny'
ShouldBe '15b runtime pilot-secret expectation = allow' (Get-PilotSecretExpectation runtime)   'allow'

# 16. (P2B.5) Stage-2 narrowing detection + stage-1 reapplication guard
$stage1Json = '{"Statement":[{"Sid":"EbPlatformBucketEnvResourcesStage1","Resource":"arn:aws:s3:::elasticbeanstalk-eu-west-1-046276255259/resources/environments/*"}]}'
$placeholderJson = '{"Statement":[{"Resource":"arn:aws:s3:::eb/resources/environments/__NONPILOT_ENV_ID_1__/*"}]}'
$stage2Json = '{"Statement":[{"Sid":"EbPlatformBucketPilotEnvExact","Resource":"arn:aws:s3:::elasticbeanstalk-eu-west-1-046276255259/resources/environments/e-ab12cd34ef/*"}]}'
ShouldBe '16 stage-1 broad => not narrowed'   (Test-RuntimeIsNarrowed $stage1Json)      $false
ShouldBe '16b placeholder => not narrowed'     (Test-RuntimeIsNarrowed $placeholderJson) $false
ShouldBe '16c empty => not narrowed'           (Test-RuntimeIsNarrowed '')               $false
ShouldBe '16d stage-2 env-scoped => narrowed'  (Test-RuntimeIsNarrowed $stage2Json)      $true
ShouldNotThrow '16e reapply allowed while stage-1' { Assert-Stage1NotNarrowed $stage1Json }
ShouldNotThrow '16f reapply allowed while placeholder' { Assert-Stage1NotNarrowed $placeholderJson }
ShouldThrow    '16g reapply REFUSED after stage-2 narrowing' { Assert-Stage1NotNarrowed $stage2Json }

# 17. (P2C.2A) AWS CLI argument integrity -- comma-bearing shorthand must reach the invoker as ONE token.
ShouldBe '17 secret-filter builder is one comma-joined string' (Get-PilotSecretNameFilter) 'Key=name,Values=safebet-iq/pilot/supabase-service-role-key'
ShouldBe '17b ownership-tag builder is one comma-joined string' (Get-PilotOwnershipTag) 'Key=project,Value=safebet-iq-pilot'
ShouldBe '17c pab builder is one comma-joined string' (Get-PilotPabConfig) 'BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true'

$script:captured = $null
Mock { param($a) $script:captured = @($a); @{ Out='0'; Code=0 } }

# fixed --filters call (as 00/10 now invoke it): value is exactly one element; next token is the following flag
[void](Invoke-AwsJson secretsmanager list-secrets --region eu-west-1 --filters (Get-PilotSecretNameFilter) --query 'length(SecretList)' --output text)
$fi = [array]::IndexOf($script:captured,'--filters')
ShouldBe '17d --filters value is a single token' $script:captured[$fi+1] 'Key=name,Values=safebet-iq/pilot/supabase-service-role-key'
ShouldBe '17e no split Values= token present' (@($script:captured | Where-Object { $_ -like 'Values=*' }).Count) 0
ShouldBe '17f --filters occupies exactly one slot (next token is --query, not a split remainder)' $script:captured[$fi+2] '--query'

# fixed --tags call (as 20 now invokes it)
[void](Invoke-AwsJson iam create-role --role-name x --tags (Get-PilotOwnershipTag) --max-session-duration 3600)
$ti = [array]::IndexOf($script:captured,'--tags')
ShouldBe '17g --tags value is a single token' $script:captured[$ti+1] 'Key=project,Value=safebet-iq-pilot'
ShouldBe '17h --tags occupies exactly one slot (next token is --max-session-duration)' $script:captured[$ti+2] '--max-session-duration'

# fixed --public-access-block-configuration call (as 40 now invokes it)
[void](Invoke-AwsJson s3api put-public-access-block --bucket b --public-access-block-configuration (Get-PilotPabConfig))
$pi = [array]::IndexOf($script:captured,'--public-access-block-configuration')
ShouldBe '17i --pab value is a single token' $script:captured[$pi+1] 'BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true'
ShouldBe '17j --pab is the final token (no split remainder)' $script:captured.Count ($pi+2)

# 18. (P2C.3) bucket-location split -- GetBucketLocation must NOT carry an s3:prefix condition;
#     ListBucket must remain prefix-scoped; stage-1 matches the approved attached shape; stage-2 keeps both.
$polDir  = "$PSScriptRoot/../../policies"
$stage1  = Get-Content "$polDir/pilot-ec2-runtime.json" -Raw | ConvertFrom-Json
$loc1    = @($stage1.Statement | Where-Object { $_.Sid -eq 'EbPlatformBucketLocation' })[0]
$lst1    = @($stage1.Statement | Where-Object { $_.Sid -eq 'EbPlatformBucketListScoped' })[0]
$deny1   = @($stage1.Statement | Where-Object { $_.Sid -eq 'DenyNonPilotEbEnvResources' })[0]
ShouldBe '18 stage1 GetBucketLocation statement present' ([bool]$loc1) $true
ShouldBe '18a stage1 GetBucketLocation action is GetBucketLocation' ((@($loc1.Action)) -join ',') 's3:GetBucketLocation'
ShouldBe '18b stage1 GetBucketLocation has NO condition' ($loc1.PSObject.Properties.Name -contains 'Condition') $false
ShouldBe '18c stage1 GetBucketLocation scoped to the EB bucket' $loc1.Resource 'arn:aws:s3:::elasticbeanstalk-eu-west-1-046276255259'
ShouldBe '18d stage1 ListBucket action is ListBucket only' ((@($lst1.Action)) -join ',') 's3:ListBucket'
ShouldBe '18e stage1 ListBucket remains prefix-scoped' ([bool]($lst1.Condition.StringLike.'s3:prefix')) $true
# reusable template must NOT hardcode current non-Pilot env ids
ShouldBe '18f stage1 template keeps non-Pilot placeholders (not hardcoded ids)' ([bool]((@($deny1.Resource) -join ',') -match '__NONPILOT_ENV_ID_')) $true
# stage-1 Sid set equals the approved attached PilotRuntime.json (8 statements incl. split)
$attachedSids = @('EbEnhancedHealthReportingPilotEnvOnly','EbHealthDescribeReadOnly','CloudWatchLogsOwnGroupOnly','EbPlatformBucketEnvResourcesStage1','DenyNonPilotEbEnvResources','EbPlatformBucketListScoped','EbPlatformBucketLocation','PilotBuildArtifactReadOnly') | Sort-Object
$stage1Sids = @($stage1.Statement | ForEach-Object { $_.Sid }) | Sort-Object
ShouldBe '18g stage1 Sid set matches approved attached JSON' (($stage1Sids) -join ',') (($attachedSids) -join ',')

$stage2 = Get-Content "$polDir/pilot-ec2-runtime-stage2.template.json" -Raw | ConvertFrom-Json
$loc2   = @($stage2.Statement | Where-Object { $_.Sid -eq 'EbPlatformBucketLocation' })[0]
$lst2   = @($stage2.Statement | Where-Object { $_.Sid -eq 'EbPlatformBucketListPilotEnvExact' })[0]
ShouldBe '18h stage2 retains GetBucketLocation' ([bool]$loc2) $true
ShouldBe '18i stage2 GetBucketLocation has NO condition' ($loc2.PSObject.Properties.Name -contains 'Condition') $false
ShouldBe '18j stage2 ListBucket prefix-scoped to the exact env placeholder' ([bool](@($lst2.Condition.StringLike.'s3:prefix') -match '__ENVIRONMENT_ID__')) $true

# 19. (P2C.3A) dedicated-bucket policy STATIC structure matrix. These are static policy-document tests
#     (NOT IAM simulation and NOT live S3 enforcement -- no bucket exists yet). They assert the policy
#     grants/denies are expressed with valid, resource-ARN/principal-ARN mechanisms and reference no
#     nonexistent identity.
$bp = Get-Content "$PSScriptRoot/../../policies/pilot-build-bucket-policy.json" -Raw | ConvertFrom-Json
function BStmt($sid){ @($bp.Statement | Where-Object { $_.Sid -eq $sid })[0] }
function BActs($s){ @($s.Action) }
function BNotEq($s){ if (($s.PSObject.Properties.Name -contains 'Condition') -and ($s.Condition.PSObject.Properties.Name -contains 'StringNotEquals')) { @($s.Condition.StringNotEquals.'aws:PrincipalArn') } else { @() } }
$PROV='arn:aws:iam::046276255259:role/SafeBetIQPilotProvisioner'; $CB='arn:aws:iam::046276255259:role/safebet-iq-pilot-codebuild-role'; $EC2='arn:aws:iam::046276255259:role/safebet-iq-pilot-eb-ec2-role'; $ROOT='arn:aws:iam::046276255259:root'; $SHARED='arn:aws:iam::046276255259:role/aws-elasticbeanstalk-ec2-role'

# no dependence on the nonexistent IAM identity anywhere in the policy
ShouldBe '19 no SafeBetIQPilotIamAdmin reference' ([bool]((Get-Content "$PSScriptRoot/../../policies/pilot-build-bucket-policy.json" -Raw) -match 'SafeBetIQPilotIamAdmin')) $false
# insecure transport denied
$it=BStmt 'DenyInsecureTransport'; ShouldBe '19a insecure transport denied' ("$($it.Effect)|$($it.Condition.Bool.'aws:SecureTransport')") 'Deny|false'
# shared Prod/Demo role fully denied
$sh=BStmt 'DenySharedProdDemoEc2Role'; ShouldBe '19b shared role denied (all s3)' ("$($sh.Effect)|$(@($sh.Condition.StringEquals.'aws:PrincipalArn'))") "Deny|$SHARED"
# unauthorized principal denial for object writes (only provisioner + codebuild excepted; NO IamAdmin)
$uw=BStmt 'DenyUnapprovedObjectWrites'; ShouldBe '19c unapproved writes denied (PutObject)' ("$($uw.Effect)|$((BActs $uw) -join ',')") 'Deny|s3:PutObject'
ShouldBe '19d unapproved-write exception set is exactly provisioner+codebuild' (((BNotEq $uw) | Sort-Object) -join ';') ((@($PROV,$CB) | Sort-Object) -join ';')
# source writes restricted to provisioner only (=> CodeBuild source write denial)
$rs=BStmt 'RestrictSourceObjectWritesToProvisionerOnly'; ShouldBe '19e source-write exception is provisioner only (CodeBuild source write denied)' ((BNotEq $rs) -join ';') $PROV
# build-artifact writes restricted to CodeBuild only (=> provisioner cannot overwrite build output: provenance)
$rb=BStmt 'RestrictBuildArtifactWritesToCodeBuildOnly'; ShouldBe '19f build-write exception is codebuild only (provisioner build overwrite denied)' ((BNotEq $rb) -join ';') $CB
# approved provisioner source upload allowed
$ap=BStmt 'AllowPilotProvisionerManageSource'; ShouldBe '19g provisioner source upload allowed' ("$($ap.Effect)|$([bool]((BActs $ap) -contains 's3:PutObject'))|$([bool](@($ap.Resource) -like '*/pilot/source/*'))") 'Allow|True|True'
# approved codebuild artifact upload allowed
$ab=BStmt 'AllowPilotCodeBuildWriteBuildOutput'; ShouldBe '19h codebuild artifact upload allowed' ("$($ab.Effect)|$([bool]((BActs $ab) -contains 's3:PutObject'))|$($ab.Resource)") 'Allow|True|arn:aws:s3:::safebet-iq-pilot-build/pilot/build/*'
# pilot EC2 artifact read allowed, and NO write granted to EC2
$ae=BStmt 'AllowPilotEc2ArtifactReadOnlyVersions'; ShouldBe '19i EC2 artifact read allowed' ([bool]((BActs $ae) -contains 's3:GetObject')) $true
ShouldBe '19j EC2 has no PutObject in its allow' ([bool]((BActs $ae) -contains 's3:PutObject')) $false
# unauthorized version deletion denied except root (governed recovery), nobody else
$dd=BStmt 'DenyObjectAndVersionDeletionExceptRootRecovery'; ShouldBe '19k version deletion denied except root' ("$($dd.Effect)|$([bool]((BActs $dd) -contains 's3:DeleteObjectVersion'))|$((BNotEq $dd) -join ';')") "Deny|True|$ROOT"
# bucket config/policy changes denied except provisioner (operational) + root (emergency)
$dc=BStmt 'DenyBucketConfigChangesExceptProvisionerAndRootRecovery'; ShouldBe '19l config/policy change exception is provisioner+root' (((BNotEq $dc) | Sort-Object) -join ';') ((@($PROV,$ROOT) | Sort-Object) -join ';')
ShouldBe '19m PutBucketPolicy is governed by the config-change deny' ([bool]((BActs $dc) -contains 's3:PutBucketPolicy')) $true
# governed recovery uses an EXISTING identity (root), not a nonexistent role (in both recovery-gated denies)
ShouldBe '19n root is the version-deletion recovery identity' ([bool]((BNotEq $dd) -contains $ROOT)) $true
ShouldBe '19n2 root is a config-change recovery identity' ([bool]((BNotEq $dc) -contains $ROOT)) $true
# no Allow grants PutObject on an object ARN outside the two approved prefixes
$allowPut = @($bp.Statement | Where-Object { $_.Effect -eq 'Allow' -and ((BActs $_) -contains 's3:PutObject') })
$putObjArns = @($allowPut | ForEach-Object { @($_.Resource) } | Where-Object { $_ -like '*/*' })
$badPut = @($putObjArns | Where-Object { ($_ -notlike '*/pilot/source/*') -and ($_ -notlike '*/pilot/build/*') })
ShouldBe '19o no Allow PutObject outside approved prefixes' ($badPut.Count) 0
# provisioner identity policy must NOT grant object PutObject outside the source prefix (provenance)
$pp = Get-Content "$PSScriptRoot/../../policies/provisioner-policy-proposed.json" -Raw | ConvertFrom-Json
$provPut = @($pp.Statement | Where-Object { $_.Effect -eq 'Allow' -and ((@($_.Action)) -contains 's3:PutObject') })
$provPutArns = @($provPut | ForEach-Object { @($_.Resource) })
$provBad = @($provPutArns | Where-Object { ($_ -like '*safebet-iq-pilot-build*') -and ($_ -notlike '*/pilot/source/*') })
ShouldBe '19p provisioner PutObject on pilot bucket is source-prefix scoped only' ($provBad.Count) 0

Write-Host "`n== results: pass=$($script:pass) fail=$($script:fail) =="
if ($script:fail -gt 0) { exit 1 }
exit 0
