// Bound the work even when every passage has the same fingerprint.
const maxPairs = 1_000_000;

// Pure insertions/deletions use every passage on the shorter side. An
// occurrence is forced exactly when its earliest and latest embeddings agree.
function matchSubsequence(
  source: readonly string[],
  target: readonly string[],
  mapping: (number | null)[],
) {
  const inserted = source.length <= target.length;
  const shorter = inserted ? source : target;
  const longer = inserted ? target : source;
  const earliest = new Int32Array(shorter.length);
  let j = 0;
  for (let i = 0; i < shorter.length; i++) {
    while (j < longer.length && longer[j] !== shorter[i]) j++;
    if (j === longer.length) return false;
    earliest[i] = j++;
  }
  j = longer.length - 1;
  for (let i = shorter.length - 1; i >= 0; i--) {
    while (longer[j] !== shorter[i]) j--;
    if (earliest[i] === j) mapping[inserted ? j : i] = inserted ? i : j;
    j--;
  }
  return true;
}

// In a very dense edit we can still prove an isolated pair is required.
// If no other possible match touches or crosses it, omitting the pair
// would leave room to insert it into any alignment, making it longer.
function isolatedPairs(source: readonly string[], target: readonly string[]) {
  const positions = new Map<string, number>();
  for (let i = source.length - 1; i >= 0; i--) positions.set(source[i], i);
  const suffixMin = new Int32Array(target.length + 1);
  suffixMin[target.length] = source.length;
  for (let j = target.length - 1; j >= 0; j--) {
    suffixMin[j] = Math.min(suffixMin[j + 1], positions.get(target[j]) ?? source.length);
  }
  for (let i = 0; i < source.length; i++) positions.set(source[i], i);
  let prefixMax = -1;
  return target.map((word, j) => {
    const last = positions.get(word) ?? -1;
    const isolated = prefixMax < last && suffixMin[j] === last && last < suffixMin[j + 1];
    prefixMax = Math.max(prefixMax, last);
    return isolated ? last : null;
  });
}

// Patience sorting. The insertion slot counts the longest strictly increasing
// chain ending immediately before this value.
function rank(tails: number[], value: number) {
  let lo = 0;
  let hi = tails.length;
  while (lo < hi) {
    const mid = (lo + hi) >>> 1;
    if (tails[mid] < value) lo = mid + 1;
    else hi = mid;
  }
  tails[lo] = value;
  return lo;
}

/**
 * Keep only pairs shared by every longest in-order alignment. Pass exact,
 * versioned spoken fingerprints. Recheck speaker and performance separately.
 */
export function matchPassages(
  source: readonly string[],
  target: readonly string[],
): (number | null)[] {
  const mapping = new Array<number | null>(target.length).fill(null);
  if (matchSubsequence(source, target, mapping)) return mapping;

  // Count a feasible chain, allowing a one-line shift after an edit. Its
  // length only bounds how far an optimal pair can be from the diagonal.
  // Never accept the greedy occurrence choices themselves.
  let bound = 0;
  for (let i = 0, j = 0; i < source.length && j < target.length; i++, j++) {
    if (source[i] !== target[j]) {
      if (source[i + 1] === target[j]) i++;
      else if (source[i] === target[j + 1]) j++;
      else continue;
    }
    bound++;
  }

  // Hunt–Szymanski: list matching source positions in descending order per
  // target. Strictly increasing chains then use each side at most once.
  const latest = new Map<string, number>();
  const previous = new Int32Array(source.length);
  const pairs = new Int32Array(Math.min(maxPairs, source.length * target.length));
  const offsets = new Int32Array(target.length + 1);
  let next = 0;
  let count = 0;
  for (let j = 0; j < target.length; j++) {
    while (next < source.length && next <= j + source.length - bound) {
      previous[next] = latest.get(source[next]) ?? -1;
      latest.set(source[next], next);
      next++;
    }
    const min = Math.max(0, j - (target.length - bound));
    for (let i = latest.get(target[j]) ?? -1; i >= min; i = previous[i]) {
      // A truncated graph could make a tied alignment look unique.
      if (count === pairs.length) return isolatedPairs(source, target);
      pairs[count++] = i;
    }
    offsets[j + 1] = count;
  }

  const tails: number[] = [];
  const before = new Int32Array(count);
  for (let k = 0; k < count; k++) before[k] = rank(tails, pairs[k]);
  const length = tails.length;
  const unique = new Int32Array(length).fill(-1);
  tails.length = 0;
  for (let k = count - 1; k >= 0; k--) {
    const after = rank(tails, -pairs[k]);
    const r = before[k];
    // A pair lies on a longest chain iff the two halves span the full
    // length. Two possible pairs at one rank disqualify both.
    if (r + 1 + after === length) unique[r] = unique[r] === -1 ? k : -2;
  }
  for (let j = 0; j < target.length; j++) {
    for (let k = offsets[j]; k < offsets[j + 1]; k++) {
      if (unique[before[k]] === k) mapping[j] = pairs[k];
    }
  }
  return mapping;
}

/** Apply after invalidating any changed or unresolved performance. */
export function reusableRanges(
  mapping: readonly (number | null)[],
  cuts: readonly boolean[],
): (number | null)[] {
  const safe = new Array<number | null>(mapping.length).fill(null);
  let start: number | null = null;
  for (let j = 0; j < mapping.length; j++) {
    const i = mapping[j];
    if (i === null) {
      start = null;
      continue;
    }
    if (mapping[j - 1] !== i - 1) start = null;
    if (cuts[i]) start = j;
    if (start !== null && cuts[i + 1]) {
      for (let k = start; k <= j; k++) safe[k] = mapping[k];
      start = null;
    }
  }
  return safe;
}
