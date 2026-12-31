# Deck search ordering

Run from the repository root with Node 26.15.1.

```sh
cd apps/phone
node --no-warnings --test src/lib/deck*.test.ts
node --no-warnings test/benchDeckOrder.ts
node --max-opt=0 --no-warnings test/benchDeckOrder.ts
```

The benchmark uses synthetic IDs starting at `test-tab-000000`. Clear models removing a search with no matches. Sparse restores the deck from every tenth tab in reverse order. Unchanged and append exercise ordinary updates. Each comparison checks the result against the original merge from f2743dac6f, then reports median milliseconds per call over nine interleaved pairs of batches. At 100,000 tabs it skips the cubic baseline. V8 string representation and warmup can substantially change baseline times.

For unique live IDs, each missing run belongs before the first displayed occurrence of the next retained ID. Runs with no successor go last. Grouping runs takes linear expected time and linear auxiliary space. A single arrival needs at most one successor lookup and one splice. Repeated live IDs keep sequential insertion because a later occurrence can refer to an earlier insertion. That fallback can still take cubic time.

The update test delays, repeats and drops snapshots by varying delivery order without timers. It checks reconciliation after each delivery, including stale results. It does not simulate React scheduling. The second benchmark limits V8 optimization. Neither run measures Hermes, rendering, memory pressure or frame delivery on older phones.
