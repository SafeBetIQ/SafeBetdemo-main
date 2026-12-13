// SafeBet IQ — M1B-P2D.5 Pilot root-volume encryption regression test (SCHEMA/static group).
// Verifies the PILOT buildspec injects an encrypted gp3 root + IMDSv2 into the staged artifact via
// the EB-managed launch template, using the CORRECT logical id (AWSEBEC2LaunchTemplate), and that
// the SHARED source .ebextensions tree is NOT modified (so the Demo build is unaffected).
//   node --test tests/pilotRootEncryption.test.mjs
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, readdirSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';

const here = dirname(fileURLToPath(import.meta.url));
const bs = readFileSync(join(here, '..', 'deploy', 'buildspec-pilot.yml'), 'utf8').replace(/\r\n/g, '\n');

test('pilot buildspec injects the root-encryption config into the STAGED artifact only', () => {
  assert.ok(/deploy_stage\/\.ebextensions\/01_pilot_root_encryption\.config/.test(bs),
    'must write 01_pilot_root_encryption.config into deploy_stage/.ebextensions');
  assert.ok(/cat > deploy_stage\/\.ebextensions\/01_pilot_root_encryption\.config <<'EBX'/.test(bs),
    'must use a heredoc writing into the staged .ebextensions (ZIP inclusion)');
});

test('uses the CORRECT EB launch-template logical id (not the invalid ASG one)', () => {
  assert.ok(/AWSEBEC2LaunchTemplate:/.test(bs), 'must use AWSEBEC2LaunchTemplate');
  assert.ok(!/AWSEBAutoScalingLaunchTemplate/.test(bs), 'must NOT use the invalid AWSEBAutoScalingLaunchTemplate id');
});

test('encrypted gp3 root + IMDSv2 + consistent sizing + correct root device', () => {
  assert.ok(/Type:\s*AWS::EC2::LaunchTemplate/.test(bs));
  assert.ok(/Encrypted:\s*true/.test(bs), 'root volume must be Encrypted: true');
  assert.ok(/VolumeType:\s*gp3/.test(bs), 'root volume must be gp3');
  assert.ok(/VolumeSize:\s*24/.test(bs), 'consistent root-volume size (24 GiB)');
  assert.ok(/DeviceName:\s*\/dev\/xvda/.test(bs), 'AL2023 root device is /dev/xvda');
  assert.ok(/HttpTokens:\s*required/.test(bs), 'IMDSv2 required');
  assert.ok(/DeleteOnTermination:\s*true/.test(bs));
});

test('a staged-artifact verification step guards placement + inclusion', () => {
  assert.ok(/test -f deploy_stage\/\.ebextensions\/01_pilot_root_encryption\.config/.test(bs),
    'buildspec must assert the staged config exists');
});

test('the SHARED source .ebextensions tree is NOT modified (Demo build unaffected)', () => {
  const dir = join(here, '..', '.ebextensions');
  for (const f of readdirSync(dir)) {
    if (!f.endsWith('.config')) continue;
    const txt = readFileSync(join(dir, f), 'utf8');
    assert.ok(!/LaunchTemplate|Encrypted\s*:\s*true/.test(txt),
      `source .ebextensions/${f} must not carry the Pilot root-encryption config (it is injected at Pilot build time only)`);
  }
});
