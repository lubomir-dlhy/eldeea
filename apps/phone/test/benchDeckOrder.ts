import assert from "node:assert/strict";
import { mergeDeckOrder } from "../src/lib/deckGeometry.ts";
import { referenceDeckOrder } from "./deckOrderReference.ts";

function measure(merge: typeof mergeDeckOrder, shown: string[], live: string[], calls: number) {
  const start = performance.now();
  let length = 0;
  for (let i = 0; i < calls; i++) length += merge(shown, live).length;
  const elapsed = performance.now() - start;
  assert.equal(length, calls * live.length);
  return elapsed / calls;
}

function median(times: number[]) {
  return times.sort((a, b) => a - b)[Math.floor(times.length / 2)]!.toFixed(6);
}

function compare(label: string, shown: string[], live: string[], calls: number) {
  assert.deepEqual(mergeDeckOrder(shown, live), referenceDeckOrder(shown, live));
  const baseline = [];
  const current = [];
  for (let i = 0; i < 9; i++) {
    baseline.push(measure(referenceDeckOrder, shown, live, calls));
    current.push(measure(mergeDeckOrder, shown, live, calls));
  }
  console.log(label, live.length, median(baseline), median(current));
}

console.log("scenario tabs baseline_ms current_ms");
for (const size of [12, 100, 500, 800, 100000]) {
  const live = Array.from({ length: size }, (_, i) => `test-tab-${String(i).padStart(6, "0")}`);
  const sparse = live.filter((_, i) => i % 10 === 9).reverse();
  if (size === 100000) {
    for (const shown of [[], sparse]) {
      const times = Array.from({ length: 9 }, () => measure(mergeDeckOrder, shown, live, 1));
      console.log(shown.length ? "sparse" : "clear", size, "-", median(times));
    }
    continue;
  }
  const calls = size === 12 ? 10000 : size === 100 ? 20 : 1;
  compare("unchanged", live, live, Math.ceil(100000 / size));
  compare("append", live.slice(0, -1), live, Math.ceil(100000 / size));
  compare("sparse", sparse, live, calls);
  compare("clear", [], live, calls);
}
