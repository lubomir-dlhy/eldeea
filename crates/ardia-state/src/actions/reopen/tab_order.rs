use super::{HashMap, TabId};

pub(super) struct TabOrder<'a> {
    positions: HashMap<&'a TabId, usize>,
}

impl<'a> TabOrder<'a> {
    pub(super) fn new(snapshot: &'a [TabId]) -> Self {
        let mut positions = HashMap::with_capacity(snapshot.len());
        for (index, id) in snapshot.iter().enumerate() {
            positions.entry(id).or_insert(index);
        }
        Self { positions }
    }

    pub(super) fn position(&self, id: &TabId) -> Option<usize> {
        self.positions.get(id).copied()
    }

    pub(super) fn sort(&self, tabs: &mut [TabId]) {
        tabs.sort_by_key(|id| self.position(id).unwrap_or(usize::MAX));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::hint::black_box;
    use std::time::Instant;

    fn scan(snapshot: &[TabId], tabs: &mut [TabId]) {
        tabs.sort_by_key(|id| snapshot.iter().position(|t| t == id).unwrap_or(usize::MAX));
    }

    fn indexed(snapshot: &[TabId], tabs: &mut [TabId]) {
        TabOrder::new(snapshot).sort(tabs);
    }

    #[test]
    fn positions_and_stable_order_match_linear_search() {
        let ids = ["a", "b", "c", "extra-1", "extra-2"].map(TabId::new);
        for len in 0..=5 {
            for mut pattern in 0..3_usize.pow(len) {
                let snapshot: Vec<_> = (0..len)
                    .map(|_| {
                        let id = ids[pattern % 3].clone();
                        pattern /= 3;
                        id
                    })
                    .collect();
                let order = TabOrder::new(&snapshot);
                for id in &ids {
                    assert_eq!(order.position(id), snapshot.iter().position(|t| t == id));
                }
                let mut actual = [4, 2, 1, 3, 0, 1].map(|i| ids[i].clone());
                let mut expected = actual.clone();
                scan(&snapshot, &mut expected);
                order.sort(&mut actual);
                assert_eq!(actual, expected);
            }
        }
    }

    #[test]
    #[ignore = "run optimized with --ignored --nocapture"]
    fn benchmark_undo_order() {
        for (size, moved, repeats) in [
            (12, false, 5000),
            (500, false, 10),
            (1000, false, 4),
            (2000, false, 1),
            (2000, true, 1),
            (5000, false, 1),
        ] {
            let snapshot: Vec<_> = (0..size)
                .map(|i| TabId::new(format!("tab-{i:08}")))
                .collect();
            let mut input = snapshot.clone();
            if moved {
                input.rotate_left(1);
            }
            let measure = |sort: fn(&[TabId], &mut [TabId])| {
                let mut batch = vec![input.clone(); repeats];
                let start = Instant::now();
                for tabs in &mut batch {
                    sort(black_box(&snapshot), black_box(tabs));
                }
                let ns = start.elapsed().as_nanos() / repeats as u128;
                assert!(batch.iter().all(|tabs| tabs == &snapshot));
                ns
            };
            let mut before = [0; 11];
            let mut after = [0; 11];
            for i in 0..11 {
                if i % 2 == 0 {
                    before[i] = measure(scan);
                    after[i] = measure(indexed);
                } else {
                    after[i] = measure(indexed);
                    before[i] = measure(scan);
                }
            }
            before.sort_unstable();
            after.sort_unstable();
            println!(
                "{size} moved={moved} scan={} ns indexed={} ns",
                before[5], after[5]
            );
        }
    }
}
