// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! How much of an answer a home is told while its upstream has not ended
//! it: the same of every answer as long, whatever it says and whatever
//! key was sent with the request.

use prima::mask::MIN_LAG_BYTES;
use tokio::sync::Notify;

use crate::support::Authority;
use crate::*;

/// An upstream that answers `text`, and does not end its answer before it
/// is told to.
async fn unended(authority: &Authority, text: &str, end: &Arc<Notify>) -> Upstream<()> {
    let (text, end) = (text.to_owned(), end.clone());
    upstream(authority, "api.openai.com", move |mut stream| {
        let (text, end) = (text.clone(), end.clone());
        async move {
            request(&mut *stream).await;
            let head = "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n";
            let chunk = format!("{head}{:x}\r\n{text}\r\n", text.len());
            stream.write_all(chunk.as_bytes()).await.unwrap();
            stream.flush().await.unwrap();
            end.notified().await;
            stream.write_all(b"0\r\n\r\n").await.unwrap();
        }
    })
    .await
}

/// The body a home is told of, until `bytes` of it came.
async fn hear_body(client: &mut Client, bytes: usize) -> Vec<u8> {
    let mut body = Vec::new();
    while body.len() < bytes {
        match client.hear().await {
            Some(Frame::Data(piece)) => {
                body.extend(&piece);
                if let Some(ack) = client.owed.take(piece.len()) {
                    client.say(ack).await;
                }
            }
            Some(Frame::Control(_)) => {}
            None => panic!("the connection ended first"),
        }
    }
    body
}

/// Whoever has an upstream say what they choose guesses at the key's next
/// byte. A right guess and a wrong one come through alike: all of the
/// answer but its end, and the end once the upstream has ended it.
#[test]
fn how_much_of_an_answer_came_through_says_nothing_of_the_key() {
    run(async {
        let authority = Authority::new();
        let before = "x".repeat(MIN_LAG_BYTES + 88);
        for key in [KEY, "tok_ZYXWV-98765"] {
            for guess in [&KEY[..9], "sk-canar?"] {
                let answer = format!("{before}{guess}");
                let end = Arc::new(Notify::new());
                let server = unended(&authority, &answer, &end).await;
                let rig = Rig::new(Some(server.address), &authority);
                let document = format!("{{\"value\":\"{key}\"}}");
                let envelope = rig.keep(&binding(), &document).await;
                let job = with(send_job(OPENAI, &[]), |job| job.envelope = envelope);
                let mut client = rig.connect();
                client.say(job).await;
                client.say(Flow::End).await;

                let (clear, kept) = answer.as_bytes().split_at(answer.len() - MIN_LAG_BYTES);
                let told = hear_body(&mut client, clear.len()).await;
                assert_eq!(told, clear, "{key} and {guess}");
                end.notify_one();
                assert_eq!(client.hear_rest().await, kept, "{key} and {guess}");
            }
        }
    });
}

/// An event of a stream that its upstream keeps open is heard as it ends,
/// whatever it says of the key: none of the key holds a line's end. This
/// holds the line rule: were every byte kept back a set length, the event's
/// end would wait for bytes that never come.
#[test]
fn an_event_of_a_stream_that_stays_open_is_heard_as_it_ends() {
    run(async {
        let authority = Authority::new();
        for guess in [&KEY[..9], "sk-canar?"] {
            let answer = format!("event: message\ndata: {guess}\n\n");
            let end = Arc::new(Notify::new());
            let server = unended(&authority, &answer, &end).await;
            let rig = Rig::new(Some(server.address), &authority);
            let mut client = rig.connect();
            client.say(rig.job().await).await;
            client.say(Flow::End).await;

            let told = hear_body(&mut client, answer.len()).await;
            assert_eq!(told, answer.as_bytes(), "{guess}");
            end.notify_one();
            assert!(client.hear_rest().await.is_empty(), "{guess}");
        }
    });
}
