use rustc_hash::FxHashSet;
use shared::des::INTEREST_REQUEST_RADIUS;
use shared::{PeerId, des::InterestRequest};
pub(crate) struct InterestTracker {
    radius_hysteresis: f64,
    x: f64,
    y: f64,
    interested_peers: FxHashSet<PeerId>,
    added_any: Vec<PeerId>,
    lost_interest: Vec<PeerId>,
}

impl InterestTracker {
    pub(crate) fn new(radius_hysteresis: f64) -> Self {
        assert!(radius_hysteresis > 0.0);
        Self {
            radius_hysteresis,
            x: 0.0,
            y: 0.0,
            interested_peers: Default::default(),
            lost_interest: Vec::with_capacity(4),
            added_any: Vec::with_capacity(4),
        }
    }

    pub(crate) fn set_center(&mut self, x: f64, y: f64) {
        self.x = x;
        self.y = y;
    }

    pub(crate) fn handle_interest_request(&mut self, peer: PeerId, request: InterestRequest) {
        let rx = request.pos.x as f64;
        let ry = request.pos.y as f64;
        let radius = INTEREST_REQUEST_RADIUS;

        let dist_sq = (rx - self.x).powi(2) + (ry - self.y).powi(2);
        if dist_sq < (radius as f64).powi(2) && self.interested_peers.insert(peer) {
            self.added_any.push(peer);
        }

        if dist_sq > ((radius as f64) + self.radius_hysteresis).powi(2)
            && self.interested_peers.remove(&peer)
        {
            self.lost_interest.push(peer);
        }
    }

    pub(crate) fn got_any_new_interested(&mut self) -> Vec<PeerId> {
        std::mem::take(&mut self.added_any)
    }

    /// Hands over the queue the way `got_any_new_interested` does, rather than
    /// lending out a `Drain`: the caller sends a message per peer, and a `Drain`
    /// dropped on the first failed send would take every peer behind it with it.
    pub(crate) fn drain_lost_interest(&mut self) -> Vec<PeerId> {
        std::mem::take(&mut self.lost_interest)
    }

    /// Puts peers back in the queue that `got_any_new_interested` hands out, for the ones whose
    /// first message could not be sent. Only peers that are still interested, and not queued yet.
    pub(crate) fn requeue_new_interested(&mut self, peers: &[PeerId]) {
        for peer in peers {
            if self.interested_peers.contains(peer) && !self.added_any.contains(peer) {
                self.added_any.push(*peer);
            }
        }
    }

    pub(crate) fn remove_peer(&mut self, peer: PeerId) {
        self.interested_peers.remove(&peer);
        self.added_any.retain(|p| p != &peer);
        self.lost_interest.retain(|p| p != &peer);
    }

    pub(crate) fn iter_interested(&self) -> impl Iterator<Item = PeerId> + '_ {
        self.interested_peers.iter().copied()
    }

    pub(crate) fn contains(&self, peer_id: PeerId) -> bool {
        self.interested_peers.contains(&peer_id)
    }

    pub(crate) fn reset_interest_for(&mut self, source: PeerId) {
        // No need to count peer as "lost_interest" in this case.
        self.interested_peers.remove(&source);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use shared::{WorldPos, des::InterestRequest};

    fn request_at(tracker: &mut InterestTracker, peer: PeerId, x: i32, y: i32) {
        tracker.handle_interest_request(
            peer,
            InterestRequest {
                pos: WorldPos { x, y },
            },
        );
    }

    #[test]
    fn peers_whose_first_message_failed_are_handed_out_again() {
        let mut tracker = InterestTracker::new(100.0);
        tracker.set_center(0.0, 0.0);
        let (a, b) = (PeerId(1), PeerId(2));
        request_at(&mut tracker, a, 10, 10);
        request_at(&mut tracker, b, 20, 20);
        let first = tracker.got_any_new_interested();
        assert_eq!(first.len(), 2);
        assert!(tracker.got_any_new_interested().is_empty());

        // The send failed: both come back, once each, even if asked twice.
        tracker.requeue_new_interested(&first);
        tracker.requeue_new_interested(&first);
        let mut again = tracker.got_any_new_interested();
        again.sort_by_key(|p| p.0);
        assert_eq!(again, vec![a, b]);
    }

    #[test]
    fn a_peer_that_lost_interest_is_not_requeued() {
        let mut tracker = InterestTracker::new(100.0);
        tracker.set_center(0.0, 0.0);
        let a = PeerId(1);
        request_at(&mut tracker, a, 10, 10);
        let first = tracker.got_any_new_interested();
        // Far away, beyond the radius and the hysteresis: no longer interested.
        request_at(&mut tracker, a, 1_000_000, 0);
        assert!(!tracker.contains(a));
        tracker.requeue_new_interested(&first);
        assert!(tracker.got_any_new_interested().is_empty());
    }
}
