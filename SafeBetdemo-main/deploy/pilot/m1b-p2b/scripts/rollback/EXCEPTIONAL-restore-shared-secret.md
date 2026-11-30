# EXCEPTIONAL — restoring Pilot secret access to the SHARED Prod/Demo EB role

**Default answer: do not do this.** It is deliberately excluded from `rollback-pilot.ps1`.

## Why it is excluded (2F)
The whole point of M1B-P2B.1/.2/.3 isolation is that the shared Production/Demo EB instance role
(`arn:aws:iam::046276255259:role/aws-elasticbeanstalk-ec2-role`) must **not** be able to read the
Pilot Supabase service-role key. That role also carries `AmazonS3FullAccess` and reads
`safebet/prod/database*`; granting it Pilot secret access re-creates a cross-environment credential
boundary where a Prod/Demo instance compromise reaches Pilot (and the reverse blast radius grows).

A **failed Pilot deployment is not a reason** to re-open this. Pilot secret access lives **only** on
the dedicated `safebet-iq-pilot-eb-ec2-role`. If Pilot must be retried, re-run the pack; the
dedicated role is re-created with the scoped grant.

## The only sanctioned restoration path (requires a separate explicit owner decision)
This must be an **owner-authorised, written** decision, not an operational convenience, and must
state *why the dedicated role cannot be used instead*. If — and only if — that decision exists:

1. Record the decision id/date and the justification in the change record.
2. Confirm no alternative (dedicated role, new environment) is viable.
3. Re-apply the **exact** Pilot-scoped, region-conditioned grant only:
   `aws iam put-role-policy --role-name aws-elasticbeanstalk-ec2-role --policy-name SafeBetPilotSecretRead --policy-document file://../policies/pilot-ec2-secret-read.json`
4. Immediately re-open a remediation ticket to move Pilot back onto the dedicated role and remove
   this grant again.

If you cannot articulate why the dedicated role will not serve, the answer is **no**.
