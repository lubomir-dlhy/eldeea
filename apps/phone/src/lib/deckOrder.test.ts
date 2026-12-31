import assert from "node:assert/strict";
import test from "node:test";
import { referenceDeckOrder } from "../../test/deckOrderReference.ts";
import { mergeDeckOrder } from "./deckGeometry.ts";

test("deck merge matches sequential insertion across reorders, removals and repeated IDs", () => {
  const orders: string[][] = [[]];
  for (const order of orders) {
    if (order.length < 4) {
      for (const id of ["", "a", "b", "c"]) orders.push([...order, id]);
    }
    Object.freeze(order);
  }
  for (const shown of orders) {
    for (const live of orders) {
      const result = mergeDeckOrder(shown, live);
      assert.deepEqual(result, referenceDeckOrder(shown, live));
      assert.notEqual(result, shown);
      assert.notEqual(result, live);
    }
  }
});

test("delayed search results and skipped updates reconcile against the last displayed order", () => {
  const live = Array.from({ length: 64 }, (_, i) => String(i));
  const filtered = live.filter((_, i) => i % 7 === 0);
  const updated = ["new", ...live.slice(3), "last"];
  const frames = [filtered, [], live, filtered, updated, [], updated];
  for (const delivered of [[0, 1, 2, 3, 4, 5, 6], [0, 0, 3, 4, 6], [1, 4, 3, 6]]) {
    let shown = [...live].reverse();
    let expected = shown;
    for (const frame of delivered) {
      shown = mergeDeckOrder(shown, frames[frame]!);
      expected = referenceDeckOrder(expected, frames[frame]!);
      assert.deepEqual(shown, expected);
    }
  }
});

test("clearing a large search restores entire runs before their first surviving anchor", () => {
  const ids = Array.from({ length: 150000 }, (_, i) => String(i));
  assert.deepEqual(mergeDeckOrder([], ids), ids);
  const live = ["a", ...ids, "b", "tail"];
  assert.deepEqual(mergeDeckOrder(["b", "a", "b"], live), [...ids, "b", "a", "b", "tail"]);
});
