/**
 * Pure calculation logic for TreadLeft runner tools.
 * Shared between the browser pages (script tag) and Node unit tests
 * (module.exports guard) — no dependencies, no DOM access.
 */
(function (root, factory) {
  if (typeof module === 'object' && module.exports) {
    module.exports = factory();
  } else {
    root.TreadLeftCalc = factory();
  }
})(typeof self !== 'undefined' ? self : this, function () {
  'use strict';

  var KM_PER_MILE = 1.609344;

  /* ---------------- Shoe lifespan model ----------------
   * Base ranges reflect published foam-degradation data and brand guidance:
   * supercritical race foams lose resilience fastest, durable daily-trainer
   * EVA/TPU blends longest. Modifiers:
   *  - weight: neutral at 75 kg; foam compression load scales roughly
   *    linearly with mass, ±0.4%/kg, clamped to [0.78, 1.12]
   *  - surface: treadmill is gentlest (controlled, low abrasion);
   *    technical trail is harshest (abrasion, water, upper damage)
   *  - rotation: midsole foam needs ~24-48h to decompress; a single pair
   *    used daily never fully recovers. Multi-pair rotation earns ~10%.
   */
  var SHOE_CATEGORIES = {
    'daily-trainer':  { label: 'Daily Trainer',          minKm: 500, maxKm: 700 },
    'max-cushion':    { label: 'Max Cushion',            minKm: 550, maxKm: 750 },
    'tempo':          { label: 'Tempo / Super Trainer',  minKm: 400, maxKm: 550 },
    'carbon-race':    { label: 'Carbon Race Shoe',       minKm: 200, maxKm: 350 },
    'trail':          { label: 'Trail Shoe',             minKm: 450, maxKm: 650 }
  };

  var SURFACE_FACTORS = {
    'road':      { label: 'Road / Tarmac',   factor: 1.0 },
    'treadmill': { label: 'Treadmill',       factor: 1.10 },
    'mixed':     { label: 'Mixed',           factor: 0.95 },
    'trail':     { label: 'Technical Trail', factor: 0.85 }
  };

  var ROTATION_FACTORS = {
    'single': { label: '1 pair — no foam recovery', factor: 1.0 },
    'multi':  { label: '2–3+ pairs — foam recovery bonus', factor: 1.10 }
  };

  function clamp(v, lo, hi) { return Math.min(hi, Math.max(lo, v)); }

  function weightFactor(weightKg) {
    return clamp(1 - (weightKg - 75) * 0.004, 0.78, 1.12);
  }

  function kgFromLbs(lbs) { return lbs * 0.45359237; }
  function lbsFromKg(kg) { return kg / 0.45359237; }
  function kmToMiles(km) { return km / KM_PER_MILE; }
  function milesToKm(mi) { return mi * KM_PER_MILE; }

  /**
   * estimateLifespan({ category, weightKg, surface, rotation })
   * Returns { minKm, maxKm, minMi, maxMi, categoryLabel, notes }
   * Throws on unknown category/surface/rotation or non-positive weight.
   */
  function estimateLifespan(input) {
    var cat = SHOE_CATEGORIES[input.category];
    if (!cat) throw new Error('unknown shoe category: ' + input.category);
    var surf = SURFACE_FACTORS[input.surface];
    if (!surf) throw new Error('unknown surface: ' + input.surface);
    var rot = ROTATION_FACTORS[input.rotation];
    if (!rot) throw new Error('unknown rotation: ' + input.rotation);
    var w = Number(input.weightKg);
    if (!isFinite(w) || w <= 0) throw new Error('weight must be positive');

    var f = weightFactor(w) * surf.factor * rot.factor;
    var minKm = Math.round(cat.minKm * f / 10) * 10;
    var maxKm = Math.round(cat.maxKm * f / 10) * 10;
    return {
      minKm: minKm,
      maxKm: maxKm,
      minMi: Math.round(kmToMiles(minKm) / 5) * 5,
      maxMi: Math.round(kmToMiles(maxKm) / 5) * 5,
      midKm: (minKm + maxKm) / 2,
      categoryLabel: cat.label,
      rotationBonus: rot.factor > 1,
      weightFactorVal: weightFactor(w)
    };
  }

  /**
   * retirementDates({ minKm, maxKm, weeklyKm }) → { earliestDate, latestDate, weeksMin, weeksMax }
   * earliest retirement assumes the shoe dies at minKm; latest at maxKm.
   * weeks are counted from `from` (default now).
   */
  function retirementDates(input) {
    var weeklyKm = Number(input.weeklyKm);
    if (!isFinite(weeklyKm) || weeklyKm <= 0) return null;
    var from = input.from ? new Date(input.from) : new Date();
    var weeksToMin = input.minKm / weeklyKm;   // shoe dies sooner
    var weeksToMax = input.maxKm / weeklyKm;   // shoe lasts longer
    var msPerWeek = 7 * 24 * 60 * 60 * 1000;
    return {
      earliestDate: new Date(from.getTime() + weeksToMin * msPerWeek),
      latestDate: new Date(from.getTime() + weeksToMax * msPerWeek),
      weeksMin: weeksToMin,
      weeksMax: weeksToMax
    };
  }

  /* ---------------- Pace / time / distance math ---------------- */

  var RACE_DISTANCES_KM = {
    '5k': 5,
    '10k': 10,
    '10mile': 16.09344,
    'half': 21.0975,
    'marathon': 42.195
  };

  /** seconds → "h:mm:ss" or "m:ss" */
  function formatTime(totalSeconds) {
    var s = Math.round(totalSeconds);
    var h = Math.floor(s / 3600);
    var m = Math.floor((s % 3600) / 60);
    var sec = s % 60;
    var mm = h > 0 ? String(m).padStart(2, '0') : String(m);
    return (h > 0 ? h + ':' : '') + mm + ':' + String(sec).padStart(2, '0');
  }

  /** pace seconds-per-unit → "m:ss" */
  function formatPace(secPerUnit) {
    var m = Math.floor(secPerUnit / 60);
    var s = Math.round(secPerUnit % 60);
    if (s === 60) { m += 1; s = 0; }
    return m + ':' + String(s).padStart(2, '0');
  }

  /** paceFor(distanceKm, timeSeconds, unit) → seconds per km or per mile */
  function paceFor(distanceKm, timeSeconds, unit) {
    if (distanceKm <= 0) throw new Error('distance must be positive');
    var units = unit === 'mi' ? kmToMiles(distanceKm) : distanceKm;
    return timeSeconds / units;
  }

  /** timeFor(distanceKm, paceSecPerUnit, unit) → total seconds */
  function timeFor(distanceKm, paceSecPerUnit, unit) {
    var units = unit === 'mi' ? kmToMiles(distanceKm) : distanceKm;
    return paceSecPerUnit * units;
  }

  /** distanceFor(timeSeconds, paceSecPerUnit, unit) → km */
  function distanceFor(timeSeconds, paceSecPerUnit, unit) {
    if (paceSecPerUnit <= 0) throw new Error('pace must be positive');
    var units = timeSeconds / paceSecPerUnit;
    return unit === 'mi' ? milesToKm(units) : units;
  }

  /**
   * splits(distanceKm, timeSeconds, unit) → array of cumulative splits,
   * one row per whole unit plus a final partial row when needed:
   *   [{ unit: 1, label: '1 km', time: sec, cumulative: 'm:ss' }, ...]
   */
  function splits(distanceKm, timeSeconds, unit) {
    var paceSec = paceFor(distanceKm, timeSeconds, unit);
    var totalUnits = unit === 'mi' ? kmToMiles(distanceKm) : distanceKm;
    var rows = [];
    var whole = Math.floor(totalUnits);
    for (var i = 1; i <= whole; i++) {
      rows.push({ unit: i, time: paceSec * i, partial: false });
    }
    var remainder = totalUnits - whole;
    if (remainder > 0.0001) {
      rows.push({ unit: totalUnits, time: timeSeconds, partial: true });
    }
    return rows.map(function (r) {
      return {
        unit: r.unit,
        label: (r.partial ? r.unit.toFixed(2) : String(r.unit)) + (unit === 'mi' ? ' mi' : ' km'),
        cumulativeSeconds: r.time,
        cumulative: formatTime(r.time),
        partial: r.partial
      };
    });
  }

  /**
   * parseCategoryParam(search, validKeys) → category slug from a ?category=
   * query string, or null when missing/invalid so callers fall back to the
   * default. Accepts a full query string ("?category=trail") or bare value.
   */
  function parseCategoryParam(search, validKeys) {
    if (!search) return null;
    var qs = String(search).replace(/^\?/, '');
    var value = null;
    qs.split('&').forEach(function (pair) {
      var kv = pair.split('=');
      if (kv[0] === 'category') value = decodeURIComponent(kv[1] || '');
    });
    if (!value) return null;
    return validKeys.indexOf(value) !== -1 ? value : null;
  }

  /**
   * formatCustomDistance(distanceKm, inputUnit) → compact label for a
   * custom-typed distance in the unit the user typed it: "5 mi" or "7.5 km".
   */
  function formatCustomDistance(distanceKm, inputUnit) {
    if (inputUnit === 'mi') {
      return kmToMiles(distanceKm).toFixed(1).replace(/\.0$/, '') + ' mi';
    }
    return (Math.round(distanceKm * 10) / 10) + ' km';
  }

  return {
    KM_PER_MILE: KM_PER_MILE,
    SHOE_CATEGORIES: SHOE_CATEGORIES,
    SURFACE_FACTORS: SURFACE_FACTORS,
    ROTATION_FACTORS: ROTATION_FACTORS,
    RACE_DISTANCES_KM: RACE_DISTANCES_KM,
    weightFactor: weightFactor,
    kgFromLbs: kgFromLbs,
    lbsFromKg: lbsFromKg,
    kmToMiles: kmToMiles,
    milesToKm: milesToKm,
    estimateLifespan: estimateLifespan,
    retirementDates: retirementDates,
    formatTime: formatTime,
    formatPace: formatPace,
    paceFor: paceFor,
    timeFor: timeFor,
    distanceFor: distanceFor,
    splits: splits,
    formatCustomDistance: formatCustomDistance,
    parseCategoryParam: parseCategoryParam
  };
});
