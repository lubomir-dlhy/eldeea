import assert from "node:assert/strict";
import test from "node:test";
import { closeAllTabs, deckOrder, deleteArchived, emptyTabs, launchTabs, openTab, reopenLastClosed, restoreArchived, selectTab, type TabsData } from "./tabsState.ts";
import { POSITION_STEP, type BrowserTab } from "./tabModels.ts";

test("undoing Close All puts the tabs back in the deck order they had, with the front card in front", () => {
  let data: TabsData = emptyTabs();
  const [a, b, c, d] = ["a", "b", "c", "d"].map((name, at) => {
    const made = openTab(data, { url: `https://${name}.example/`, origin: "typed", isPrivate: false }, at + 1, `T-${name}`);
    data = made.change.data;
    return made.tab;
  }) as [BrowserTab, BrowserTab, BrowserTab, BrowserTab];
  for (const [at, tab] of [d, a, c, b].entries()) data = selectTab(data, tab.id, 10 + at).data;
  const order = (shown: TabsData) => deckOrder(shown).map((tab) => tab.id);
  assert.deepEqual(order(data), [d.id, a.id, c.id, b.id]);

  const { change } = reopenLastClosed(closeAllTabs(data, 20).data, 30);

  assert.deepEqual(order(change.data), [d.id, a.id, c.id, b.id]);
  assert.equal(change.data.selectedId, b.id);
});

for (const manuallyRestored of ["b", "a"]) {
  test(`Close All Undo preserves deck order and selection after restoring ${manuallyRestored} from Archive`, () => {
    let data = emptyTabs();
    for (const [index, id] of ["a", "b", "c", "d"].entries()) {
      data = openTab(data, { url: `https://${id}.example/`, origin: "typed", isPrivate: false }, index + 1, id).change.data;
    }
    const order = ["d", "a", "c", "b"];
    for (const [index, id] of order.entries()) data = selectTab(data, id, 10 + index).data;
    assert.deepEqual(deckOrder(data).map((tab) => tab.id), order);
    const closed = closeAllTabs(data, 20);
    const archived = closed.put.find((tab) => tab.id === manuallyRestored)!;
    const restored = restoreArchived(closed.data, archived, 21);
    const { change, reopened } = reopenLastClosed(restored.data, 30);

    assert.deepEqual(deckOrder(change.data).map((tab) => tab.id), order);
    assert.equal(change.data.selectedId, "b");
    assert.equal(change.data.open.length, 4);
    assert.equal(change.data.archivedCount, 0);
    assert.equal(reopened.length, 3);
    assert.ok(reopened.every((tab) => tab.id !== manuallyRestored));
    const persisted = new Map([...closed.put, ...restored.put, ...change.put].map((tab) => [tab.id, tab]));
    assert.deepEqual(change.data.open, change.data.open.map((tab) => persisted.get(tab.id)));
    const relaunched = launchTabs([...persisted.values()], 0);
    assert.deepEqual(deckOrder(relaunched).map((tab) => tab.id), order);
    assert.equal(relaunched.selectedId, "b");
    assert.deepEqual(deckOrder(change.data).map((tab) => tab.lastActive), [27, 28, 29, 30]);
  });
}

test("Close All Undo selects the highest ranked survivor when the front tab was deleted and another was restored", () => {
  let data = emptyTabs();
  for (const [index, id] of ["a", "b", "c", "d"].entries()) {
    data = openTab(data, { url: `https://${id}.example/`, origin: "typed", isPrivate: false }, index + 1, id).change.data;
  }
  for (const [index, id] of ["d", "a", "c", "b"].entries()) data = selectTab(data, id, 10 + index).data;
  assert.deepEqual(deckOrder(data).map((tab) => tab.id), ["d", "a", "c", "b"]);
  assert.equal(data.selectedId, "b");
  const closed = closeAllTabs(data, 20);
  const deleted = deleteArchived(closed.data, ["b"]);
  const restored = restoreArchived(deleted.data, closed.put.find((tab) => tab.id === "c")!, 21);
  const { change, reopened } = reopenLastClosed(restored.data, 30);

  assert.deepEqual(deckOrder(change.data).map((tab) => tab.id), ["d", "a", "c"]);
  assert.equal(change.data.selectedId, "c");
  assert.deepEqual(deckOrder(change.data).map((tab) => tab.lastActive), [28, 29, 30]);
  assert.deepEqual(reopened.map((tab) => tab.id), ["a", "d"]);
  assert.equal(change.data.archivedCount, 0);
  const persisted = new Map(closed.put.map((tab) => [tab.id, tab]));
  for (const id of deleted.remove) persisted.delete(id);
  for (const tab of [...restored.put, ...change.put]) persisted.set(tab.id, tab);
  assert.deepEqual(change.data.open, change.data.open.map((tab) => persisted.get(tab.id)));
  const relaunched = launchTabs([...persisted.values()], 0);
  assert.deepEqual(deckOrder(relaunched).map((tab) => tab.id), ["d", "a", "c"]);
  assert.equal(relaunched.selectedId, "c");
  assert.deepEqual(deckOrder(relaunched).map((tab) => tab.lastActive), [28, 29, 30]);
});

test("Close All Undo advances the end after each clash with another Space and uses loaded archive edits", () => {
  const seed = openTab(emptyTabs(), { url: "https://example.invalid/", origin: "typed", isPrivate: false }, 0, "other").tab;
  const other = { ...seed, profileSyncId: "work" };
  const tabs = ["a", "b", "c"].map((id, i) => ({ ...seed, id, position: i * POSITION_STEP, lastActive: i + 1 }));
  const spaces = { current: "home", defaultId: "home", known: ["home", "work"] };
  const closed = closeAllTabs({ ...launchTabs([other, ...tabs], 7), spaces }, 10);
  const updated = { ...closed.put[1]!, title: "edited", position: -1 };
  const prior = { ...seed, id: "prior", archivedAt: 1 };
  for (const archive of [null, [updated, prior]]) {
    const { change, reopened } = reopenLastClosed({ ...closed.data, archive }, 20);
    assert.deepEqual(change.data.open.map((t) => t.id), ["other", "a", "b", "c"]);
    assert.deepEqual(reopened.map((t) => t.position), [POSITION_STEP, 2 * POSITION_STEP, 3 * POSITION_STEP]);
    assert.equal(reopened[1]!.title, archive ? "edited" : seed.title);
    assert.equal(change.data.archivedCount, 7);
    assert.deepEqual(change.data.archive, archive ? [prior] : null);
    assert.deepEqual(change.put.map((t) => t.id), ["c", "a", "b"]);
    assert.equal(change.data.selectedId, "c");
    reopened.forEach((tab, i) => assert.equal(tab, change.data.open[i + 1]));
  }
});

test("group undo keeps the first repeated snapshot and refreshes already open objects", () => {
  const first = openTab(emptyTabs(), { url: "https://example.invalid/", origin: "typed", isPrivate: false }, 1, "a").tab;
  const second = { ...first, id: "b", position: POSITION_STEP, lastActive: 2 };
  const closed = closeAllTabs(launchTabs([first, second], 0), 10).data;
  closed.undo[0]!.tabs.push({ tab: { ...first, position: 99, title: "later" }, wasSelected: false });
  const result = reopenLastClosed(closed, 20);
  assert.deepEqual(result.reopened.map((t) => t.position), [0, POSITION_STEP]);
  assert.equal(result.reopened[0]!.title, first.title);
  const restored = result.change.data.open;
  const archive = [{ ...first, id: "prior", archivedAt: 5 }];
  const again = reopenLastClosed({ ...closed, open: restored, archive, archivedCount: 1 }, 20);
  assert.deepEqual(again.reopened, []);
  assert.equal(again.change.data.archive, archive);
  assert.notEqual(again.change.data.open[0], restored[0]);
  assert.equal(again.change.put[1], again.change.data.open[0]);
});
