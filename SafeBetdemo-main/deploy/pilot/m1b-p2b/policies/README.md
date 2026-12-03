# Pilot IAM policy documents

All files are **valid IAM/S3 policy JSON** with no annotation keys, so the scripts submit them
verbatim via `file://`. Rationale (kept here because IAM rejects unknown keys like `_comment`):

| File | Type | Applied by | Purpose |
|------|------|-----------|---------|
| `pilot-ec2-trust.json` | trust policy | `20-create-pilot-ec2-identity.ps1` | EC2 service assumes the Pilot instance role. |
| `pilot-ec2-runtime.json` | customer-managed inline | `20-*` (as `PilotRuntime`) | **Least-privilege replacement for `AWSElasticBeanstalkWebTier`** (which also grants `bedrock:InvokeModel`, `aws-marketplace:*`, all `elasticbeanstalk-*` buckets, all EB log groups). Only EB enhanced-health (scoped to env `safebet-iq-pilot`), CloudWatch Logs (`/aws/elasticbeanstalk/safebet-iq-pilot/*`), EB-platform S3 on the single `elasticbeanstalk-eu-west-1-046276255259` bucket under `resources/environments/*` (**stage 1**), and read-only Pilot build artefact. The managed policy is **not** attached. |
| `pilot-ec2-runtime-stage2.template.json` | template | `stage2-ec2-env-scope.ps1` | **Complete** narrowed `PilotRuntime` with `__ENVIRONMENT_ID__`/`__ENVIRONMENT_ARN__` substituted after the env exists — narrows `resources/environments/*` to the exact env id. Includes all statements (health, logs, S3 get/put/list, artefact) so it fully replaces the stage-1 inline policy without dropping any grant. |
| `pilot-ec2-secret-read.json` | customer-managed inline | `20-*` (as `PilotSecretRead`) | `GetSecretValue` on `safebet-iq/pilot/supabase-service-role-key*` only, region-conditioned to `eu-west-1`. |
| `pilot-ec2-boundary.json` | permissions boundary (optional) | `20-* -WithBoundary` | Alternative/defence-in-depth cap: allows the scoped EB web-tier set in `eu-west-1` only and hard-denies `bedrock:*`, `aws-marketplace:*`, `iam:*`, non-Pilot secrets, and all other regions — so even a mistakenly-attached broad policy cannot escape the intended envelope. |
| `pilot-build-bucket-policy.json` | S3 bucket (resource) policy | `40-create-bucket-and-repoint.ps1` | Isolates `safebet-iq-pilot-build` even though the shared role has `AmazonS3FullAccess`: explicit **Deny** to the shared `aws-elasticbeanstalk-ec2-role`, Deny insecure transport, Deny object/version deletion + versioning-suspend + policy/PAB/encryption changes (except the governed IAM-admin/provisioner recovery path), restrict source writes to provisioner/CodeBuild, grant CodeBuild build-output R/W, grant Pilot EC2 read-only artefact. `aws:PrincipalArn` conditions work for assumed-role sessions. |
| `provisioner-policy-proposed.json` | customer-managed (provisioner) | `30-provisioner-policy-update.ps1` | Complete replacement document: per-role `PassRole` with `iam:PassedToService`; **removed** shared-EC2 + Demo-CodeBuild PassRole; **added** Pilot EC2 PassRole; CodeBuild scoped to the exact project ARN; `GetSecretValue` removed; no IAM administration. |

Placeholders `SafeBetIQPilotIamAdmin` (bucket-policy recovery principal) and `__ENVIRONMENT_*__`
(stage 2) are resolved at provisioning time. `safebet-iq-pilot-eb-ec2-role` does not exist until
`20-*` runs; bucket-policy statements reference it by ARN (valid once created).
