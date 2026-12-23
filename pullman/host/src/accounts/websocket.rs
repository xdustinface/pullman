//! The part of WebSocket it takes to ask Codex's daemon a few questions through
//! `codex app-server proxy`, which passes the bytes of the daemon's socket on as they are.

use std::io::{self, BufRead, Read};

/// The request that opens the connection. Its key is the example of RFC 6455, whose answer is
/// known. A random one only matters where a cache can sit between the two ends.
pub(super) const OPENING: &str = "GET / HTTP/1.1\r\n\
    Host: localhost\r\n\
    Upgrade: websocket\r\n\
    Connection: Upgrade\r\n\
    Sec-WebSocket-Version: 13\r\n\
    Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n";
/// What a WebSocket server answers the key of `OPENING` with.
const ACCEPT: &str = "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=";

/// The longest message taken, as `MESSAGE_LIMIT` in `agent_driver.py`.
const MESSAGE_LIMIT: u64 = 64 * 1024 * 1024;

/// Marks the last frame of a message.
const LAST: u8 = 0x80;
/// Marks a frame whose payload is masked, as a client's has to be.
const MASKED: u8 = 0x80;
// What a frame holds.
const MORE: u8 = 0x0;
const TEXT: u8 = 0x1;
const CLOSE: u8 = 0x8;
// Sizes that say the real one follows, in two or in eight bytes.
const IN_TWO: u8 = 126;
const IN_EIGHT: u8 = 127;

/// Reads the answer to `OPENING`, and returns whether a WebSocket server gave it, or None when
/// the output ended before a whole answer.
pub(super) fn opened(reader: &mut impl BufRead) -> Option<bool> {
    let mut accepted = false;
    for line in reader.lines() {
        // Not text, so no answer to `OPENING`.
        let Ok(line) = line else {
            return Some(false);
        };
        if line.is_empty() {
            return Some(accepted);
        }
        if let Some((name, value)) = line.split_once(':')
            && name.eq_ignore_ascii_case("sec-websocket-accept")
        {
            accepted = value.trim() == ACCEPT;
        }
    }
    None
}

/// Adds the next text message to `message`. Returns false once the server closed the connection.
///
/// It answers no ping, since the few questions are over before a server misses the answer.
pub(super) fn read(reader: &mut impl Read, message: &mut Vec<u8>) -> io::Result<bool> {
    loop {
        let mut head = [0; 2];
        reader.read_exact(&mut head)?;
        let size = match head[1] {
            IN_TWO => {
                let mut size = [0; 2];
                reader.read_exact(&mut size)?;
                u16::from_be_bytes(size).into()
            }
            IN_EIGHT => {
                let mut size = [0; 8];
                reader.read_exact(&mut size)?;
                u64::from_be_bytes(size)
            }
            size => size.into(),
        };
        if size > MESSAGE_LIMIT.saturating_sub(message.len() as u64) {
            return Err(io::Error::other("the message is too large"));
        }
        let mut payload = Vec::new();
        reader.take(size).read_to_end(&mut payload)?;
        match head[0] & 0x0F {
            CLOSE => return Ok(false),
            MORE | TEXT => {
                message.append(&mut payload);
                if head[0] & LAST != 0 {
                    return Ok(true);
                }
            }
            _ => {}
        }
    }
}

/// Returns `text` as a message for the server. A mask of zeros leaves the payload as it is.
pub(super) fn message(text: &str) -> Vec<u8> {
    let mut frame = vec![LAST | TEXT];
    match (u8::try_from(text.len()), u16::try_from(text.len())) {
        (Ok(size), _) if size < IN_TWO => frame.push(MASKED | size),
        (_, Ok(size)) => {
            frame.push(MASKED | IN_TWO);
            frame.extend(size.to_be_bytes());
        }
        _ => {
            frame.push(MASKED | IN_EIGHT);
            frame.extend((text.len() as u64).to_be_bytes());
        }
    }
    frame.extend([0; 4]);
    frame.extend(text.as_bytes());
    frame
}

#[cfg(test)]
mod tests {
    use std::io::ErrorKind;

    use super::*;

    #[test]
    fn only_a_websocket_server_opens_the_connection() {
        let upgraded = format!(
            "HTTP/1.1 101 Switching Protocols\r\nupgrade: websocket\r\nsec-websocket-accept: {ACCEPT}\r\n\r\nrest"
        );
        let mut answer = upgraded.as_bytes();
        assert_eq!(opened(&mut answer), Some(true));
        assert_eq!(answer, b"rest");
        let answers: [(&[u8], _); 5] = [
            (b"HTTP/1.1 400 Bad Request\r\n\r\n", Some(false)),
            (
                b"HTTP/1.1 101 Switching Protocols\r\nSec-WebSocket-Accept: another\r\n\r\n",
                Some(false),
            ),
            (b"\xFF\r\n", Some(false)),
            (&upgraded.as_bytes()[..60], None),
            (b"", None),
        ];
        for (mut answer, want) in answers {
            assert_eq!(opened(&mut answer), want, "{answer:?}");
        }
    }

    #[test]
    fn a_message_is_read_whole_whatever_its_size_and_whatever_comes_between() {
        let mut sent = Vec::new();
        for size in [0, 125, 126, 65_535, 65_536] {
            let mut frame = message(&"x".repeat(size));
            // A server sends the same frame without the mask.
            let at = frame.len() - size - 4;
            frame.drain(at..at + 4);
            frame[1] &= !MASKED;
            sent.extend(frame);
        }
        // Two halves with a ping between them, then the end.
        sent.extend(b"\x01\x02on\x89\x02hi\x80\x01e\x88\x00");
        let mut reader = sent.as_slice();
        let mut next = || {
            let mut held = Vec::new();
            read(&mut reader, &mut held)
                .unwrap()
                .then(|| String::from_utf8(held).unwrap())
        };
        for size in [0, 125, 126, 65_535, 65_536] {
            assert_eq!(next().map(|text| text.len()), Some(size));
        }
        assert_eq!(next().as_deref(), Some("one"));
        assert_eq!(next(), None);
        let mut too_large = vec![LAST | TEXT, IN_EIGHT];
        too_large.extend((MESSAGE_LIMIT + 1).to_be_bytes());
        for (cut, why) in [
            (b"\x81".as_slice(), ErrorKind::UnexpectedEof),
            (&too_large, ErrorKind::Other),
        ] {
            let failed = read(&mut &*cut, &mut Vec::new()).unwrap_err();
            assert_eq!(failed.kind(), why);
        }
    }

    #[test]
    fn a_message_to_the_server_is_one_masked_frame() {
        assert_eq!(message("hi"), b"\x81\x82\0\0\0\0hi");
        assert_eq!(message(&"x".repeat(126))[..8], *b"\x81\xFE\0\x7E\0\0\0\0");
        assert_eq!(
            message(&"x".repeat(65_536))[..14],
            *b"\x81\xFF\0\0\0\0\0\x01\0\0\0\0\0\0"
        );
    }
}
