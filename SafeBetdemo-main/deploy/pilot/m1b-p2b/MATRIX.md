# M1B-P2B.3 — Expected permission allow/deny matrix (5 principals)

Account `046276255259` · region `eu-west-1`. Legend: **A** = allow, **D** = deny.
`obs` = observed live via `iam simulate-principal-policy` **this review** (read-only).
`exp` = expected after the pack is applied (role/admin not yet created, or state not yet changed).

> **How to read the two secret columns:** Pilot secret = `…:eu-west-1:…:secret:safebet-iq/pilot/supabase-service-role-key*`. Prod secret = `…:af-south-1:…:secret:safebet/prod/database-4nmIZg` (the **actual** Production secret resource).

| # | Principal | Pilot secret Get | Prod secret Get | Demo/Guardian secret Get | Pilot bucket src R/W | Pilot artefact (build) R | Unrelated S3 | Obj/version delete | IAM mutate | CodeBuild UpdateProject | CodeBuild StartBuild | Bedrock / Marketplace |
|---|-----------|:---:|:---:|:---:|:---:|:---:|:---:|:---:|:---:|:---:|:---:|:---:|
| 1 | **Dedicated Pilot EC2 role** `safebet-iq-pilot-eb-ec2-role` | **A** (exp) | **D** (exp) | **D** (exp) | **D** (exp) | **A** read-only (exp) | **D** (exp) | **D** (exp) | **D** (exp) | **D** (exp) | **D** (exp) | **D** (exp) |
| 2 | **Shared Prod/Demo EC2 role** `aws-elasticbeanstalk-ec2-role` | **D** after 3B (exp) — was **A** (obs, pre‑3B) | **A** (its job; preserved) | **D** | **D** bucket‑policy (exp) | **D** bucket‑policy (exp) | A via S3FullAccess† | **D** on pilot bucket (exp) | **D** | **D** | **D** | **A**‡ |
| 3 | **Pilot CodeBuild role** `safebet-iq-pilot-codebuild-role` | **D** (obs) | **D** | **D** | **A** (src R, build R/W) | **A** | **D** | **D** (bucket policy) | **D** (obs) | **D** (obs) | **D** (obs) |
| 4 | **MFA Provisioner** `SafeBetIQPilotProvisioner` | **D** (exp — GetSecretValue removed in 2D) | **D** | **D** | **A** (src upload/read) | — | **D** | recovery‑exempt (bucket policy) | **D** (obs) | **A** (obs, bypass path) | **A** (obs, bypass path) | **D** |
| 5 | **Dedicated IAM admin** `SafeBetIQPilotIamAdmin` (to be created) | **D** (exp) | **D** | **D** | **D** | **D** | **D** | recovery‑exempt (bucket policy) | **A** (exp, scoped to Pilot roles/policies) | **D** | **D** | **D** |

† The shared role's `AmazonS3FullAccess` still allows it on **other** buckets; the dedicated Pilot bucket is closed to it by the **bucket policy** `DenySharedProdDemoEc2Role` (identity sim cannot see this — see limitations).
‡ `AWSElasticBeanstalkWebTier` grants the shared role `bedrock:InvokeModel` + `aws-marketplace:*`. This is pre‑existing on the shared role and out of scope to change here; the **dedicated Pilot role deliberately does not attach that managed policy**, so Pilot does not inherit it (row 1 = D).

## Observed simulation evidence (this review, read-only)

Region context `aws:RequestedRegion=eu-west-1` supplied where a statement is region-conditioned.

| Principal | Action (resource) | Context | Decision |
|-----------|-------------------|---------|----------|
| shared-ec2 | `secretsmanager:GetSecretValue` (Pilot secret) | +region | **allowed** ← the isolation defect 3B removes |
| shared-ec2 | `secretsmanager:GetSecretValue` (Pilot secret) | none | implicitDeny ← *sim artifact: region condition unmet* |
| shared-ec2 | `secretsmanager:GetSecretValue` (Prod secret, af-south-1) | none | implicitDeny ← *sim artifact; real prod access preserved* |
| provisioner | `iam:CreateRole` / `PutRolePolicy` / `AttachRolePolicy` / `CreatePolicyVersion` | +region | **implicitDeny** ← no self-administration ✔ |
| provisioner | `codebuild:StartBuild` / `UpdateProject` | +region | **allowed** ← documented launcher-bypass path ✔ |
| provisioner | `codebuild:StartBuild` | none | implicitDeny ← *sim artifact: region condition unmet* |
| pilot-codebuild | `codebuild:StartBuild` | +region | **implicitDeny** ← cannot self-start ✔ |
| pilot-codebuild | `secretsmanager:GetSecretValue` (Pilot secret) | +region | **implicitDeny** ← no secret access ✔ |

`AWSElasticBeanstalkWebTier` default version observed = **v9**; it grants `bedrock:InvokeModel` (anthropic.claude-*, amazon.nova-*), `aws-marketplace:Subscribe/ViewSubscriptions/Unsubscribe`, `s3:Get*/List*/PutObject` on **all** `arn:aws:s3:::elasticbeanstalk-*`, and `logs:*` on **all** `/aws/elasticbeanstalk*` — the reason row 1 uses a customer-managed least-privilege policy instead of attaching it.

## Enforcement limitations (must be read with the matrix)

1. **`simulate-principal-policy` scope.** It evaluates identity policies + permissions boundaries only. It does **not** evaluate S3 **bucket policies**, KMS key policies, or **SCPs**. Therefore every bucket-policy effect in this matrix (rows 2–5 "Pilot bucket", "Unrelated S3", "Obj/version delete") is **expected**, verified post-apply by **real** S3 calls (e.g. a shared-role session running `aws s3 ls s3://safebet-iq-pilot-build` must return `AccessDenied`). `50-verify-and-evidence.ps1` covers the identity-policy rows; the bucket-policy rows need the real-call check it prints.
2. **Conditions need context.** Region-conditioned statements evaluate to `implicitDeny` in the simulator unless `aws:RequestedRegion` is supplied — several "obs" denies above are such artifacts, not real denials.
3. **Not-yet-created principals.** Rows 1 and 5 (dedicated Pilot EC2 role; dedicated IAM admin) do not exist yet; their cells are **expected** from the authored policies, to be confirmed by `50-verify-and-evidence.ps1` after `20-*`/the IAM-admin bootstrap.
4. **Assumed-role sessions.** Bucket-policy conditions use `aws:PrincipalArn` (resolves to the role ARN for an assumed-role session), so they match regardless of session name. `aws:userId` was avoided because the Pilot EC2 role id does not exist until creation.
5. **`AmazonS3FullAccess` on the shared role is unchanged** by this pack (out of scope); isolation of the Pilot bucket from it relies on the bucket policy's explicit `Deny`, which overrides the managed `Allow`.
6. **Break-glass.** The bucket policy exempts the IAM admin + provisioner from the delete/version-delete Deny so a governed recovery path exists; the account root is **not** exempt (explicit Deny applies to root) — recovery is via the named admin role.
