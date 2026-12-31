import assert from "node:assert/strict";
import { bookmarksAdapter } from "../src/companion/adapters.ts";
import { emptyScope } from "../src/scopeState.ts";

const baseline = process.argv[2] ? (await import(process.argv[2])).bookmarksAdapter : null;
const median = (times) => times.sort((a, b) => a - b)[Math.floor(times.length / 2)];

for (const [siblings, adds, repeats] of [[12, 1, 1000], [10000, 1, 1], [10000, 250, 1], [100000, 250, 1]]) {
  const state = emptyScope();
  for (let i = 0; i < siblings; i++) {
    const pos = `V${String(i).padStart(6, "0")}V`;
    state.records[`bm:${i}`] = { h: "1", o: ["mac", 1], v: { k: "f", p: "other", t: String(i), a: 1, pos } };
  }
  const measure = (factory) => {
    const batches = Array.from({ length: repeats }, () => Array.from({ length: adds }, (_, i) => ({
      scope: "s", op: "add", key: `new-${i}`, value: { k: "u", p: "other", t: String(i), u: `https://test.example/${i}`, a: 2 },
    })));
    let index = 0;
    const adapter = factory({ scope: "s", state, ops: () => batches[index++], drop: () => {} });
    const absent = () => undefined;
    const start = performance.now();
    for (let i = 0; i < repeats; i++) adapter.extract(absent, absent, 2, absent, absent, absent, absent);
    const ms = (performance.now() - start) / repeats;
    const positions = batches.at(-1).map((o) => o.value.pos);
    assert.ok(positions.every((p, i) => p && (!i || p > positions[i - 1])));
    return { ms, positions };
  };
  const factories = baseline && siblings <= 10000 ? [baseline, bookmarksAdapter] : [bookmarksAdapter];
  const times = factories.map(() => []);
  for (let round = -2; round < 9; round++) {
    const results = (round % 2 ? [...factories].reverse() : factories).map(measure);
    if (round % 2) results.reverse();
    assert.deepEqual(results[0].positions, results.at(-1).positions);
    if (round >= 0) results.forEach(({ ms }, i) => times[i].push(ms));
  }
  console.log({ siblings, adds, medianMs: times.map(median) });
}
