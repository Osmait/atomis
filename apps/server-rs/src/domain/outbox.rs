//! A connection's queue of events for its socket.
//!
//! Whatever is sent here waits until the socket takes it, and a slow socket
//! takes it slowly: a run can produce 16 MiB of probe values and a stream
//! of output faster than a tablet on a weak network reads them, run after
//! run. So output and probe values — the bulk, and what a person can do
//! without — share a byte budget per connection. Past it they are dropped,
//! newest first, until the socket has caught up to half of it; the next
//! event kept says how many went. Everything else (run states, results,
//! document acknowledgements, errors) always goes through, and sending
//! never waits: the runner feeding this must not be held up by a socket.

use std::sync::{Arc, Mutex, PoisonError};

use tokio::sync::mpsc;

use crate::protocol::ServerEvent;

/// How many bytes of output and probe values may wait for one socket:
/// about two runs at their probe caps (16 MiB of records each, more once
/// sent as JSON). A socket that keeps up never comes near it.
pub const MAX_DROPPABLE_BYTES: usize = 64 * 1024 * 1024;

pub fn channel() -> (Outbox, OutboxReceiver) {
    channel_with_limit(MAX_DROPPABLE_BYTES)
}

pub(crate) fn channel_with_limit(limit: usize) -> (Outbox, OutboxReceiver) {
    let (tx, rx) = mpsc::unbounded_channel();
    let shared = Arc::new(Shared { budget: Mutex::new(Budget::default()), limit });
    (Outbox { tx, shared: Arc::clone(&shared) }, OutboxReceiver { rx, shared })
}

#[derive(Default)]
struct Budget {
    /// Bytes of output and probe values sent and not yet received.
    queued: usize,
    /// Dropping until `queued` is down to half the limit, so a socket that
    /// is behind gets a gap and one notice, not every other event and a
    /// notice between each.
    dropping: bool,
    /// Dropped since the last notice.
    dropped: u64,
}

struct Shared {
    budget: Mutex<Budget>,
    limit: usize,
}

impl Shared {
    fn budget(&self) -> std::sync::MutexGuard<'_, Budget> {
        self.budget.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

struct Queued {
    event: ServerEvent,
    /// Counted against the budget: zero for an event that is never dropped.
    bytes: usize,
}

/// The receiver is gone: the connection has closed.
#[derive(Debug)]
pub struct Closed;

#[derive(Clone)]
pub struct Outbox {
    tx: mpsc::UnboundedSender<Queued>,
    shared: Arc<Shared>,
}

impl Outbox {
    /// Whether the receiver is gone.
    pub fn is_closed(&self) -> bool {
        self.tx.is_closed()
    }

    /// Queues `event`, or drops it if it is output or a probe value and
    /// the socket is too far behind. `Err` only once the receiver is gone.
    pub fn send(&self, event: ServerEvent) -> Result<(), Closed> {
        let bytes = droppable_bytes(&event);
        // Held across the sends: a notice must land where its gap is, not
        // after another sender's event.
        let mut budget = self.shared.budget();
        if let Some(bytes) = bytes {
            // The byte bound always holds; while dropping, the queue must
            // also be down to half the limit before anything is kept again.
            let behind = budget.queued + bytes > self.shared.limit
                || (budget.dropping && budget.queued > self.shared.limit / 2);
            if behind {
                if self.tx.is_closed() {
                    return Err(Closed);
                }
                budget.dropping = true;
                budget.dropped += 1;
                return Ok(());
            }
            budget.dropping = false;
        }
        if budget.dropped > 0 {
            let notice = dropped_notice(budget.dropped);
            budget.dropped = 0;
            if self.tx.send(Queued { event: notice, bytes: 0 }).is_err() {
                return Err(Closed);
            }
        }
        let bytes = bytes.unwrap_or(0);
        self.tx.send(Queued { event, bytes }).map_err(|_| Closed)?;
        budget.queued += bytes;
        Ok(())
    }
}

pub struct OutboxReceiver {
    rx: mpsc::UnboundedReceiver<Queued>,
    shared: Arc<Shared>,
}

impl OutboxReceiver {
    /// The next event, `None` once every sender is gone and nothing is left.
    pub async fn recv(&mut self) -> Option<ServerEvent> {
        let queued = self.rx.recv().await?;
        Some(self.taken(queued))
    }

    #[cfg(test)]
    pub(crate) fn try_recv(&mut self) -> Result<ServerEvent, mpsc::error::TryRecvError> {
        let queued = self.rx.try_recv()?;
        Ok(self.taken(queued))
    }

    /// Bytes of output and probe values waiting.
    #[cfg(test)]
    pub(crate) fn queued_bytes(&self) -> usize {
        self.shared.budget().queued
    }

    fn taken(&self, queued: Queued) -> ServerEvent {
        if queued.bytes > 0 {
            let mut budget = self.shared.budget();
            budget.queued = budget.queued.saturating_sub(queued.bytes);
        }
        queued.event
    }
}

/// The size `event` counts for, if it is one that may be dropped: its JSON
/// on the wire, counted without building it.
fn droppable_bytes(event: &ServerEvent) -> Option<usize> {
    if !matches!(event, ServerEvent::Output { .. } | ServerEvent::ProbeValue { .. }) {
        return None;
    }
    struct Count(usize);
    impl std::io::Write for Count {
        fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
            self.0 += bytes.len();
            Ok(bytes.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }
    let mut count = Count(0);
    // Never at least one byte: an event of size zero would never count.
    let _ = serde_json::to_writer(&mut count, event);
    Some(count.0.max(1))
}

fn dropped_notice(dropped: u64) -> ServerEvent {
    ServerEvent::ServerError {
        recoverable: true,
        message: format!(
            "The connection fell behind: {dropped} output and inline-value event{} {} not shown",
            if dropped == 1 { "" } else { "s" },
            if dropped == 1 { "was" } else { "were" },
        ),
        details: None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn output(chunk: &str) -> ServerEvent {
        ServerEvent::Output {
            document_version: 1,
            run_id: "run".into(),
            stream: crate::protocol::Stream::Stdout,
            category: crate::protocol::OutputCategory::Program,
            chunk: chunk.into(),
            source_location: None,
        }
    }

    fn saved(version: u64) -> ServerEvent {
        ServerEvent::DocumentSaved { document_version: version }
    }

    fn drain(rx: &mut OutboxReceiver) -> Vec<ServerEvent> {
        std::iter::from_fn(|| rx.try_recv().ok()).collect()
    }

    fn chunks(events: &[ServerEvent]) -> Vec<String> {
        events
            .iter()
            .map(|event| match event {
                ServerEvent::Output { chunk, .. } => chunk.clone(),
                ServerEvent::ServerError { message, .. } => format!("notice: {message}"),
                ServerEvent::DocumentSaved { document_version } => format!("saved {document_version}"),
                other => panic!("unexpected {other:?}"),
            })
            .collect()
    }

    #[test]
    fn an_event_bigger_than_the_whole_budget_is_never_queued() {
        let (tx, mut rx) = channel_with_limit(1);
        tx.send(output("x")).expect("sent");
        tx.send(output("x")).expect("sent");
        assert_eq!(rx.queued_bytes(), 0);
        assert!(drain(&mut rx).is_empty());
    }

    #[test]
    fn past_the_budget_output_is_dropped_and_the_gap_is_announced_once() {
        let one = droppable_bytes(&output("aaaa")).expect("output is droppable");
        let (tx, mut rx) = channel_with_limit(one * 3);
        for chunk in ["aaaa", "bbbb", "cccc", "dddd", "eeee"] {
            tx.send(output(chunk)).expect("sent");
        }
        assert_eq!(rx.queued_bytes(), one * 3);
        // Control events are never dropped, however far behind.
        tx.send(saved(2)).expect("sent");
        let events = drain(&mut rx);
        assert_eq!(
            chunks(&events),
            [
                "aaaa",
                "bbbb",
                "cccc",
                "notice: The connection fell behind: 2 output and inline-value events were not shown",
                "saved 2",
            ]
        );
        assert_eq!(rx.queued_bytes(), 0);
        // Caught up: output is kept again.
        tx.send(output("ffff")).expect("sent");
        assert_eq!(chunks(&drain(&mut rx)), ["ffff"]);
    }

    #[test]
    fn a_socket_behind_gets_one_gap_until_it_has_caught_up_halfway() {
        let one = droppable_bytes(&output("aaaa")).expect("output is droppable");
        let (tx, mut rx) = channel_with_limit(one * 4);
        for _ in 0..4 {
            tx.send(output("full")).expect("sent");
        }
        tx.send(output("drop")).expect("sent");
        // One read frees room for one, but the socket is still behind.
        assert!(rx.try_recv().is_ok());
        tx.send(output("drop")).expect("sent");
        // Half the budget read: kept again, after the notice.
        assert!(rx.try_recv().is_ok());
        tx.send(output("kept")).expect("sent");
        assert_eq!(
            chunks(&drain(&mut rx)),
            [
                "full",
                "full",
                "notice: The connection fell behind: 2 output and inline-value events were not shown",
                "kept",
            ]
        );
    }

    #[test]
    fn control_events_are_never_dropped() {
        let (tx, mut rx) = channel_with_limit(1);
        for version in 0..10_000 {
            tx.send(saved(version)).expect("sent");
        }
        assert_eq!(drain(&mut rx).len(), 10_000);
    }

    #[test]
    fn a_send_after_the_receiver_is_gone_fails() {
        let (tx, rx) = channel_with_limit(1);
        drop(rx);
        assert!(tx.send(saved(1)).is_err());
        assert!(tx.send(output("x")).is_err());
    }
}
