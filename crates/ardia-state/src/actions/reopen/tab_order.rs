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

    fn scan(snapshot: &[TabId], tabs: &mut [TabId]) {
        tabs.sort_by_key(|id| snapshot.iter().position(|t| t == id).unwrap_or(usize::MAX));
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
}
