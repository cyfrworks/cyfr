// A page that draws all the time asks once, by a request of the app's own scheme. Its
// window is let go for that, while another thread answers the request: as CYFR's card.
use std::borrow::Cow;
use std::time::Duration;

use tao::dpi::LogicalSize;
use tao::event::Event;
use tao::event_loop::{ControlFlow, EventLoopBuilder};
use tao::window::{Window, WindowBuilder};
use wry::http::Response;
use wry::{WebView, WebViewBuilder};

enum Word {
    Next,
    Asked(usize),
    Go(usize),
}

const PAGE: &str = r#"<!doctype html><body style="margin:0;background:#fff"><script>
const all = [];
for (let n = 0; n < 900; n++) {
  const it = document.createElement('div');
  it.style.cssText = `position:absolute;will-change:transform;width:24px;height:16px;left:${n % 30 * 16}px;top:${(n / 30 | 0) * 12}px;background:hsl(${n},60%,60%)`;
  it.textContent = n;
  document.body.append(it); all.push(it);
}
let at = 0;
const draws = () => {
  at++;
  for (const [n, it] of all.entries()) { it.style.transform = `translate(${(at + n) % 9}px,${(at * 2 + n) % 7}px)`; if (n % 9 === at % 9) it.textContent = at; }
  document.body.style.background = `hsl(${at * 7 % 360},50%,90%)`;
  requestAnimationFrame(draws);
};
draws();
setTimeout(() => fetch('/answer', { method: 'POST', body: 'x' }).catch(() => {}), 250);
</script>"#;

fn main() {
    let way = std::env::args().nth(1).unwrap_or_default();
    let most: usize = std::env::args().nth(2).and_then(|it| it.parse().ok()).unwrap_or(100);
    let events = EventLoopBuilder::<Word>::with_user_event().build();
    let says = events.create_proxy();
    let mut is_open: Option<(WebView, Window)> = None;
    let mut nth = 0;
    let _ = says.send_event(Word::Next);
    events.run(move |event, target, flow| {
        *flow = ControlFlow::Wait;
        let Event::UserEvent(word) = event else { return };
        match word {
            Word::Next => {
                nth += 1;
                if nth > most {
                    println!("== done {most}");
                    std::process::exit(0);
                }
                let window = WindowBuilder::new()
                    .with_inner_size(LogicalSize::new(520.0, 420.0))
                    .build(target)
                    .unwrap();
                let (tells, this) = (says.clone(), nth);
                let view = WebViewBuilder::new()
                    .with_asynchronous_custom_protocol("app".into(), move |_, asked, answers| {
                        if asked.uri().path() != "/answer" {
                            let page = Response::builder().header("content-type", "text/html");
                            return answers.respond(page.body(Cow::Borrowed(PAGE.as_bytes())).unwrap());
                        }
                        let _ = tells.send_event(Word::Asked(this));
                        // 0 to 48 ms after it, each tenth of a millisecond once in 480.
                        let after = Duration::from_micros((this as u64 * 7919 % 480) * 100);
                        std::thread::spawn(move || {
                            std::thread::sleep(after);
                            answers.respond(Response::new(Cow::Borrowed(&b"ok"[..])));
                        });
                    })
                    .with_url("app://localhost/")
                    .build(&window)
                    .unwrap();
                is_open = Some((view, window));
            }
            Word::Asked(this) => {
                let Some((view, window)) = &is_open else { return };
                if way != "hide" {
                    let _ = says.send_event(Word::Go(this));
                    return;
                }
                // It is hidden first, and goes once its page has answered a last time.
                window.set_visible(false);
                let tells = says.clone();
                let _ = view.evaluate_script_with_callback("1", move |_| {
                    let _ = tells.send_event(Word::Go(this));
                });
            }
            Word::Go(this) => {
                if this != nth {
                    return;
                }
                drop(is_open.take());
                println!("{this}");
                let tells = says.clone();
                std::thread::spawn(move || {
                    std::thread::sleep(Duration::from_millis(90));
                    let _ = tells.send_event(Word::Next);
                });
            }
        }
    });
}
