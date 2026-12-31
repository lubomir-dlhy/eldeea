use super::{DropSpot, Metrics, RowFrame, group_tail};

pub(super) fn resolve_top(
    frames: &[RowFrame],
    gap: Option<&DropSpot>,
    m: Metrics,
) -> impl Fn(&RowFrame, Option<&RowFrame>) -> f32 {
    enum Opening {
        Before(f32),
        After(f32),
        PinnedEnd,
    }

    let opening = match gap {
        Some(DropSpot::BeforeRow(t)) => frames
            .iter()
            .find(|f| &f.tab == t)
            .map(|f| Opening::Before(f.top)),
        Some(DropSpot::AfterRow(t)) => group_tail(frames, t).map(|f| Opening::After(f.top)),
        Some(DropSpot::PinnedEnd) => Some(Opening::PinnedEnd),
        _ => None,
    };
    let has_gap = gap.is_some();
    move |frame, source| {
        let opened = match opening {
            Some(Opening::Before(top)) => top <= frame.top,
            Some(Opening::After(top)) => top < frame.top,
            Some(Opening::PinnedEnd) => !frame.pinned_section,
            None => false,
        };
        let mut dy = if opened { m.pitch } else { 0.0 };
        if has_gap && source.is_some_and(|s| s.top < frame.top) {
            dy -= m.pitch;
        }
        frame.top + dy
    }
}
