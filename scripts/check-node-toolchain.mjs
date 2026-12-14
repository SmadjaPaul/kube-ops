import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const DEFAULT_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');

function normalizedVersion(value) {
  return String(value ?? '').trim().replace(/^v/, '');
}

function workflowSteps(contents) {
  const lines = contents.split(/\r?\n/);
  const steps = [];

  for (let index = 0; index < lines.length; index += 1) {
    const start = lines[index].match(/^([ \t]*)-[ \t]+uses:[ \t]*actions\/setup-node@/);
    if (!start) continue;

    const body = [lines[index]];
    for (let next = index + 1; next < lines.length; next += 1) {
      const step = lines[next].match(/^([ \t]*)-[ \t]+(?:uses|name|run):/);
      if (step && step[1] === start[1]) break;
      body.push(lines[next]);
    }
    steps.push(body.join('\n'));
  }

  return steps;
}

export function checkNodeToolchain(root = DEFAULT_ROOT, runtimeVersion = process.version) {
  const problems = [];
  const read = (file) => fs.readFileSync(path.join(root, file), 'utf8');
  const canonical = normalizedVersion(read('.nvmrc'));

  if (!canonical) problems.push('.nvmrc: Node version is empty');

  const miseVersion = read('mise.toml').match(/^node\s*=\s*["']([^"']+)["']/m)?.[1];
  if (normalizedVersion(miseVersion) !== canonical) {
    problems.push(`mise.toml: node=${miseVersion ?? 'missing'}; expected ${canonical}`);
  }

  const lockVersion = read('mise.lock').match(/^\[\[tools\.node\]\]\s*\nversion\s*=\s*["']([^"']+)["']/m)?.[1];
  if (normalizedVersion(lockVersion) !== canonical) {
    problems.push(`mise.lock: tools.node=${lockVersion ?? 'missing'}; expected ${canonical}`);
  }

  for (const file of ['package.json', 'website/package.json']) {
    const declared = JSON.parse(read(file)).engines?.node;
    if (normalizedVersion(declared) !== canonical) {
      problems.push(`${file}: engines.node=${declared ?? 'missing'}; expected ${canonical}`);
    }
  }

  if (normalizedVersion(runtimeVersion) !== canonical) {
    problems.push(`installed Node=${runtimeVersion}; expected v${canonical}`);
  }

  const workflows = path.join(root, '.github/workflows');
  for (const name of fs.readdirSync(workflows).filter((entry) => /\.ya?ml$/i.test(entry))) {
    const file = path.join(workflows, name);
    const contents = fs.readFileSync(file, 'utf8');

    for (const step of workflowSteps(contents)) {
      const version = step.match(/^[ \t]*node-version:[ \t]*["']?([^\s"']+)["']?[ \t]*$/m)?.[1];
      const versionFile = step.match(/^[ \t]*node-version-file:[ \t]*["']?([^\s"']+)["']?[ \t]*$/m)?.[1];

      if (version && versionFile) {
        problems.push(`${path.relative(root, file)}: actions/setup-node has both node-version and node-version-file`);
      } else if (version && normalizedVersion(version) !== canonical) {
        problems.push(`${path.relative(root, file)}: node-version=${version}; expected ${canonical} or .nvmrc`);
      } else if (versionFile && versionFile !== '.nvmrc') {
        problems.push(`${path.relative(root, file)}: node-version-file=${versionFile}; expected .nvmrc`);
      } else if (!version && !versionFile) {
        problems.push(`${path.relative(root, file)}: actions/setup-node has no checked Node version`);
      }
    }

    if (contents.includes('mise exec -- node --version')) {
      const sourceFile = contents.match(/expected_node="\$\(cat[ \t]+([^)]+)\)"/)?.[1];
      const checksRuntime = contents.includes('test "$selected_node" = "v$expected_node"');
      if (sourceFile !== '../../.nvmrc' || !checksRuntime) {
        problems.push(`${path.relative(root, file)}: mise Node runtime must be compared with the repository .nvmrc`);
      }
    }
  }

  return problems;
}

if (process.argv[1] && import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href) {
  const problems = checkNodeToolchain();
  if (problems.length) {
    console.error(['NODE_TOOLCHAIN=FAIL', ...problems.map((problem) => `- ${problem}`)].join('\n'));
    process.exitCode = 1;
  } else {
    console.log(`NODE_TOOLCHAIN=PASS node=v${normalizedVersion(process.version)}`);
  }
}
