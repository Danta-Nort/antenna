// SPDX-License-Identifier: AGPL-3.0-only
//! The PROXY protocol, version 2 (HAProxy's `proxy-protocol.txt`, §2.2), on connections from a front on the same host
//! (D-161).
//!
//! Behind a TCP pass-through on port 443 every connection reaches the loopback listener from `127.0.0.1`, so the
//! per-address limits of MAILBOX §4.7 would fall on one shared key and one client could use them up for everyone. The
//! front (`send-proxy-v2`) puts the client's address in a binary header before the TLS bytes. It is read here and used
//! only as the key of the in-memory rate limits; it is never logged or stored (§8.1, Q-M5 a). Only version 2 is
//! taken: its fixed binary layout leaves nothing to interpret, unlike the text form of version 1.
//!
//! The listener is loopback only (D-143), so only a process on this host can send the header. A connection that
//! should carry one and does not, or carries a malformed one, is closed before anything else is read.

use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};

use tokio::io::{AsyncRead, AsyncReadExt};

use crate::error::{Error, Result};

/// The 12 bytes every version 2 header starts with.
pub const SIGNATURE: [u8; 12] = *b"\r\n\r\n\0\r\nQUIT\n";

/// The fixed part: the signature, the version and command, the family and transport, the length of the rest.
pub const FIXED_LEN: usize = 16;

/// The most bytes taken after the fixed part. An address block is at most 216 bytes (two UNIX paths); the rest is
/// optional TLVs, which this server does not ask the front for. Larger is refused rather than read.
pub const MAX_REST: usize = 1024;

/// The command `PROXY`: the addresses are the client's.
const CMD_PROXY: u8 = 0x21;
/// The command `LOCAL`: the front's own connection (a health check); the addresses, if any, are ignored.
const CMD_LOCAL: u8 = 0x20;
/// TCP over IPv4.
const TCP4: u8 = 0x11;
/// TCP over IPv6.
const TCP6: u8 = 0x21;

/// Checks the fixed part and returns the length of the rest of the header.
pub fn rest_len(fixed: &[u8; FIXED_LEN]) -> Result<usize> {
    if fixed[..12] != SIGNATURE {
        return Err(Error::bad("proxy: no PROXY protocol v2 signature"));
    }
    if fixed[12] != CMD_PROXY && fixed[12] != CMD_LOCAL {
        return Err(Error::bad("proxy: not version 2, or an unknown command"));
    }
    let len = usize::from(u16::from_be_bytes([fixed[14], fixed[15]]));
    if len > MAX_REST {
        return Err(Error::bad("proxy: header too long"));
    }
    Ok(len)
}

/// The client's address from a whole header (the fixed part and the rest): `None` for `LOCAL`, which means the
/// connection's own address. A `PROXY` header must carry TCP over IPv4 or IPv6.
pub fn source(fixed: &[u8; FIXED_LEN], rest: &[u8]) -> Result<Option<SocketAddr>> {
    if rest.len() != rest_len(fixed)? {
        return Err(Error::bad("proxy: length mismatch"));
    }
    if fixed[12] == CMD_LOCAL {
        return Ok(None);
    }
    let (ip, port_at): (IpAddr, usize) = match fixed[13] {
        TCP4 if rest.len() >= 12 => {
            let o: [u8; 4] = rest[..4]
                .try_into()
                .map_err(|_| Error::bad("proxy: short IPv4 block"))?;
            (IpAddr::V4(Ipv4Addr::from(o)), 8)
        }
        TCP6 if rest.len() >= 36 => {
            let o: [u8; 16] = rest[..16]
                .try_into()
                .map_err(|_| Error::bad("proxy: short IPv6 block"))?;
            (IpAddr::V6(Ipv6Addr::from(o)), 32)
        }
        TCP4 | TCP6 => return Err(Error::bad("proxy: address block too short")),
        _ => return Err(Error::bad("proxy: not TCP over IPv4 or IPv6")),
    };
    let port = u16::from_be_bytes([rest[port_at], rest[port_at + 1]]);
    Ok(Some(SocketAddr::new(ip, port)))
}

/// Parses a header at the start of `bytes`: the client's address (`None` for `LOCAL`) and the header's length.
pub fn parse(bytes: &[u8]) -> Result<(Option<SocketAddr>, usize)> {
    let fixed: &[u8; FIXED_LEN] = bytes
        .get(..FIXED_LEN)
        .and_then(|b| b.try_into().ok())
        .ok_or_else(|| Error::bad("proxy: short header"))?;
    let len = rest_len(fixed)?;
    let rest = bytes
        .get(FIXED_LEN..FIXED_LEN + len)
        .ok_or_else(|| Error::bad("proxy: short header"))?;
    Ok((source(fixed, rest)?, FIXED_LEN + len))
}

/// Reads exactly one header from the start of a connection, and nothing after it (the TLS hello stays in the stream).
pub async fn read<S: AsyncRead + Unpin>(stream: &mut S) -> Result<Option<SocketAddr>> {
    let mut fixed = [0u8; FIXED_LEN];
    stream
        .read_exact(&mut fixed)
        .await
        .map_err(|_| Error::bad("proxy: connection closed in the header"))?;
    let mut rest = vec![0u8; rest_len(&fixed)?];
    stream
        .read_exact(&mut rest)
        .await
        .map_err(|_| Error::bad("proxy: connection closed in the header"))?;
    source(&fixed, &rest)
}

/// A version 2 `PROXY` header for TCP from `src` to `dst` (tests, and the fuzz seeds); both of one family.
pub fn header(src: SocketAddr, dst: SocketAddr) -> Vec<u8> {
    let mut h = SIGNATURE.to_vec();
    h.push(CMD_PROXY);
    match (src.ip(), dst.ip()) {
        (IpAddr::V4(s), IpAddr::V4(d)) => {
            h.push(TCP4);
            h.extend_from_slice(&12u16.to_be_bytes());
            h.extend_from_slice(&s.octets());
            h.extend_from_slice(&d.octets());
        }
        (s, d) => {
            let v6 = |ip: IpAddr| match ip {
                IpAddr::V4(v4) => v4.to_ipv6_mapped(),
                IpAddr::V6(v6) => v6,
            };
            h.push(TCP6);
            h.extend_from_slice(&36u16.to_be_bytes());
            h.extend_from_slice(&v6(s).octets());
            h.extend_from_slice(&v6(d).octets());
        }
    }
    h.extend_from_slice(&src.port().to_be_bytes());
    h.extend_from_slice(&dst.port().to_be_bytes());
    h
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_client_address_comes_from_a_v4_and_a_v6_header() {
        let src: SocketAddr = "203.0.113.77:50123".parse().unwrap();
        let dst: SocketAddr = "198.51.100.1:443".parse().unwrap();
        let mut bytes = header(src, dst);
        let len = bytes.len();
        bytes.extend_from_slice(b"\x16\x03\x01");
        assert_eq!(parse(&bytes).unwrap(), (Some(src), len));

        let src6: SocketAddr = "[2001:db8::77]:50123".parse().unwrap();
        let dst6: SocketAddr = "[2001:db8::1]:443".parse().unwrap();
        assert_eq!(parse(&header(src6, dst6)).unwrap().0, Some(src6));
    }

    #[test]
    fn local_means_the_connection_itself_and_tlvs_are_skipped() {
        let mut h = SIGNATURE.to_vec();
        h.extend_from_slice(&[CMD_LOCAL, 0x00, 0, 0]);
        assert_eq!(parse(&h).unwrap(), (None, 16));
        // A PROXY header with a TLV after the IPv4 block (PP2_TYPE_NOOP, 3 bytes of padding)
        let src: SocketAddr = "203.0.113.5:1".parse().unwrap();
        let mut h = header(src, "203.0.113.6:2".parse().unwrap());
        h[15] = 12 + 6;
        h.extend_from_slice(&[0x04, 0x00, 0x03, 0, 0, 0]);
        assert_eq!(parse(&h).unwrap(), (Some(src), 16 + 18));
    }

    #[test]
    fn anything_else_is_refused() {
        let good = header(
            "203.0.113.5:1".parse().unwrap(),
            "203.0.113.6:2".parse().unwrap(),
        );
        // Version 1's text form, a TLS hello, a bad signature byte
        assert!(parse(b"PROXY TCP4 203.0.113.5 203.0.113.6 1 2\r\n").is_err());
        assert!(parse(b"\x16\x03\x01\x02\x00\x01\x00\x01\xfc\x03\x03\0\0\0\0\0").is_err());
        let mut bad = good.clone();
        bad[3] = b'X';
        assert!(parse(&bad).is_err());
        // Version 1 and an unknown command in the version byte
        for b in [0x11, 0x22, 0x2f] {
            let mut bad = good.clone();
            bad[12] = b;
            assert!(parse(&bad).is_err(), "{b:#x}");
        }
        // UDP, UNIX and UNSPEC under PROXY
        for f in [0x12, 0x31, 0x00] {
            let mut bad = good.clone();
            bad[13] = f;
            assert!(parse(&bad).is_err(), "{f:#x}");
        }
        // A block shorter than its family needs, a length past the bytes, a length over the cap
        let mut short = good.clone();
        short[15] = 11;
        short.truncate(16 + 11);
        assert!(parse(&short).is_err());
        assert!(parse(&good[..good.len() - 1]).is_err());
        let mut long = good.clone();
        long[14..16].copy_from_slice(&((MAX_REST + 1) as u16).to_be_bytes());
        long.resize(16 + MAX_REST + 1, 0);
        assert!(parse(&long).is_err());
    }

    #[tokio::test]
    async fn reading_takes_the_header_and_leaves_the_tls_bytes() {
        let src: SocketAddr = "203.0.113.77:4000".parse().unwrap();
        let mut bytes = header(src, "203.0.113.1:443".parse().unwrap());
        bytes.extend_from_slice(b"\x16\x03\x01hello");
        let mut r = &bytes[..];
        assert_eq!(read(&mut r).await.unwrap(), Some(src));
        assert_eq!(r, b"\x16\x03\x01hello");
        let mut r = &b"\x16\x03\x01\x02\x00\x01\x00\x01\xfc\x03\x03\0\0\0\0\0rest"[..];
        assert!(read(&mut r).await.is_err());
    }
}
