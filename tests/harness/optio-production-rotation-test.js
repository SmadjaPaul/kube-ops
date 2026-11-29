import fs from 'node:fs';
import vm from 'node:vm';
const script = fs.readFileSync(process.argv[2], 'utf8');

function check(name, outputs, expected) {
  let index = 0;
  let outcome = 'pass';
  const processMock = {
    env: { DATABASE_URL: 'test', OPTIO_ENCRYPTION_KEY: 'new', OPTIO_ENCRYPTION_KEY_PREVIOUS: 'old' },
    exit(code) { throw { exit: code }; },
  };
  const spawnSync = () => ({ status: 0, stdout: outputs[index++] || '' });
  try {
    vm.runInNewContext(script, { require: () => ({ spawnSync }), process: processMock, console: { log() {}, error() {} } });
  } catch (error) {
    outcome = error.exit === undefined ? 'unexpected' : `exit-${error.exit}`;
  }
  if (outcome !== expected) throw new Error(`${name}: expected ${expected}, got ${outcome}`);
  console.log(`${name}: PASS`);
}

const dry = n => `dry run in optio: ${n} values would be re-sealed under the new key`;
const full = 'encryption key: opens 9 of 9 stored secrets in optio';
check('fresh_rotation', [dry(9), '', '', full], 'pass');
check('completed_retry', [dry(0), '', '', full], 'pass');
check('unreadable_dry_run', [dry(3) + '\n1 open with neither key'], 'exit-1');
check('partial_current_only', [dry(1), '', '', 'encryption key: opens 8 of 9 stored secrets'], 'exit-1');
check('empty_store', [dry(0), '', '', 'encryption key: optio stores no secrets'], 'exit-1');
