//! S3 Checksum support utilities

use actix_web::HttpRequest;
use base64::{engine::general_purpose::STANDARD as B64, Engine as _};
use sha2::{Sha256, Digest};
use sha1::Sha1;
use crc::{Crc, Algorithm};

const CRC_64_NVME_ALGO: Algorithm<u64> = Algorithm {
    width: 64,
    poly: 0xad93d23594c93659u64,
    init: 0xffffffffffffffffu64,
    refin: true,
    refout: true,
    xorout: 0xffffffffffffffffu64,
    check: 0xae8b14860a799888u64,
    residue: 0,
};

#[derive(Debug, Clone, PartialEq)]
pub enum ChecksumAlgorithm {
    Sha256,
    Crc32,
    Crc32c,
    Sha1,
    Crc64Nvme,
}

impl ChecksumAlgorithm {
    pub fn from_str(s: &str) -> Option<Self> {
        match s.to_uppercase().as_str() {
            "SHA256" => Some(Self::Sha256),
            "CRC32" => Some(Self::Crc32),
            "CRC32C" => Some(Self::Crc32c),
            "SHA1" => Some(Self::Sha1),
            "CRC64NVME" => Some(Self::Crc64Nvme),
            _ => None,
        }
    }

    pub fn as_str(&self) -> &'static str {
        match self {
            Self::Sha256 => "SHA256",
            Self::Crc32 => "CRC32",
            Self::Crc32c => "CRC32C",
            Self::Sha1 => "SHA1",
            Self::Crc64Nvme => "CRC64NVME",
        }
    }

    /// Header suffix for `x-amz-checksum-{suffix}`.
    pub fn header_suffix(&self) -> &'static str {
        match self {
            Self::Sha256 => "sha256",
            Self::Crc32 => "crc32",
            Self::Crc32c => "crc32c",
            Self::Sha1 => "sha1",
            Self::Crc64Nvme => "crc64nvme",
        }
    }

    /// Default ChecksumType for multipart uploads when not explicitly specified.
    /// COMPOSITE for SHA256/SHA1 (hash-based), FULL_OBJECT for CRC types.
    pub fn default_type(&self) -> &'static str {
        match self {
            Self::Sha256 | Self::Sha1 => "COMPOSITE",
            _ => "FULL_OBJECT",
        }
    }

    /// XML element name used in GetObjectAttributes Checksum element.
    pub fn response_key(&self) -> &'static str {
        match self {
            Self::Sha256 => "ChecksumSHA256",
            Self::Crc32 => "ChecksumCRC32",
            Self::Crc32c => "ChecksumCRC32C",
            Self::Sha1 => "ChecksumSHA1",
            Self::Crc64Nvme => "ChecksumCRC64NVME",
        }
    }
}

/// Parse checksum algorithm + value from request headers.
/// Returns (algo, client_provided_value) if both are present.
/// boto3/AWS SDK sends `x-amz-sdk-checksum-algorithm`; raw clients may send
/// `x-amz-checksum-algorithm`. We accept both.
pub fn parse_checksum_headers(req: &HttpRequest) -> Option<(ChecksumAlgorithm, String)> {
    let algo_str = req.headers().get("x-amz-sdk-checksum-algorithm")
        .or_else(|| req.headers().get("x-amz-checksum-algorithm"))
        .and_then(|v| v.to_str().ok())?;
    let algo = ChecksumAlgorithm::from_str(algo_str)?;
    let header_name = format!("x-amz-checksum-{}", algo.header_suffix());
    let value = req.headers().get(header_name.as_str())
        .and_then(|v| v.to_str().ok())?.to_string();
    Some((algo, value))
}

/// Extract only the algorithm name from request headers (without requiring a value header).
pub fn parse_checksum_algorithm(req: &HttpRequest) -> Option<ChecksumAlgorithm> {
    let algo_str = req.headers().get("x-amz-sdk-checksum-algorithm")
        .or_else(|| req.headers().get("x-amz-checksum-algorithm"))
        .and_then(|v| v.to_str().ok())?;
    ChecksumAlgorithm::from_str(algo_str)
}

/// Compute checksum of data, return base64-encoded string.
pub fn compute_checksum(algo: &ChecksumAlgorithm, data: &[u8]) -> String {
    match algo {
        ChecksumAlgorithm::Sha256 => {
            let hash = Sha256::digest(data);
            B64.encode(hash)
        }
        ChecksumAlgorithm::Sha1 => {
            let hash = Sha1::digest(data);
            B64.encode(hash)
        }
        ChecksumAlgorithm::Crc32 => {
            let crc = crc32fast::hash(data);
            B64.encode(crc.to_be_bytes())
        }
        // The `crc32c` crate uses the SSE4.2 `crc32` instruction (and ARM's
        // CRC extension) when the CPU has it. The `crc` crate's default reads
        // one table entry per byte: 47 times slower on GCP n2, where it took
        // 30% of a 1 MB PUT's CPU.
        ChecksumAlgorithm::Crc32c => B64.encode(crc32c::crc32c(data).to_be_bytes()),
        ChecksumAlgorithm::Crc64Nvme => {
            let crc = Crc::<u64>::new(&CRC_64_NVME_ALGO);
            B64.encode(crc.checksum(data).to_be_bytes())
        }
    }
}

/// Verify client-provided base64 checksum against computed. Returns true if match.
pub fn verify_checksum(algo: &ChecksumAlgorithm, data: &[u8], expected_b64: &str) -> bool {
    compute_checksum(algo, data) == expected_b64
}

/// Compute COMPOSITE checksum (for SHA256/SHA1):
/// hash(concat(base64_decode(part1_cksum), base64_decode(part2_cksum), ...))
/// Returns "base64(hash(...))-N"
pub fn compute_composite_checksum(algo: &ChecksumAlgorithm, part_checksums: &[String]) -> String {
    let mut combined = Vec::new();
    for cksum in part_checksums {
        if let Ok(decoded) = B64.decode(cksum.trim()) {
            combined.extend_from_slice(&decoded);
        }
    }
    let hash_b64 = compute_checksum(algo, &combined);
    format!("{}-{}", hash_b64, part_checksums.len())
}


#[cfg(test)]
mod tests {
    use super::*;

    /// The CRC-32C check value from the catalogue of parametrised CRCs, and
    /// the empty body.
    #[test]
    fn crc32c_matches_the_known_values() {
        assert_eq!(compute_checksum(&ChecksumAlgorithm::Crc32c, b"123456789"), B64.encode(0xE306_9283u32.to_be_bytes()));
        assert_eq!(compute_checksum(&ChecksumAlgorithm::Crc32c, b""), "AAAAAA==");
    }

    /// Same values as the table-driven `crc` crate the server used before,
    /// at every length up to 4 KB plus 1 MB, and at unaligned starts, so the
    /// vector paths and their tails are all covered.
    #[test]
    fn crc32c_matches_the_previous_implementation() {
        let old = Crc::<u32>::new(&crc::CRC_32_ISCSI);
        let data: Vec<u8> = (0..(1usize << 20) + 64).map(|i| (i.wrapping_mul(2_654_435_761) >> 13) as u8).collect();
        let mut cases: Vec<(usize, usize)> = (0..=4096).map(|n| (0, n)).collect();
        cases.extend((1..64).map(|o| (o, 4096 + o)));
        cases.push((0, 1 << 20));
        cases.push((7, 1 << 20));
        for (start, len) in cases {
            let d = &data[start..start + len];
            assert_eq!(compute_checksum(&ChecksumAlgorithm::Crc32c, d), B64.encode(old.checksum(d).to_be_bytes()), "start {start}, len {len}");
        }
    }
}
