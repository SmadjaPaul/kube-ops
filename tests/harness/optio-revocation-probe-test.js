import fs from 'node:fs';
import vm from 'node:vm';
import { createHmac } from 'node:crypto';

const script = fs.readFileSync(process.argv[2], 'utf8');
async function check(name, oldAccepted, currentAccepted, expected) {
  let result = '';
  const currentKey = 'synthetic-current';
  const previousKey = 'synthetic-previous';
  const fetch = async (url, options) => {
    const path = new URL(url).pathname + new URL(url).search;
    const scope = new URL(url).searchParams.get('scope');
    const [, timestamp, signature] = options.headers['x-optio-signature'].match(/^t=(\d+),sig=([0-9a-f]+)$/);
    const sign = root => {
      const scoped = createHmac('sha256', root).update(`git-credentials:v1:${scope}`).digest('hex');
      return createHmac('sha256', scoped).update(`${timestamp}.${path}`).digest('hex');
    };
    const valid = (signature === sign(previousKey) && oldAccepted) || (signature === sign(currentKey) && currentAccepted);
    return { status: 401, async json() { return { error: valid ? 'Credential owner no longer has workspace execution access' : 'Invalid signature' }; } };
  };
  const mockProcess = { env: { OPTIO_ENCRYPTION_KEY: currentKey, OPTIO_ENCRYPTION_KEY_PREVIOUS: previousKey }, exit(code) { result = `exit-${code}`; } };
  const output = { log() { result = 'pass'; }, error() {} };
  await vm.runInNewContext(script, { require: () => ({ createHmac }), process: mockProcess, console: output, fetch, Buffer, AbortSignal });
  if (result !== expected) throw new Error(`${name}: expected ${expected}, got ${result}`);
  console.log(`${name}: PASS`);
}
await check('old_rejected_current_valid', false, true, 'pass');
await check('old_still_accepted', true, true, 'exit-1');
await check('current_also_rejected', false, false, 'exit-1');
