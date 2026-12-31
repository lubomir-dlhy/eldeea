import assert from "node:assert/strict";
import { test } from "node:test";
import { assignPositions } from "../order.ts";
import { emptyScope } from "../scopeState.ts";
import { bookmarksAdapter, type BookmarkOp } from "./adapters.ts";

test("queued bookmarks match sequential appends across malformed anchors, mixed operations and retries", async () => {
  const anchors = ["", "A", "A0", "!", "z", "z!", "zzzz", "5"];
  for (const first of anchors) for (const second of anchors) {
    const state = emptyScope();
    const put = (key: string, v: unknown) => {
      state.records[`bm:${key}`] = { h: "1", o: ["mac", 1], v };
    };
    put("folder", { p: "other", pos: first });
    put("sibling", { p: "other", pos: second });
    put("child", { p: "folder", pos: "zzzzzz" });
    put("invalid", { p: "other", pos: 123 });
    put("gone", null);
    const add = (key: string, pos?: string, scope = "s"): BookmarkOp => ({
      scope, key, op: "add", value: { p: "other", k: "f", a: 2, t: key, pos },
    });
    const ops: BookmarkOp[] = [
      add("one"), add("gone"), add("foreign", undefined, "elsewhere"), add("saved", "zzzzzzzz"),
      { scope: "s", op: "remove", key: "folder" }, add("child"), add("two"), add("two"), add("last"),
    ];
    const expected = structuredClone(ops);
    const positions = [first, second].sort();
    for (const o of expected) {
      if (o.scope !== "s" || o.op !== "add" || o.value.pos !== undefined) continue;
      o.value.pos = assignPositions([...positions, undefined]).at(-1)!;
      positions.push(o.value.pos);
    }
    const drops: string[][] = [];
    const adapter = bookmarksAdapter({ scope: "s", state, ops: () => ops, drop: (_, keys) => drops.push([...keys]) });
    const lookup = (key: string) => state.records[key]?.v;
    const extract = () => adapter.extract(lookup, () => false, 2, () => false, lookup, () => undefined, () => undefined);
    const result = await extract();
    assert.ok(result);
    assert.deepEqual(ops, expected);
    assert.deepEqual([...result.values.keys()], ["bm:one", "bm:saved", "bm:two", "bm:last"]);
    assert.equal(result.ignore?.("bm:child"), false);
    assert.equal(result.ignore?.("bm:folder"), false);
    assert.equal(result.ignore?.("bm:foreign"), true);
    assert.deepEqual(drops, [["gone"]]);
    put("new", { p: "other", pos: "zzzzzzzzzz" });
    put("one", structuredClone(result.values.get("bm:one")));
    const retry = await extract();
    assert.deepEqual(ops, expected);
    assert.deepEqual(drops[1], ["one", "gone"]);
    assert.ok(retry);
    assert.deepEqual([...retry.values.keys()], ["bm:saved", "bm:two", "bm:last"]);
    retry.published?.(new Set(["bm:two"]));
    assert.deepEqual(drops[2], ["two"]);
  }
});
