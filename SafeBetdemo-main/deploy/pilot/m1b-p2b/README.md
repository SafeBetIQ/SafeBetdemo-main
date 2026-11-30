# M1B-P2B.3 — Governed Pilot IAM Isolation Execution Pack (PREPARED — DO NOT EXECUTE)

Reviewed, idempotent remediation for the cross-environment IAM findings (M1B-P2B.1) plus the
PR #149 review corrections (M1B-P2B.3). **Nothing here runs automatically.** Every mutating step is
owner-operated under an MFA session, defaults to a **read-only plan**, and requires an explicit
`-Apply` + typed confirmation. Never print credentials, session tokens, MFA codes, or secret values.
No `GetSecretValue`. No secret creation until the shared-role rollback (`10-*`) is complete.

Account `046276255259` · region `eu-west-1`. **No AWS resource was created or modified to author
this pack** — only read-only `iam get-policy*/get-role*/list-*`, `codebuild batch-get-projects`,
`secretsmanager list-secrets` (metadata), `s3api head-bucket`, and `iam simulate-principal-policy`.

## What is CODE vs DOCUMENTATION
- **Implemented automation** (`scripts/`, fail-closed PowerShell): `00-preflight.ps1`,
  `10-rollback-shared-secret.ps1`, `20-create-pilot-ec2-identity.ps1`,
  `30-provisioner-policy-update.ps1`, `40-create-bucket-and-repoint.ps1`,
  `50-verify-and-evidence.ps1`, `stage2-ec2-env-scope.ps1`, `launch/start-governed-build.ps1`,
  `rollback/rollback-pilot.ps1`, shared `lib/_guard.ps1`.
- **Policy documents** (`policies/`): applied verbatim by the scripts via `file://`.
- **Documentation**: this README, `MATRIX.md`, `rollback/EXCEPTIONAL-restore-shared-secret.md`.
- **Resolved only at provisioning time** (clearly flagged, not “ready” today): the reviewed
  application SHA (merged feat HEAD), the Pilot **environment id** (stage-2 S3 scoping), the dedicated
  **IAM-admin** principal (to be created by the owner), and the created-role **S3 object version id**.

## Identity model (two separated duties — 3A)
- **Provisioning** (EB / CodeBuild / ACM / Route53 / S3 / secrets) → MFA session into
  `SafeBetIQPilotProvisioner` (trust requires `aws:MultiFactorAuthPresent=true`; MaxSession 3600).
- **IAM administration** (create roles / instance-profiles, put/attach policies, create policy
  versions) → a **separate, owner-operated, MFA-authenticated IAM administrator**
  (`SafeBetIQPilotIamAdmin`, to be created by the owner). **Observed this review:** the provisioner
  has **implicitDeny** on `iam:CreateRole/CreateInstanceProfile/PutRolePolicy/AttachRolePolicy/CreatePolicyVersion`
  (no self-elevation). **Do not** fall back to the long-lived `safebetiq-backup-user` admin keys —
  every script calls `Assert-Identity` / `Assert-NotBackupUser` and refuses it.

### Establish an MFA session (owner shell; values typed only here)
```powershell
$MFA = "arn:aws:iam::046276255259:mfa/<serial>"
$c = aws sts assume-role --role-arn arn:aws:iam::046276255259:role/<SafeBetIQPilotProvisioner|SafeBetIQPilotIamAdmin> `
      --role-session-name p2b3 --serial-number $MFA --token-code <TOTP> --duration-seconds 3600 | ConvertFrom-Json
$env:AWS_ACCESS_KEY_ID=$c.Credentials.AccessKeyId; $env:AWS_SECRET_ACCESS_KEY=$c.Credentials.SecretAccessKey; $env:AWS_SESSION_TOKEN=$c.Credentials.SessionToken
aws sts get-caller-identity   # confirm the expected assumed-role
# ...run the step... then always clear:
# Remove-Item Env:AWS_ACCESS_KEY_ID,Env:AWS_SECRET_ACCESS_KEY,Env:AWS_SESSION_TOKEN
```

## Ordered runbook (each script: run once with no flag = PLAN, then `-Apply`)
0. `scripts/00-preflight.ps1` — read-only plan + fail-closed preconditions (pilot env/secret absent,
   prod secret scope intact, provisioner has no IAM admin).
1. `scripts/10-rollback-shared-secret.ps1` *(IAM admin)* — **remove** `SafeBetPilotSecretRead` from the
   shared `aws-elasticbeanstalk-ec2-role`. **Observed:** that role + region context can currently
   `GetSecretValue` the Pilot secret — this closes it. **2F:** this is **not** restored on rollback.
2. `scripts/20-create-pilot-ec2-identity.ps1` *(IAM admin)* — create `safebet-iq-pilot-eb-ec2-role` +
   `…-profile` using the **customer-managed** `policies/pilot-ec2-runtime.json` (least-privilege) +
   `pilot-ec2-secret-read.json`. **`AWSElasticBeanstalkWebTier` is NOT attached** (it would re-grant
   Bedrock / Marketplace / all-EB-buckets / all-EB-logs). `-WithBoundary` additionally attaches the
   `pilot-ec2-boundary.json` permissions boundary (alternative control). **No** `AmazonS3FullAccess`,
   **no** Prod/Demo/Guardian secret, **no** IAM admin.
3. `scripts/30-provisioner-policy-update.ps1` *(IAM admin)* — new default version of the provisioner
   policy from `policies/provisioner-policy-proposed.json` (prior version preserved): PassRole split
   per-role with `iam:PassedToService`; **removed** shared-EC2 + Demo-CodeBuild PassRole; **added**
   Pilot EC2 PassRole; CodeBuild scoped to the exact project ARN; `GetSecretValue` removed; still no
   IAM admin.
4. `scripts/40-create-bucket-and-repoint.ps1` *(provisioner)* — create the dedicated
   `safebet-iq-pilot-build` bucket with **BucketOwnerEnforced**, default **SSE**, **versioning**, full
   **public-access block**, and `policies/pilot-build-bucket-policy.json`; re-upload the governed
   source from the reviewed SHA; re-point the CodeBuild project source+artifacts to it.
5. **Owner, AWS Console only** — enter the Pilot secret (`safebet-iq/pilot/supabase-service-role-key`).
   Never via CLI / shell / GitHub / CodeBuild / plain EB env. EB later references it via
   `aws:elasticbeanstalk:application:environmentsecrets` → `SUPABASE_SERVICE_ROLE_KEY` = secret ARN,
   read by `safebet-iq-pilot-eb-ec2-role`.
6. `scripts/launch/start-governed-build.ps1 -ReviewedSha <sha> -ExpectedArchiveSha256 <sha256>`
   *(provisioner)* — governed build (13 verifications; version-pinned; never overrides
   `SAFEBET_APP_COMMIT`). See **CodeBuild authority** below.
7. **After the EB environment exists:** `scripts/stage2-ec2-env-scope.ps1` *(IAM admin)* — narrow the
   EC2 role S3 from `resources/environments/*` to `resources/environments/<env-id>/*`.
8. `scripts/50-verify-and-evidence.ps1` — permission matrix + redacted evidence (identity-policy
   rows; prints the real-call check for the bucket-policy rows).

## Effective EB permissions (2A)
Attaching `AWSElasticBeanstalkWebTier` (v9) and adding scoped inline Allows does **not** restrict the
managed policy's broad grants. This pack instead gives the Pilot instance role a **customer-managed
least-privilege** policy (`pilot-ec2-runtime.json`) encoding only: EB enhanced-health reporting
(scoped to the Pilot env ARN), CloudWatch Logs (scoped to `/aws/elasticbeanstalk/safebet-iq-pilot/*`),
EB-platform S3 on the single `elasticbeanstalk-eu-west-1-046276255259` bucket under
`resources/environments/*`, and read-only Pilot build artefact — **no** Bedrock, Marketplace, X-Ray,
all-EB-buckets, or all-EB-logs. The broad `resources/environments/*` is **two-stage**:
`pilot-ec2-runtime-stage2.template.json` + `stage2-ec2-env-scope.ps1` narrow it to the exact
environment id after provisioning. An equivalent **permissions boundary** (`pilot-ec2-boundary.json`)
is provided as an alternative/defence-in-depth.

## Dedicated bucket policy (2B)
`policies/pilot-build-bucket-policy.json` — because the shared role has `AmazonS3FullAccess`, bucket
creation/versioning alone do not isolate it. The policy **explicitly denies** the shared Prod/Demo EC2
role, denies insecure transport, denies object/version deletion + versioning-suspend + policy/PAB/
encryption changes (except a governed IAM-admin/provisioner recovery path), restricts source writes to
the provisioner/CodeBuild under `pilot/source/*`, grants CodeBuild build-output R/W under
`pilot/build/*`, grants the Pilot EC2 role read-only artefact access, and uses `aws:PrincipalArn`
conditions valid for assumed-role sessions. Paired with BucketOwnerEnforced + SSE + versioning + PAB
set by `40-*`.

## CodeBuild authority (2C) — and the honest bypass surface
`launch/start-governed-build.ps1` verifies account, region, caller == provisioner, reviewed SHA,
exact project, exact source bucket+key, exact **S3 object version id** (version-specific read), actual
archive **SHA-256**, archive **contents vs the reviewed source tree** (`git archive <sha>:SafeBetdemo-main`
— not `version.json`/user metadata), approved buildspec (exact-URL + commit-equality guards present),
correct service role, exact Pilot Supabase URL, **no secret build variables**, and no unapproved
overrides; the normal invocation **never overrides `SAFEBET_APP_COMMIT`**.
**Bypass surface (documented, not hidden):** any principal with `codebuild:StartBuild` /
`codebuild:UpdateProject` on the project can skip this script. **Observed:** the provisioner
(region context) is **allowed** both; the Pilot CodeBuild service role is **denied** both. The
enforceable restriction is identity-based — the proposed provisioner policy scopes CodeBuild to the
**exact project ARN** and no other non-admin principal holds those actions — plus the in-build
buildspec guards, versioned source pinning, and a post-build `version.json.gitCommit == <sha>` check.
A local PowerShell script alone is **not** claimed to be a security boundary.

## Provisioner policy delta (2D)
Full proposed document in `policies/provisioner-policy-proposed.json` (not a fragment). Applied as a
new version with the prior preserved. See the file header for the complete change list.

## Permission matrix + limitations (2E)
`MATRIX.md` — expected allow/deny for all five principals, the observed simulation evidence from this
review, and the explicit limitations (`simulate-principal-policy` does not evaluate bucket policies /
SCPs; region conditions need context; two principals do not exist yet).

## Rollback (2F)
`scripts/rollback/rollback-pilot.ps1` rolls back only Pilot-created resources in reverse. **It never
restores Pilot secret access to the shared role** — a failed Pilot deployment leaves the shared role
**without** Pilot secret access and Production/Demo functioning (its prod policy and managed policies
are untouched). Any exceptional restoration is a separate explicit owner decision —
`rollback/EXCEPTIONAL-restore-shared-secret.md`.

## Completion gate
Only when 0–4 are applied, the secret is entered (Console), the governed build + EB env succeed, and
`50-verify-and-evidence.ps1` passes (plus the bucket-policy real-call check) is Pilot isolated. DNS
ALIAS and any deployment remain separately owner-authorised.
