//! Splitting of messages that are too large for one send.
//!
//! Steam refuses a message above 512 KiB (`k_cbMaxSteamNetworkingSocketsMessageSizeSend`) and the
//! send then fails; the proxy only logs that. Join-time `MapData` of an explored world, and a
//! large update after a teleport, can be bigger. A message that does not fit is cut into
//! fragments, each of them a message of its own, and put together again by the receiver before it
//! is decoded. The pieces are cut from the already compressed bytes, so the receiver decompresses
//! once, as it always did.

use std::time::{Duration, Instant};

use rustc_hash::FxHashMap;

use super::omni::OmniPeerId;

/// Largest message that is sent as it is. Steam's limit is 512 KiB; the margin covers the
/// framing that the transport adds.
pub(crate) const MAX_UNFRAGMENTED_LEN: usize = 480 * 1024;
/// Size of a fragment's payload. Smaller than the limit so that a fragment of an already
/// compressed message stays below it after being compressed and framed again.
pub(crate) const FRAGMENT_LEN: usize = 256 * 1024;
/// Most fragments of one message. With `FRAGMENT_LEN` this is the same 64 MiB cap that a whole
/// message has, so a peer cannot ask for more than that.
pub(crate) const MAX_FRAGMENTS: u32 = 256;
/// Most messages from one peer that may be waiting for their last fragment.
const MAX_IN_FLIGHT_PER_PEER: usize = 8;
/// How long a message may wait for its remaining fragments.
const REASSEMBLY_TTL: Duration = Duration::from_secs(60);

pub(crate) fn needs_split(len: usize) -> bool {
    len > MAX_UNFRAGMENTED_LEN
}

/// Cuts `data` into `(index, total, payload)` pieces of at most `FRAGMENT_LEN` bytes.
pub(crate) fn split(data: &[u8]) -> Vec<(u32, u32, &[u8])> {
    let total = data.len().div_ceil(FRAGMENT_LEN).max(1) as u32;
    data.chunks(FRAGMENT_LEN)
        .enumerate()
        .map(|(i, piece)| (i as u32, total, piece))
        .collect()
}

struct Partial {
    started: Instant,
    parts: Vec<Option<Vec<u8>>>,
    received: u32,
    bytes: usize,
}

/// Collects fragments until a message is complete.
#[derive(Default)]
pub(crate) struct Reassembler {
    in_flight: FxHashMap<(OmniPeerId, u64), Partial>,
}

impl Reassembler {
    /// Takes one fragment. Returns the whole message when this was the last missing piece.
    /// A fragment that cannot be right (an index outside the message, a different count than the
    /// earlier pieces gave, an oversized piece) is dropped, and takes its message with it.
    pub(crate) fn push(
        &mut self,
        src: OmniPeerId,
        id: u64,
        index: u32,
        total: u32,
        data: Vec<u8>,
        now: Instant,
    ) -> Option<Vec<u8>> {
        self.in_flight
            .retain(|_, p| now.duration_since(p.started) < REASSEMBLY_TTL);
        let key = (src, id);
        if total == 0 || total > MAX_FRAGMENTS || index >= total || data.len() > FRAGMENT_LEN {
            self.in_flight.remove(&key);
            return None;
        }
        if !self.in_flight.contains_key(&key)
            && self.in_flight.keys().filter(|(s, _)| *s == src).count() >= MAX_IN_FLIGHT_PER_PEER
        {
            return None;
        }
        let partial = self.in_flight.entry(key).or_insert_with(|| Partial {
            started: now,
            parts: vec![None; total as usize],
            received: 0,
            bytes: 0,
        });
        if partial.parts.len() != total as usize {
            self.in_flight.remove(&key);
            return None;
        }
        let slot = &mut partial.parts[index as usize];
        if slot.is_none() {
            partial.received += 1;
            partial.bytes += data.len();
            *slot = Some(data);
        }
        if partial.received < total {
            return None;
        }
        let partial = self.in_flight.remove(&key)?;
        let mut whole = Vec::with_capacity(partial.bytes);
        for part in partial.parts.into_iter().flatten() {
            whole.extend_from_slice(&part);
        }
        Some(whole)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample(len: usize) -> Vec<u8> {
        (0..len).map(|i| (i * 31 % 251) as u8).collect()
    }

    #[test]
    fn small_messages_are_not_split() {
        assert!(!needs_split(MAX_UNFRAGMENTED_LEN));
        assert!(needs_split(MAX_UNFRAGMENTED_LEN + 1));
    }

    #[test]
    fn split_pieces_fit_and_join_to_the_original() {
        let data = sample(FRAGMENT_LEN * 3 + 17);
        let pieces = split(&data);
        assert_eq!(pieces.len(), 4);
        assert!(
            pieces
                .iter()
                .all(|(_, total, p)| *total == 4 && p.len() <= FRAGMENT_LEN)
        );
        let joined: Vec<u8> = pieces
            .iter()
            .flat_map(|(_, _, p)| p.iter().copied())
            .collect();
        assert_eq!(joined, data);
    }

    #[test]
    fn reassembles_in_any_order_and_ignores_a_repeated_piece() {
        let data = sample(FRAGMENT_LEN * 2 + 5);
        let pieces = split(&data);
        let now = Instant::now();
        let src = OmniPeerId(1);
        let mut r = Reassembler::default();
        assert!(r.push(src, 9, 2, 3, pieces[2].2.to_vec(), now).is_none());
        assert!(r.push(src, 9, 0, 3, pieces[0].2.to_vec(), now).is_none());
        // A repeated piece does not count twice.
        assert!(r.push(src, 9, 0, 3, pieces[0].2.to_vec(), now).is_none());
        let whole = r.push(src, 9, 1, 3, pieces[1].2.to_vec(), now);
        assert_eq!(whole, Some(data));
        assert!(r.in_flight.is_empty());
    }

    #[test]
    fn messages_of_different_peers_with_the_same_id_stay_apart() {
        let now = Instant::now();
        let mut r = Reassembler::default();
        assert!(r.push(OmniPeerId(1), 4, 0, 2, vec![1], now).is_none());
        assert!(r.push(OmniPeerId(2), 4, 0, 2, vec![9], now).is_none());
        assert_eq!(
            r.push(OmniPeerId(2), 4, 1, 2, vec![8], now),
            Some(vec![9, 8])
        );
        assert_eq!(
            r.push(OmniPeerId(1), 4, 1, 2, vec![2], now),
            Some(vec![1, 2])
        );
    }

    #[test]
    fn bad_fragments_are_dropped() {
        let now = Instant::now();
        let src = OmniPeerId(1);
        let mut r = Reassembler::default();
        // Index outside the message, no pieces, too many pieces, an oversized piece.
        assert!(r.push(src, 1, 2, 2, vec![0], now).is_none());
        assert!(r.push(src, 1, 0, 0, vec![0], now).is_none());
        assert!(r.push(src, 1, 0, MAX_FRAGMENTS + 1, vec![0], now).is_none());
        assert!(
            r.push(src, 1, 0, 2, vec![0; FRAGMENT_LEN + 1], now)
                .is_none()
        );
        assert!(r.in_flight.is_empty());
        // The piece count changing in the middle of a message drops that message.
        assert!(r.push(src, 2, 0, 3, vec![0], now).is_none());
        assert!(r.push(src, 2, 1, 4, vec![0], now).is_none());
        assert!(r.in_flight.is_empty());
    }

    #[test]
    fn stale_messages_expire_and_the_number_in_flight_is_capped() {
        let start = Instant::now();
        let src = OmniPeerId(1);
        let mut r = Reassembler::default();
        for id in 0..MAX_IN_FLIGHT_PER_PEER as u64 {
            assert!(r.push(src, id, 0, 2, vec![0], start).is_none());
        }
        // One more message of that peer is refused...
        assert!(r.push(src, 100, 0, 2, vec![0], start).is_none());
        assert_eq!(r.in_flight.len(), MAX_IN_FLIGHT_PER_PEER);
        // ...until the old ones have expired.
        let later = start + REASSEMBLY_TTL + Duration::from_secs(1);
        assert!(r.push(src, 100, 0, 2, vec![0], later).is_none());
        assert_eq!(r.in_flight.len(), 1);
    }
}
