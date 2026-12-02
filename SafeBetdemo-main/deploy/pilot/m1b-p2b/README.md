# M1B-P2B.4 — Governed Pilot IAM Isolation Execution Pack (PREPARED — DO NOT EXECUTE)

Reviewed, idempotent remediation for the cross-environment IAM findings (M1B-P2B.1) plus the PR #149
review corrections (M1B-P2B.2/.3/.4). **Nothing here runs automatically.** Every mutating step is
owner-operated under an MFA session, defaults to a **read-only plan**, and requires an explicit
`-Apply` + typed confirmation. Never print credentials, session tokens, MFA codes, or secret values.
No `GetSecretValue`. Runtime secret injection stays disabled until the EC2 runtime policy is narrowed
and verified (see the bootstrap sequence).

Account `046276255259` · region `eu-west-1`. **No AWS resource was created or modified to author this
pack** — only read-only `iam get-*/list-*/simulate-principal-policy`, `codebuild batch-get-projects`,
`secretsmanager list-secrets` (metadata), and `s3api head-bucket`.

## CODE vs DOCUMENTATION
- **Implemented automation** (`scripts/`, fail-closed PowerShell; `Fail` throws so a `-File` run exits
  non-zero): `00-preflight.ps1`, `10-rollback-shared-secret.ps1`, `20-create-pilot-ec2-identity.ps1`,
  `30-provisioner-policy-update.ps1`, `40-create-bucket-and-repoint.ps1`, `50-verify-and-evidence.ps1`,
  `stage2-ec2-env-scope.ps1`, `launch/start-governed-build.ps1`, `rollback/rollback-provisioner.ps1`,
  `rollback/rollback-iam-admin.ps1`, shared `lib/_guard.ps1` + `lib/_verify.ps1`.
- **Mocked tests**: `scripts/tests/execPack.Tests.ps1` (deterministic, no live AWS).
- **Policy documents** (`policies/`): valid IAM/S3 JSON applied verbatim via `file://`.
- **Documentation**: this README, `policies/README.md`, `MATRIX.md`,
  `rollback/EXCEPTIONAL-restore-shared-secret.md`.
- **Resolved only at provisioning time** (flagged, not "ready" today): the reviewed application SHA
  (merged feat HEAD), the Pilot **environment id** (stage-2 scoping), the dedicated **IAM-admin**
  principal (`SafeBetIQPilotIamAdmin`, owner-created), the non-Pilot EB **env ids** (stage-1 Deny),
  and the governed source **S3 object version id** + **SHA-256**.

## Identity model (two separated duties — 3A)
- **Provisioning** (EB / CodeBuild / ACM / Route53 / S3) → MFA session into `SafeBetIQPilotProvisioner`.
- **IAM administration** → a **separate owner-operated MFA IAM admin** (`SafeBetIQPilotIamAdmin`).
  Observed: the provisioner has **implicitDeny** on `iam:CreateRole/CreateInstanceProfile/PutRolePolicy/
  AttachRolePolicy/CreatePolicyVersion` (no self-elevation). Every script calls `Assert-Identity` and
  **refuses the long-lived `safebetiq-backup-user`**. Rollback is split into provisioner and IAM-admin
  stages precisely because they need different sessions.

```powershell
$MFA = "arn:aws:iam::046276255259:mfa/<serial>"
$c = aws sts assume-role --role-arn arn:aws:iam::046276255259:role/<SafeBetIQPilotProvisioner|SafeBetIQPilotIamAdmin> `
      --role-session-name p2b4 --serial-number $MFA --token-code <TOTP> --duration-seconds 3600 | ConvertFrom-Json
$env:AWS_ACCESS_KEY_ID=$c.Credentials.AccessKeyId; $env:AWS_SECRET_ACCESS_KEY=$c.Credentials.SecretAccessKey; $env:AWS_SESSION_TOKEN=$c.Credentials.SessionToken
aws sts get-caller-identity   # confirm the expected assumed-role
# ...run the step... then: Remove-Item Env:AWS_ACCESS_KEY_ID,Env:AWS_SECRET_ACCESS_KEY,Env:AWS_SESSION_TOKEN
```

## Minimum-safe bootstrap sequence (each script: no flag = PLAN, then `-Apply`)
0. `00-preflight.ps1` — read-only plan + preconditions.
1. `10-rollback-shared-secret.ps1` *(iam-admin)* — remove `SafeBetPilotSecretRead` from the shared
   `aws-elasticbeanstalk-ec2-role`. **Not restored on rollback (2F).**
2. `20-create-pilot-ec2-identity.ps1` *(iam-admin)* — create the dedicated role + instance profile with
   the customer-managed **stage-1** `PilotRuntime` (AWSElasticBeanstalkWebTier **not** attached; the
   EB-platform S3 Allow is overridden by an explicit **Deny of every existing non-Pilot EB env prefix**,
   resolved live). **`PilotSecretRead` is intentionally NOT attached yet** — runtime secret injection is
   disabled. Optional `-WithBoundary`.
3. `30-provisioner-policy-update.ps1` *(iam-admin)* — new provisioner policy version (prior preserved;
   **never auto-deletes**; HOLD at the 5-version cap). Removes shared-EC2 + Demo-CodeBuild PassRole;
   adds Pilot EC2 PassRole with `iam:PassedToService`; scopes CodeBuild to the exact project ARN.
4. `40-create-bucket-and-repoint.ps1` *(provisioner)* — create `safebet-iq-pilot-build`
   (BucketOwnerEnforced, SSE, versioning, full PAB, bucket policy); **capture the complete pre-update
   CodeBuild config** (`evidence/pre-40-codebuild-project.json`); upload the governed source (version id
   captured directly from PutObject; uploaded bytes re-verified against the local SHA-256 with
   `--expected-bucket-owner`); re-point source + artifacts **and set project-level
   `SAFEBET_APP_COMMIT == ReviewedSha`, preserving the runtime image/compute**; re-read + verify.
5. **Create the Pilot EB environment with the application + secret reference DISABLED** (instance
   profile attached). This lets EB assign the environment id without the instance serving the app or
   reading a secret.
6. `stage2-ec2-env-scope.ps1` *(iam-admin)* — replace `PilotRuntime` with the **complete** env-scoped
   stage-2 policy (`resources/environments/<env-id>/*`) and **verify all required statements are
   preserved** + no broad wildcard/placeholder remains.
7. `50-verify-and-evidence.ps1` — run the full permission matrix (below). Confirm the bucket-policy
   real-call checks it prints.
8. `20-create-pilot-ec2-identity.ps1 -EnableSecretRead` *(iam-admin)* — only now attach `PilotSecretRead`
   (it refuses while `PilotRuntime` is still stage-1). Then **owner enters the Pilot secret in the AWS
   Console** and enables the EB `environmentsecrets` reference + the application.
9. `launch/start-governed-build.ps1` *(provisioner)* — governed build (see below).

## Governed build invocation (2C) — honest bypass surface
`launch/start-governed-build.ps1` requires explicit `-ReviewedSha -ExpectedArchiveSha256
-ExpectedSourceVersionId -PilotAnonKey -DeploymentVersion`. Project, source bucket, region, service
role and the Pilot Supabase URL are **fixed constants** — a caller cannot substitute them. It verifies
project-level `SAFEBET_APP_COMMIT == ReviewedSha`, source type/location/buildspec/service-role/runtime
image/artifacts, downloads the **explicitly approved** S3 object version (never "latest"), checks the
archive SHA-256 and reviewed git-tree contents, and passes **only** these StartBuild overrides —
`SAFEBET_GIT_COMMIT`, `NEXT_PUBLIC_SUPABASE_URL` (fixed), `NEXT_PUBLIC_SUPABASE_ANON_KEY` (public; never
printed), `SAFEBET_EB_VERSION`. It **never overrides `SAFEBET_APP_COMMIT`** and rejects any runtime
secret input (`SUPABASE_SERVICE_ROLE_KEY`/`DATABASE_URL`/`PILOT_DB_URL`/…) regardless of variable type;
error output is scrubbed of the anon key.
**Bypass:** the **MFA provisioner remains a trusted deployment principal** that holds
`codebuild:StartBuild`/`UpdateProject` on the project and can bypass this launcher via the AWS API.
An **unrestricted administrator can always bypass it** — this pack does **not** claim otherwise. The
enforceable controls are identity scoping (provisioner-only, exact project ARN), the in-build buildspec
guards, versioned source pinning, and the post-build `version.json.gitCommit` check.

## S3 isolation (2B/3) · EB runtime (2A/4) · provisioner (2D/7)
- **Bucket policy** `policies/pilot-build-bucket-policy.json`: explicit Deny to the shared role; Deny
  insecure transport; **source writes restricted to the provisioner/IAM-admin**, **build-artifact
  writes restricted to the CodeBuild role (+ recovery)**; writes outside `pilot/source|build/*` denied;
  deletes/versioning/policy changes denied except the governed recovery principals; version-specific
  reads preserved. `--expected-bucket-owner` is used on the S3 API calls in `40-*`, with ownership +
  region verified before touching an existing bucket.
- **EB runtime** `policies/pilot-ec2-runtime.json`: least-privilege replacement for
  `AWSElasticBeanstalkWebTier` (no Bedrock/Marketplace/all-EB-buckets/all-EB-logs). Stage-1 explicitly
  **denies non-Pilot EB env prefixes**; stage-2 narrows to the exact env id; secret-read gated until
  after narrowing + verification.
- **Provisioner** `policies/provisioner-policy-proposed.json`: per-role PassRole + `PassedToService`;
  shared-EC2 + Demo-CodeBuild PassRole removed; CodeBuild scoped to the exact project; no IAM admin.
  **B-IAM-1:** the provisioner retains broad **eu-west-1-scoped** infra perms (`elasticbeanstalk:*`,
  `ec2:*`, `cloudformation:*`, `autoscaling:*`, `elasticloadbalancing:*`) — region-scoped, **not**
  complete Pilot-only isolation; `30-*` reports this and does not claim otherwise.

## Permission matrix (2E/5)
`MATRIX.md` + `50-verify-and-evidence.ps1`: ALLOW requires `EvalDecision == allowed`; a missing result
is a FAILURE. Shared role → Pilot secret DENY; shared role → **Production secret preserved ALLOW**
(af-south-1 context, B-IAM-1); Pilot role → Prod/Demo/Guardian secrets DENY + unrelated S3 DENY;
CodeBuild role → runtime secret + StartBuild DENY; provisioner → secret DENY, exact project ops ALLOW,
**unrelated project mutation DENY**, IAM admin DENY. `simulate-principal-policy` does not evaluate
bucket policies/SCPs — those are confirmed by the printed real S3 calls.

## Rollback (2F/8) — two sessions
- `rollback/rollback-provisioner.ps1 -PreUpdateConfigPath evidence/pre-40-codebuild-project.json`
  *(provisioner)* — restores the CodeBuild project to the **exact captured** source/artifacts/environment
  (no `PRIOR.zip` placeholder). Retains the versioned bucket + object versions as evidence.
- `rollback/rollback-iam-admin.ps1 [-PriorProvisionerVersion vN] [-DeleteIdentity]` *(iam-admin)* —
  restores the prior provisioner policy version (no version deletion) and, only with `-DeleteIdentity`
  and after verifying ownership + **no running Pilot workload**, deletes the dedicated EC2 identity.
- **Invariant:** rollback **never** restores Pilot secret access to the shared role
  (`rollback/EXCEPTIONAL-restore-shared-secret.md`).

## Testing (9)
`scripts/tests/execPack.Tests.ps1` — 37 deterministic assertions over the 14 required scenarios
(wrong account/identity, missing MFA session, stale app authority, wrong S3 version, archive hash
mismatch, wrong Supabase URL, missing/unapproved build inputs, unexpected existing role, AccessDenied vs
not-found, 5-version limit, bad simulation result, rollback missing config), using a mocked AWS invoker.
Run: `powershell -ExecutionPolicy Bypass -File scripts/tests/execPack.Tests.ps1`. (The node `npm test`
runner cannot execute `.ps1`; these are run directly. If PowerShell is unavailable in an environment,
that must be reported rather than claiming the scripts are tested.)
