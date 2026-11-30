//! Checks every [`Engine`] must pass, for each engine's own tests to call.
//!
//! The expected answers come from a sorted map that models each operation
//! as the trait documents it, not from another engine.

use crate::Engine;
use std::collections::BTreeMap;

/// Runs random puts, deletes, conditional writes, scans and floor lookups
/// on `e`, and requires the answer the documented semantics give after
/// every step. Keys share prefixes and include a multi-byte character and
/// 0x7f, so ordering and prefix bounds are exercised. `e` must start empty.
pub fn assert_ops_follow_the_contract(e: &impl Engine<u64>) {
    let mut m: BTreeMap<String, u64> = BTreeMap::new();
    let keys = ["a", "a/1", "a/2", "a/10", "ab", "b", "b/é", "b/\u{7f}", "c/x/y", "c/x", "c"];
    let prefixes = ["", "a", "a/", "b/", "c/x", "z"];
    let mut seed: u64 = 0x9e3779b97f4a7c15;
    let mut next = || {
        seed ^= seed << 13;
        seed ^= seed >> 7;
        seed ^= seed << 17;
        seed
    };
    let pairs = |it: &mut dyn Iterator<Item = (&String, &u64)>| it.map(|(k, v)| (k.clone(), *v)).collect::<Vec<_>>();
    for step in 0..4000 {
        let k = keys[(next() % keys.len() as u64) as usize];
        let v = next() % 100;
        match next() % 8 {
            0 | 1 => {
                e.put(k.into(), v).unwrap();
                m.insert(k.into(), v);
            }
            2 => {
                e.delete(k).unwrap();
                m.remove(k);
            }
            3 => {
                let limit = next() % 100;
                let got = e.put_if(k.into(), v, |c| if c.map_or(true, |c| *c < limit) { Ok(()) } else { Err(()) }).unwrap();
                let want = if m.get(k).map_or(true, |c| *c < limit) { Ok(m.insert(k.into(), v)) } else { Err(()) };
                assert_eq!(got, want, "put_if({k:?}) at step {step}");
            }
            4 => {
                let p = prefixes[(next() % prefixes.len() as u64) as usize];
                let got = e.scan_prefix(p, |k, v| Some((k.to_string(), *v)));
                let want = pairs(&mut m.iter().filter(|(k, _)| k.starts_with(p)));
                assert_eq!(got, want, "scan_prefix({p:?}) at step {step}");
            }
            5 => {
                let (lo, hi) = (keys[(next() % keys.len() as u64) as usize], keys[(next() % keys.len() as u64) as usize]);
                let after = if next() % 3 == 0 { None } else { Some(lo) };
                let got = e.scan_range(after, hi, |k, v| Some((k.to_string(), *v)));
                let want = pairs(&mut m.iter().filter(|(k, _)| after.map_or(true, |a| k.as_str() > a) && k.as_str() <= hi));
                assert_eq!(got, want, "scan_range({after:?}, {hi:?}) at step {step}");
            }
            6 => {
                let ks: Vec<String> = (0..3).map(|_| keys[(next() % keys.len() as u64) as usize].to_string()).collect();
                let limit = next() % 100;
                let got = e.delete_many_if(&ks, |_, v| *v >= limit).unwrap();
                let mut want = 0;
                for k in &ks {
                    if m.get(k).is_some_and(|v| *v < limit) {
                        m.remove(k);
                        want += 1;
                    }
                }
                assert_eq!(got, want, "delete_many_if({ks:?}) at step {step}");
            }
            _ => {
                let p = prefixes[(next() % prefixes.len() as u64) as usize];
                let even = next() % 2 == 0;
                let got = e.floor(p, k, |v| (*v % 2 == 0) == even);
                let want = m.range(..=k.to_string()).rev().find(|(mk, mv)| mk.starts_with(p) && (**mv % 2 == 0) == even).map(|(k, v)| (k.clone(), *v));
                assert_eq!(got, want, "floor({p:?}, {k:?}) at step {step}");
            }
        }
        assert_eq!(e.get(k), m.get(k).copied(), "get({k:?}) at step {step}");
    }
    assert_eq!(e.snapshot().into_iter().collect::<BTreeMap<_, _>>(), m, "snapshot");
}

/// Checks that `compact` loses no write made while it runs. Writers run
/// during a compaction, then the engine is reopened with `open` and must
/// hold exactly the final state. That holds however the writes and the
/// compaction interleave.
pub fn assert_compaction_keeps_concurrent_writes<E: Engine<u64>>(open: impl Fn() -> E) {
    let e = open();
    std::thread::scope(|sc| {
        for t in 0..8u64 {
            let e = &e;
            sc.spawn(move || {
                for i in (t..10_000u64).step_by(8) {
                    e.put(format!("k{}", i % 8_000), i).unwrap();
                }
            });
        }
    });
    std::thread::scope(|sc| {
        for t in 0..4u64 {
            let e = &e;
            sc.spawn(move || {
                for n in 0..500u64 {
                    let key = format!("k{}", (t * 7919 + n) % 10_000);
                    if n % 5 == 0 { e.delete(&key).unwrap() } else { e.put(key, 1_000_000 + n).unwrap() }
                }
            });
        }
        e.compact().unwrap();
    });
    let expected = e.snapshot();
    drop(e);
    assert_eq!(open().snapshot(), expected, "the reopened engine holds every write");
}
