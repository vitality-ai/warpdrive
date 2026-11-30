// Throughput of the hashes on the PUT path, as the server calls them and the alternatives, on this CPU.
use std::time::Instant;
fn bench(name: &str, size: usize, f: &dyn Fn(&[u8]) -> u64) {
    let data: Vec<u8> = (0..size).map(|i| (i * 31 % 251) as u8).collect();
    let iters = (512 << 20) / size; // 512 MB per measurement
    let mut sink = 0u64;
    for _ in 0..iters / 8 { sink ^= f(&data); } // warm up
    let t = Instant::now();
    for _ in 0..iters { sink ^= f(&data); }
    let s = t.elapsed().as_secs_f64();
    println!("{name},{size},{:.3},{:.0},{}", s * 1e6 / iters as f64, (size * iters) as f64 / s / 1e6, sink & 1);
}
fn main() {
    println!("hash,bytes,us_per_call,MB_per_s,_");
    for size in [4096usize, 1 << 20] {
        // What the server does: crc 3.4 with the default Table<1>, the Crc built on every call.
        bench("crc32c crc::Table<1> (server)", size, &|d| { let c = crc::Crc::<u32>::new(&crc::CRC_32_ISCSI); c.checksum(d) as u64 });
        bench("crc32c crc::Table<16>", size, &|d| { let c = crc::Crc::<u32, crc::Table<16>>::new(&crc::CRC_32_ISCSI); c.checksum(d) as u64 });
        bench("crc32c crate (SSE4.2)", size, &|d| crc32c::crc32c(d) as u64);
        bench("crc32 crc32fast (PCLMUL)", size, &|d| crc32fast::hash(d) as u64);
        bench("md5 0.7 (server)", size, &|d| md5::compute(d).0[0] as u64);
        bench("md-5 0.10 asm", size, &|d| { use md5_asm_crate::Digest; md5_asm_crate::Md5::digest(d)[0] as u64 });
        bench("sha256 sha2 0.10", size, &|d| { use sha2::Digest; sha2::Sha256::digest(d)[0] as u64 });
    }
    println!("sha_ni {}", std::is_x86_feature_detected!("sha"));
}
