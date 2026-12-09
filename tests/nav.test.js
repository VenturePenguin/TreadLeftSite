// Unit tests for scripts/build-nav.js — the shared-nav injection build step.
const test = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const path = require('node:path');
const { renderNav, PAGES } = require('../scripts/build-nav.js');

test('renderNav leaves no unresolved placeholders', () => {
  for (const key of ['', 'shoes', 'lifespan', 'pace', 'blog']) {
    for (const home of [true, false]) {
      assert.ok(!/{{[A-Z_]+}}/.test(renderNav(key, home)), `placeholder left for ${key}/${home}`);
    }
  }
});

test('homepage uses bare section anchors, subpages root-relative', () => {
  assert.ok(renderNav('', true).includes('href="#features"'));
  assert.ok(!renderNav('', true).includes('href="/#features"'));
  const sub = renderNav('pace', false);
  assert.ok(sub.includes('href="/#features"'));
  assert.ok(sub.includes('href="/#how-it-works"'));
  assert.ok(sub.includes('href="/#faq"'));
});

test('active key sets aria-current on exactly the matching route', () => {
  const nav = renderNav('lifespan', false);
  const ariaCount = (nav.match(/aria-current="page"/g) || []).length;
  assert.equal(ariaCount, 2); // desktop + mobile links
  assert.ok(/href="\/tools\/shoe-lifespan-calculator"[^>]*aria-current="page"/.test(nav.replace(/\n/g, ' ')) ||
            /aria-current="page"[^>]*>Shoe Lifespan/.test(nav.replace(/\n/g, ' ')));
  assert.ok(!/aria-current="page"[^>]*>Pace/.test(nav.replace(/\n/g, ' ')));
});

test('no active key means no aria-current anywhere', () => {
  assert.ok(!renderNav('', false).includes('aria-current'));
});

test('nav links are extensionless internal URLs', () => {
  const nav = renderNav('blog', false);
  const hrefs = [...nav.matchAll(/href="(\/[^"#]*)"/g)].map(m => m[1]).filter(h => h.length > 1);
  for (const h of hrefs) assert.ok(!h.endsWith('.html'), `extensionful href: ${h}`);
});

test('injected pages all carry markers, shared JS, and correct active state', () => {
  for (const [page, key] of Object.entries(PAGES)) {
    const src = fs.readFileSync(path.join(__dirname, '..', page), 'utf8');
    assert.equal((src.match(/NAV:BEGIN/g) || []).length, 1, `${page}: one nav block`);
    assert.ok(src.includes('/js/nav.js'), `${page}: shared js`);
    assert.ok(!src.includes('← Back to home'), `${page}: no stripped-down backlink header`);
    const aria = (src.match(/aria-current="page"/g) || []).length;
    assert.equal(aria, key ? 2 : 0, `${page}: aria-current count for key '${key}'`);
  }
});

test('renderNav output is deterministic and injection-stable', () => {
  assert.equal(renderNav('pace', false), renderNav('pace', false));
});
