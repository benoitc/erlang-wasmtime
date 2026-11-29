//! Exports that take and return streams and futures, for
//! wasmtime_component_streams_SUITE.

wit_bindgen::generate!({
    world: "streams",
    async: ["-import:host#sync-feed", "all"],
    generate_all,
});

use exports::run::Guest;
use std::cell::RefCell;
use std::sync::atomic::{AtomicU32, Ordering};
use wasi::clocks::monotonic_clock;
use wit_bindgen::rt::async_support::{FutureReader, StreamReader};

/// Chunks the guest has handed over to its streams' readers.
static WRITTEN: AtomicU32 = AtomicU32::new(0);

thread_local! {
    /// The stream `keep` was given.
    static KEPT: RefCell<Option<StreamReader<u8>>> = const { RefCell::new(None) };
}

struct Component;

/// Copies a stream into a new one, from a task that outlives the call.
macro_rules! echo {
    ($input:ident, $new:path) => {{
        let mut input = $input;
        let (mut tx, rx) = $new();
        wit_bindgen::spawn_local(async move {
            while let Some(item) = input.next().await {
                if tx.write_one(item).await.is_some() {
                    break;
                }
            }
        });
        rx
    }};
}

/// Waits for a value nobody will write.
async fn never() {
    let (tx, rx) = wit_future::new(|| 0u32);
    rx.await;
    drop(tx);
}

impl Guest for Component {
    async fn make_stream(byte: u8, chunks: u32, size: u32) -> StreamReader<u8> {
        let (mut tx, rx) = wit_stream::new();
        wit_bindgen::spawn_local(async move {
            for i in 0..chunks {
                let chunk = vec![byte.wrapping_add(i as u8); size as usize];
                if !tx.write_all(chunk).await.is_empty() {
                    break;
                }
                WRITTEN.fetch_add(1, Ordering::SeqCst);
            }
        });
        rx
    }

    async fn sum_stream(mut s: StreamReader<u8>) -> u32 {
        let mut total: u32 = 0;
        while let Some(b) = s.next().await {
            total = total.wrapping_add(b.into());
        }
        total
    }

    async fn echo(s: StreamReader<u8>) -> StreamReader<u8> {
        echo!(s, wit_stream::new)
    }

    async fn make_future(x: u32) -> FutureReader<u32> {
        let (tx, rx) = wit_future::new(|| 0);
        wit_bindgen::spawn_local(async move {
            let _ = tx.write(x.wrapping_add(1)).await;
        });
        rx
    }

    async fn read_future(f: FutureReader<u32>) -> u32 {
        f.await
    }

    async fn greet(name: FutureReader<String>) -> FutureReader<String> {
        let (tx, rx) = wit_future::new(String::new);
        wit_bindgen::spawn_local(async move {
            let greeting = format!("hello {}", name.await);
            let _ = tx.write(greeting).await;
        });
        rx
    }

    async fn echo_char(c: FutureReader<char>) -> FutureReader<char> {
        let (tx, rx) = wit_future::new(|| ' ');
        wit_bindgen::spawn_local(async move {
            let c = c.await;
            let _ = tx.write(c).await;
        });
        rx
    }

    async fn pass(s: StreamReader<u8>) -> StreamReader<u8> {
        s
    }

    async fn pass_strings(s: StreamReader<String>) -> StreamReader<String> {
        s
    }

    async fn pass_future(f: FutureReader<u32>) -> FutureReader<u32> {
        f
    }

    async fn ignore(s: StreamReader<u8>, f: FutureReader<u32>) -> u32 {
        drop((s, f));
        7
    }

    async fn keep(s: StreamReader<u8>) {
        KEPT.set(Some(s));
    }

    async fn read_kept() -> u32 {
        match KEPT.take() {
            Some(s) => Self::sum_stream(s).await,
            None => 0,
        }
    }

    async fn make_strings(n: u32, size: u32) -> StreamReader<String> {
        let (mut tx, rx) = wit_stream::new();
        wit_bindgen::spawn_local(async move {
            for i in 0..n {
                let item = format!("item {i}{}", ".".repeat(size as usize));
                if tx.write_one(item).await.is_some() {
                    break;
                }
            }
        });
        rx
    }

    async fn join(mut parts: StreamReader<String>) -> String {
        let mut all = String::new();
        while let Some(part) = parts.next().await {
            all.push_str(&part);
        }
        all
    }

    async fn echo_s64(s: StreamReader<i64>) -> StreamReader<i64> {
        echo!(s, wit_stream::new)
    }

    async fn echo_f64(s: StreamReader<f64>) -> StreamReader<f64> {
        echo!(s, wit_stream::new)
    }

    async fn echo_bools(s: StreamReader<bool>) -> StreamReader<bool> {
        echo!(s, wit_stream::new)
    }

    async fn pairs() -> StreamReader<(u32, u32)> {
        let (_tx, rx) = wit_stream::new();
        rx
    }

    async fn stuck() -> u32 {
        never().await;
        0
    }

    async fn stuck_stream() -> StreamReader<u8> {
        let (tx, rx) = wit_stream::new();
        wit_bindgen::spawn_local(async move {
            never().await;
            drop(tx);
        });
        rx
    }

    async fn trap_stream() -> StreamReader<u8> {
        let (mut tx, rx) = wit_stream::new();
        wit_bindgen::spawn_local(async move {
            tx.write_all(vec![1; 4]).await;
            std::process::abort();
        });
        rx
    }

    async fn slow_stream(ms: u32) -> StreamReader<u8> {
        let (mut tx, rx) = wit_stream::new();
        wit_bindgen::spawn_local(async move {
            tx.write_all(vec![1]).await;
            // a wait the instance can leave and come back to
            monotonic_clock::wait_for(u64::from(ms) * 1_000_000).await;
            tx.write_all(vec![2, 3]).await;
        });
        rx
    }

    async fn spin_stream() -> StreamReader<u8> {
        let (mut tx, rx) = wit_stream::new();
        wit_bindgen::spawn_local(async move {
            tx.write_all(vec![1]).await;
            loop {
                std::hint::black_box(&tx);
            }
        });
        rx
    }

    async fn sum_feed() -> u32 {
        Self::sum_stream(host::feed().await).await
    }

    async fn sum_sync_feed() -> u32 {
        Self::sum_stream(host::sync_feed()).await
    }

    async fn relay_feed() -> StreamReader<u8> {
        host::feed().await
    }

    async fn join_words() -> String {
        Self::join(host::words().await).await
    }

    async fn ask() -> u32 {
        host::answer().await.await
    }

    async fn relay_answer() -> FutureReader<u32> {
        host::answer().await
    }

    async fn drop_feed() {
        drop(host::feed().await);
    }

    async fn give(chunks: u32, size: u32) -> u32 {
        let stream = Self::make_stream(1, chunks, size).await;
        host::take(stream).await
    }

    async fn give_future(x: u32) -> u32 {
        let (tx, rx) = wit_future::new(|| 0);
        wit_bindgen::spawn_local(async move {
            let _ = tx.write(x).await;
        });
        host::check(rx).await
    }

    async fn written() -> u32 {
        WRITTEN.load(Ordering::SeqCst)
    }
}

export!(Component);
