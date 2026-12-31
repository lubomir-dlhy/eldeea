import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { stripTypeScriptTypes } from "node:module";
import { POSITION_STEP } from "../src/state/tabs/tabModels.ts";
import { closeAllTabs, emptyTabs, launchTabs, openTab, reopenLastClosed, restoreArchived } from "../src/state/tabs/tabsState.ts";

const base = process.argv[2] ?? "origin/main";
const source = execFileSync("git", ["show", `${base}:apps/phone/src/state/tabs/tabsState.ts`], { encoding: "utf8", cwd: new URL(".", import.meta.url) });
const location = new URL("../src/state/tabs/", import.meta.url);
const js = stripTypeScriptTypes(source).replace(/from "(\.[^"]+)"/g, (_, path) => `from "${new URL(path, location)}"`);
const before = (await import(`data:text/javascript;base64,${Buffer.from(js).toString("base64")}`)).reopenLastClosed;

const template = openTab(emptyTabs(), { url: "https://example.invalid/", origin: "typed", isPrivate: false }, 0, "template").tab;
const tab = (i) => ({ ...template, id: `test-tab-${String(i).padStart(6, "0")}`, position: i * POSITION_STEP, lastActive: i });

function fixture(count, prior) {
  const open = Array.from({ length: count }, (_, i) => tab(i));
  const archive = Array.from({ length: prior }, (_, i) => ({ ...tab(count + i), archivedAt: 9000 }));
  return closeAllTabs({ ...launchTabs(open, prior), archive }, 10000).data;
}

function identities(input, { change, reopened }) {
  const refs = new Map();
  const index = (value) => {
    if (!refs.has(value)) refs.set(value, refs.size);
    return refs.get(value);
  };
  return [input.open, input.archive, input.privates, input.undo.flatMap((group) => group.tabs.map((entry) => entry.tab)),
    change.data.open, change.data.archive, change.data.privates, change.put, reopened].map((rows) => [index(rows), rows?.map(index)]);
}

function compare(data, only) {
  const original = structuredClone(data);
  const expected = before(original, 11000, only);
  const actual = reopenLastClosed(data, 11000, only);
  assert.deepEqual(actual, expected);
  assert.deepEqual(identities(data, actual), identities(original, expected));
  assert.deepEqual(data, original);
}

for (let i = 0; i < 32; i++) {
  const spaces = { current: "home", defaultId: "home", known: ["home", "work"] };
  const open = Array.from({ length: 24 }, (_, j) => ({ ...tab(j), profileSyncId: j % 3 ? "home" : "work" }));
  const closed = closeAllTabs({ ...launchTabs(open, 0), spaces, archive: [] }, 10000);
  const data = restoreArchived(closed.data, closed.put[i % 16], 10500).data;
  data.archive = data.archive.filter((_, j) => (j + i) % 3);
  data.open.push({ ...tab(100), position: data.open.at(-1).position + POSITION_STEP });
  data.spaces = { ...spaces, current: i % 2 ? "work" : "home" };
  compare(data, data.closeSerial);
  compare(data, data.closeSerial - 1);
  const group = data.undo.at(-1);
  const first = group.tabs[(i + 1) % 16];
  group.tabs.push({ ...first, tab: { ...first.tab, position: -100, title: "duplicate" } });
  data.archive.push({ ...data.archive[0], title: "duplicate archive row" });
  compare(data);
  data.archive = null;
  compare(data);
  data.open.reverse();
  compare(data);
}

for (let i = 1; i <= 96; i++) {
  const data = fixture(i, 12);
  data.open = data.archive.slice(0, i).filter((_, j) => j % 4 === i % 4).map((t) => ({ ...t, archivedAt: null }));
  data.open.push({ ...tab(500), position: i * POSITION_STEP });
  data.selectedId = data.open.at(0).id;
  data.archive = i % 3 === 0 ? null : data.archive.filter((_, j) => j % 4 !== i % 4 && j % 5).map((t) => ({ ...t, title: "updated", position: -1 }));
  data.undo[0].tabs.forEach(({ tab }, j) => {
    tab.position = (j % 7) * POSITION_STEP;
    tab.lastActive = j % 3;
  });
  compare(data);
  const restored = reopenLastClosed(data, 11000).change.data;
  compare({ ...restored, undo: data.undo });
}

function time(fn, data, runs) {
  const start = performance.now();
  for (let i = 0; i < runs; i++) fn(data, 11000);
  return (performance.now() - start) / runs;
}

const median = (values) => values.sort((a, b) => a - b)[Math.floor(values.length / 2)];
function measure(label, data, runs = 1) {
  compare(data);
  const old = [], current = [];
  for (let i = -4; i < 15; i++) {
    const pair = i % 2 ? [[before, old], [reopenLastClosed, current]] : [[reopenLastClosed, current], [before, old]];
    for (const [fn, samples] of pair) {
      const ms = time(fn, data, runs);
      if (i >= 0) samples.push(ms);
    }
  }
  console.log(label, median(old).toFixed(4), median(current).toFixed(4), (median(old) / median(current)).toFixed(2) + "x");
}

console.log(process.version, base, "before ms / after ms / speedup");
measure("1+1999", fixture(1, 1999), 100);
measure("8+8", fixture(8, 8), 500);
measure("500+1500", fixture(500, 1500));
measure("1000+1000", fixture(1000, 1000));
measure("4000+4000", fixture(4000, 4000));
const adverse = fixture(1000, 1000);
adverse.open = Array.from({ length: 1000 }, (_, i) => ({ ...tab(i + 2000), position: i * POSITION_STEP }));
adverse.archive = adverse.archive.filter((_, i) => i % 2);
measure("1000 collisions, half loaded", adverse);
