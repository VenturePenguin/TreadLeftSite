'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const C = require('../tools/calc.js');

test('daily trainer baseline at 75kg road single rotation', () => {
  const r = C.estimateLifespan({ category: 'daily-trainer', weightKg: 75, surface: 'road', rotation: 'single' });
  assert.equal(r.minKm, 500);
  assert.equal(r.maxKm, 700);
});

test('carbon race shoes have the shortest lifespan', () => {
  const carbon = C.estimateLifespan({ category: 'carbon-race', weightKg: 75, surface: 'road', rotation: 'single' });
  const daily = C.estimateLifespan({ category: 'daily-trainer', weightKg: 75, surface: 'road', rotation: 'single' });
  assert.ok(carbon.maxKm < daily.minKm, `carbon max ${carbon.maxKm} should be below daily min ${daily.minKm}`);
  assert.equal(carbon.minKm, 200);
  assert.equal(carbon.maxKm, 350);
});

test('heavier runners get shorter lifespan, lighter runners longer', () => {
  const heavy = C.estimateLifespan({ category: 'daily-trainer', weightKg: 95, surface: 'road', rotation: 'single' });
  const light = C.estimateLifespan({ category: 'daily-trainer', weightKg: 55, surface: 'road', rotation: 'single' });
  const mid = C.estimateLifespan({ category: 'daily-trainer', weightKg: 75, surface: 'road', rotation: 'single' });
  assert.ok(heavy.maxKm < mid.maxKm, 'heavy < mid');
  assert.ok(light.maxKm > mid.maxKm, 'light > mid');
});

test('weight factor is clamped for extreme weights', () => {
  assert.equal(C.weightFactor(30), 1.12);   // clamped high
  assert.equal(C.weightFactor(150), 0.78);  // clamped low
  assert.equal(C.weightFactor(75), 1);
});

test('multi-pair rotation earns the foam recovery bonus', () => {
  const single = C.estimateLifespan({ category: 'daily-trainer', weightKg: 75, surface: 'road', rotation: 'single' });
  const multi = C.estimateLifespan({ category: 'daily-trainer', weightKg: 75, surface: 'road', rotation: 'multi' });
  assert.equal(multi.maxKm, Math.round(single.maxKm * 1.1 / 10) * 10);
  assert.ok(multi.rotationBonus);
  assert.ok(!single.rotationBonus);
});

test('treadmill extends and technical trail shortens lifespan vs road', () => {
  const road = C.estimateLifespan({ category: 'trail', weightKg: 75, surface: 'road', rotation: 'single' });
  const tread = C.estimateLifespan({ category: 'trail', weightKg: 75, surface: 'treadmill', rotation: 'single' });
  const tech = C.estimateLifespan({ category: 'trail', weightKg: 75, surface: 'trail', rotation: 'single' });
  assert.ok(tread.maxKm > road.maxKm);
  assert.ok(tech.maxKm < road.maxKm);
});

test('km/mi conversions are consistent both ways', () => {
  assert.ok(Math.abs(C.milesToKm(C.kmToMiles(100)) - 100) < 1e-9);
  assert.equal(Math.round(C.kmToMiles(500)), 311);
  assert.ok(Math.abs(C.kgFromLbs(C.lbsFromKg(75)) - 75) < 1e-9);
});

test('lifespan miles output matches km range conversion', () => {
  const r = C.estimateLifespan({ category: 'daily-trainer', weightKg: 75, surface: 'road', rotation: 'single' });
  // 500–700 km → roughly 310–435 mi
  assert.ok(r.minMi >= 305 && r.minMi <= 315, `minMi ${r.minMi}`);
  assert.ok(r.maxMi >= 430 && r.maxMi <= 440, `maxMi ${r.maxMi}`);
});

test('invalid inputs throw', () => {
  assert.throws(() => C.estimateLifespan({ category: 'nope', weightKg: 75, surface: 'road', rotation: 'single' }));
  assert.throws(() => C.estimateLifespan({ category: 'daily-trainer', weightKg: 0, surface: 'road', rotation: 'single' }));
  assert.throws(() => C.estimateLifespan({ category: 'daily-trainer', weightKg: -5, surface: 'road', rotation: 'single' }));
});

test('retirement dates: heavier use retires sooner', () => {
  const r = C.retirementDates({ minKm: 500, maxKm: 700, weeklyKm: 50, from: '2026-01-01T00:00:00Z' });
  // 500/50 = 10 weeks earliest, 700/50 = 14 weeks latest
  assert.equal(Math.round(r.weeksMin), 10);
  assert.equal(Math.round(r.weeksMax), 14);
  assert.ok(r.earliestDate < r.latestDate);
});

test('retirement dates return null when weekly mileage is zero', () => {
  assert.equal(C.retirementDates({ minKm: 500, maxKm: 700, weeklyKm: 0 }), null);
});

test('pace math: 25:00 5K is 5:00/km', () => {
  const paceSec = C.paceFor(5, 25 * 60, 'km');
  assert.equal(C.formatPace(paceSec), '5:00');
});

test('pace math: marathon at 4:30/km is exactly 3:09:53', () => {
  const t = C.timeFor(42.195, 4 * 60 + 30, 'km');
  assert.equal(C.formatTime(t), '3:09:53');
});

test('pace in per-mile units converts correctly', () => {
  // 5:00/km == 8:03/mi
  const paceSecKm = C.paceFor(5, 25 * 60, 'km'); // 300 s/km
  const t = C.timeFor(5, 25 * 60 / 5 * 1, 'km');
  const perMile = C.paceFor(5, 25 * 60, 'mi');
  assert.ok(Math.abs(perMile - 300 * C.KM_PER_MILE) < 0.01);
  assert.equal(C.formatPace(perMile), '8:03');
});

test('distanceFor round-trips with timeFor', () => {
  const km = C.distanceFor(3600, 300, 'km'); // 1h at 5:00/km = 12 km
  assert.ok(Math.abs(km - 12) < 1e-9);
});

test('splits cover whole units plus a final partial row', () => {
  const rows = C.splits(42.195, 3 * 3600 + 9 * 60 + 53, 'km');
  assert.equal(rows.length, 43); // 42 whole km + 0.195 partial
  assert.equal(rows[41].label, '42 km');
  assert.ok(rows[42].partial);
  assert.equal(rows[42].cumulative, '3:09:53');
});

test('formatTime handles hours and sub-hour', () => {
  assert.equal(C.formatTime(65), '1:05');
  assert.equal(C.formatTime(3661), '1:01:01');
  assert.equal(C.formatTime(0), '0:00');
});

test('formatCustomDistance labels custom miles in miles, not km', () => {
  // 5 typed miles == 8.0467 km — must print as miles
  const fiveMiInKm = C.milesToKm(5);
  assert.equal(C.formatCustomDistance(fiveMiInKm, 'mi'), '5 mi');
  assert.equal(C.formatCustomDistance(7.5, 'km'), '7.5 km');
  assert.equal(C.formatCustomDistance(C.milesToKm(3.1), 'mi'), '3.1 mi');
});

test('parseCategoryParam returns valid category slugs', () => {
  const keys = Object.keys(C.SHOE_CATEGORIES);
  assert.equal(C.parseCategoryParam('?category=trail', keys), 'trail');
  assert.equal(C.parseCategoryParam('?category=carbon-race', keys), 'carbon-race');
  assert.equal(C.parseCategoryParam('?foo=bar&category=tempo&x=1', keys), 'tempo');
});

test('parseCategoryParam returns null for invalid or missing params', () => {
  const keys = Object.keys(C.SHOE_CATEGORIES);
  assert.equal(C.parseCategoryParam('?category=nonsense', keys), null);
  assert.equal(C.parseCategoryParam('?category=', keys), null);
  assert.equal(C.parseCategoryParam('', keys), null);
  assert.equal(C.parseCategoryParam('?foo=bar', keys), null);
  assert.equal(C.parseCategoryParam(null, keys), null);
  assert.equal(C.parseCategoryParam(undefined, keys), null);
});
