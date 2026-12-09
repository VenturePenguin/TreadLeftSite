// Methodology alignment + race pace chart tests.
// These tests pin the static HTML content to the constants in calc.js so the
// documented methodology can never silently drift from the live calculator math.
const test = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const path = require('node:path');
const C = require('../tools/calc.js');

const lifespanHtml = fs.readFileSync(path.join(__dirname, '..', 'tools', 'shoe-lifespan-calculator.html'), 'utf8');
const paceHtml = fs.readFileSync(path.join(__dirname, '..', 'tools', 'pace-calculator.html'), 'utf8');
const { renderRows, PACES_PER_KM, DISTANCES } = require('../scripts/build-pace-chart.js');

test('methodology documents exact base ranges from SHOE_CATEGORIES', () => {
  for (const key of Object.keys(C.SHOE_CATEGORIES)) {
    const cat = C.SHOE_CATEGORIES[key];
    const range = cat.minKm + '–' + cat.maxKm + ' km';
    assert.ok(lifespanHtml.includes(range), `methodology missing base range ${range} for ${cat.label}`);
  }
});

test('methodology documents exact surface factors from SURFACE_FACTORS', () => {
  assert.ok(lifespanHtml.includes('×1.00'), 'road baseline documented');
  assert.ok(lifespanHtml.includes('×' + C.SURFACE_FACTORS.treadmill.factor.toFixed(2)), 'treadmill factor matches calc.js');
  assert.ok(lifespanHtml.includes('×' + C.SURFACE_FACTORS.mixed.factor.toFixed(2)), 'mixed factor matches calc.js');
  assert.ok(lifespanHtml.includes('×' + C.SURFACE_FACTORS.trail.factor.toFixed(2)), 'trail factor matches calc.js');
});

test('methodology documents rotation bonus and weight clamp from calc.js', () => {
  assert.ok(lifespanHtml.includes('×' + C.ROTATION_FACTORS.multi.factor.toFixed(2)), 'rotation bonus matches calc.js');
  // weight clamps [0.78, 1.12] and 0.4%/kg slope
  assert.ok(lifespanHtml.includes('×0.78') && lifespanHtml.includes('×1.12'), 'weight clamps documented');
  assert.ok(lifespanHtml.includes('0.4%'), 'weight slope documented');
  assert.ok(lifespanHtml.includes('75 kg'), 'neutral weight documented');
});

test('all three PubMed citations are present', () => {
  for (const id of ['28900568', '24286345', '15275845']) {
    assert.ok(lifespanHtml.includes('https://pubmed.ncbi.nlm.nih.gov/' + id + '/'), `missing PubMed ${id}`);
  }
});

test('pace chart rows are baked into static HTML and match calc.js math', () => {
  assert.ok(paceHtml.includes('PACE-CHART:BEGIN'), 'chart markers present');
  // every generated row exists verbatim in the page
  const rows = renderRows();
  for (const row of rows.split('\n')) {
    assert.ok(paceHtml.includes(row.trim()), 'rendered row missing from static HTML');
  }
});

test('pace chart finish times match pace math module exactly', () => {
  const rows = renderRows();
  // spot-check: 4:30/km marathon must be 3:09:53; 5:00/km 5k = 25:00; 6:00/km half = 2:06:35
  assert.ok(rows.includes('3:09:53'), '4:30/km marathon finish correct');
  assert.ok(rows.includes('>25:00<'), '5:00/km 5k finish correct');
  // verify programmatically for every pace × distance
  for (const paceSec of PACES_PER_KM) {
    for (const d of DISTANCES) {
      const expected = C.formatTime(paceSec * C.RACE_DISTANCES_KM[d.key]);
      assert.ok(rows.includes('>' + expected + '<'), `${paceSec}s/km ${d.key} should be ${expected}`);
    }
  }
});

test('pace chart /mi equivalents convert at exact KM_PER_MILE', () => {
  const rows = renderRows();
  // 4:00/km = 240s * 1.609344 = 386.24s = 6:26/mi
  assert.ok(rows.includes('6:26'), 'per-mile conversion correct');
  // 7:00/km = 420 * 1.609344 = 675.9s = 11:16/mi
  assert.ok(rows.includes('11:16'), 'per-mile conversion correct for 7:00/km');
});

test('pace chart rows are clickable and wired to the calculator inputs', () => {
  assert.ok(paceHtml.includes('data-pace-sec'), 'rows carry pace data attributes');
  assert.ok(paceHtml.includes("querySelectorAll('.pace-chart-row')"), 'row click wiring present');
});

test('pace chart table is horizontally scrollable inside its container', () => {
  assert.ok(paceHtml.includes('overflow-x-auto'), 'scroll container present');
});

test('shoe bridge callout links to the lifespan calculator', () => {
  assert.ok(paceHtml.includes('How pace affects your running shoes'), 'bridge section present');
  const bridgeIdx = paceHtml.indexOf('How pace affects your running shoes');
  const ctaIdx = paceHtml.indexOf('href="/tools/shoe-lifespan-calculator"', bridgeIdx);
  assert.ok(ctaIdx > bridgeIdx && ctaIdx - bridgeIdx < 2000, 'lifespan link inside bridge section');
});

test('pace chart row loader uses time mode (pace inputs are hidden in pace mode)', () => {
  // regression pin: in 'pace' mode the pace-input block is hidden and the math
  // reads the time inputs, so loading a chart pace there is a user-facing no-op
  const loaderIdx = paceHtml.indexOf('function loadPace');
  assert.ok(loaderIdx > 0, 'loadPace present');
  const block = paceHtml.slice(loaderIdx, loaderIdx + 600);
  assert.ok(block.includes("state.mode = 'time'"), 'loadPace must switch to time mode');
  assert.ok(!block.includes("state.mode = 'pace'"), 'loadPace must not use pace mode');
});
