import {existsSync} from 'node:fs';
import {dirname, resolve} from 'node:path';
import {visit} from 'unist-util-visit';

/**
 * Pages link to each other with or without the `.md` extension. Complete the
 * extension when that page exists, so that remark-validate-links checks the
 * file and its headings. A link to a missing page is left as is, and rejected.
 */
export default function remarkExtensionlessDocLinks() {
  return function completeExtension(tree, file) {
    visit(tree, ['link', 'definition'], (node) => {
      const [, path, rest] = node.url.match(/^([^#?]*)(.*)$/s);
      if (!path || /^([a-z][a-z\d+.-]*:|\/)/i.test(path)) return;
      const target = resolve(file.cwd, dirname(file.path), decodeURI(path));
      if (!existsSync(target) && existsSync(`${target}.md`)) node.url = `${path}.md${rest}`;
    });
  };
}
