// A window with one button and nothing of CYFR's. Another program presses it by UI
// Automation, as the first that ever asks that page for what it has.
use std::process::Command;
use std::sync::mpsc::{Receiver, channel};
use std::time::{Duration, Instant};

use tao::dpi::LogicalSize;
use tao::event::Event;
use tao::event_loop::{ControlFlow, EventLoopBuilder};
use tao::window::{Window, WindowBuilder};
use wry::{WebContext, WebView, WebViewBuilder};

enum Word {
    Make(usize),
    Close,
}

const PAGE: &str = r#"<!doctype html><body><script>
const says = (what) => window.ipc.postMessage(what + ' ' + Math.round(performance.now()));
for (const it of ['click', 'pointerdown', 'mousedown', 'mouseup', 'focus', 'blur', 'focusin', 'focusout']) addEventListener(it, (e) => says(it + (e.isTrusted ? '' : '-')), true);
requestAnimationFrame(() => setTimeout(() => {
  const key = document.createElement('button');
  key.textContent = 'Allow once';
  document.body.replaceChildren(key);
  says('there');
}, 600));
</script>"#;

fn waits(heard: &Receiver<String>, for_it: &str, most: Duration, all: &mut Vec<String>) -> bool {
    let until = Instant::now() + most;
    while let Ok(one) = heard.recv_timeout(until.saturating_duration_since(Instant::now())) {
        let is_it = one.starts_with(for_it);
        all.push(one);
        if is_it {
            return true;
        }
    }
    false
}

fn main() {
    let mut said = std::env::args().skip(1);
    let hand = said.next().expect("the hand");
    let most: usize = said.next().and_then(|it| it.parse().ok()).expect("how often");
    let after: u64 = said.next().and_then(|it| it.parse().ok()).expect("how long after");
    // As a screen reader that has read the page before its person presses.
    let reads = said.next().is_some_and(|it| it == "reads");
    let events = EventLoopBuilder::<Word>::with_user_event().build();
    let asks = events.create_proxy();
    let (tells, heard) = channel::<String>();
    std::thread::spawn(move || {
        let acts = || {
            let done = Command::new(&hand)
                .args(["acts", &std::process::id().to_string(), "Allow once"])
                .output()
                .unwrap();
            (done.status.success(), String::from_utf8_lossy(&done.stderr).trim_end().to_owned())
        };
        let (mut ok, mut lost) = (0, 0);
        for nth in 1..=most {
            let mut all = Vec::new();
            let _ = asks.send_event(Word::Make(nth));
            if !waits(&heard, "there", Duration::from_secs(20), &mut all) {
                println!("== {nth}: its page never came");
                continue;
            }
            std::thread::sleep(Duration::from_millis(after));
            if reads {
                let _ = Command::new(&hand)
                    .args(["acts", &std::process::id().to_string(), "nobody"])
                    .output();
                std::thread::sleep(Duration::from_millis(1000));
            }
            let (is_found, mut words) = acts();
            if !is_found {
                // It takes the engine a moment to tell what is there.
                (_, words) = acts();
            }
            if waits(&heard, "click", Duration::from_secs(4), &mut all) {
                ok += 1;
                if ok <= 2 {
                    println!("== came {nth}: its page heard {}", all.join(", "));
                }
            } else {
                lost += 1;
                let first = all.join(", ");
                let (again, _) = acts();
                let did = waits(&heard, "click", Duration::from_secs(4), &mut all);
                println!("== LOST {nth}: {words}; its page heard {first}; pressed once more ({again}): {did}");
            }
            let _ = asks.send_event(Word::Close);
            std::thread::sleep(Duration::from_millis(300));
            while heard.try_recv().is_ok() {}
        }
        println!("== {ok} came, {lost} lost, {after} ms after it was there");
        std::process::exit(0);
    });
    let mut is_open: Option<(WebView, WebContext, Window)> = None;
    events.run(move |event, target, flow| {
        *flow = ControlFlow::Wait;
        let Event::UserEvent(word) = event else { return };
        match word {
            Word::Make(nth) => {
                let window = WindowBuilder::new()
                    .with_inner_size(LogicalSize::new(520.0, 420.0))
                    .build(target)
                    .unwrap();
                // A browser of its own each time, as a card's window has.
                let at = std::env::temp_dir().join(format!("winpress-{}-{nth}", std::process::id()));
                let mut context = WebContext::new(Some(at));
                let tells = tells.clone();
                let view = WebViewBuilder::new_with_web_context(&mut context)
                    .with_html(PAGE)
                    .with_ipc_handler(move |it| {
                        let _ = tells.send(it.body().clone());
                    })
                    .build(&window)
                    .unwrap();
                is_open = Some((view, context, window));
            }
            Word::Close => drop(is_open.take()),
        }
    });
}
