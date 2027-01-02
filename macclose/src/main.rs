// A page that draws all the time asks once, by a request of the app's own scheme. Its
// window is let go for that, while another thread answers the request: as CYFR's card.
//
// WebKit tells the view within a commit that the page's colour changed, and holds it for
// that long. Here the other thread lets its hold go just then, each time.
use std::borrow::Cow;
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::mpsc::{Receiver, Sender, channel};
use std::time::Duration;

use objc2::runtime::{AnyClass, AnyObject, Imp, Sel};
use objc2::{msg_send, sel};

use tao::dpi::LogicalSize;
use tao::event::{Event, WindowEvent};
use tao::event_loop::{ControlFlow, EventLoopBuilder};
use tao::window::{Window, WindowBuilder};
use wry::http::Response;
use wry::{WebView, WebViewBuilder, WebViewExtMacOS};

enum Word {
    Next,
    Asked(usize),
    Go(usize),
}

/// The view was let go by its window, and nobody has been told of a colour since.
static WAITS: AtomicBool = AtomicBool::new(false);
static WITHIN: AtomicUsize = AtomicUsize::new(0);
/// How often any view was told of a colour at all.
static TOLD: AtomicUsize = AtomicUsize::new(0);
static GO: Mutex<Option<Sender<()>>> = Mutex::new(None);
static GONE: Mutex<Option<Receiver<()>>> = Mutex::new(None);

unsafe extern "C-unwind" fn told(this: &AnyObject, _: Sel, key: *mut AnyObject) {
    let above = AnyClass::get(c"WKWebView").unwrap();
    let _: () = unsafe { msg_send![super(this, above), didChangeValueForKey: key] };
    // Only a commit changes this one. Others are told as the view leaves its window.
    let name = AnyClass::get(c"NSString").unwrap();
    let its: *mut AnyObject =
        unsafe { msg_send![name, stringWithUTF8String: c"themeColor".as_ptr()] };
    let is_it: bool = unsafe { msg_send![&*key, isEqual: its] };
    if !is_it {
        return;
    }
    TOLD.fetch_add(1, Ordering::AcqRel);
    if WAITS.swap(false, Ordering::AcqRel) {
        WITHIN.fetch_add(1, Ordering::AcqRel);
        println!("   told of a colour after its window went: the other thread lets go now");
        if let Some(go) = GO.lock().unwrap().take() {
            let _ = go.send(());
        }
        if let Some(gone) = GONE.lock().unwrap().take() {
            let _ = gone.recv_timeout(Duration::from_secs(1));
        }
    }
}

/// Once, with the first view there.
fn hears(view: &WebView) {
    static IS: AtomicBool = AtomicBool::new(false);
    if IS.swap(true, Ordering::AcqRel) {
        return;
    }
    let its = view.webview();
    let its: &AnyObject = &its;
    let class: &AnyClass = its.class();
    let imp: Imp = unsafe {
        std::mem::transmute(told as unsafe extern "C-unwind" fn(&AnyObject, Sel, *mut AnyObject))
    };
    let did = unsafe {
        objc2::ffi::class_addMethod(
            std::ptr::from_ref(class).cast_mut(),
            sel!(didChangeValueForKey:),
            imp,
            c"v@:@".as_ptr(),
        )
    };
    assert!(did.as_bool(), "it has one already");
}

const PAGE: &str = r#"<!doctype html><meta name="theme-color" content="white"><body style="margin:0;background:#fff"><script>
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
  document.querySelector('meta').content = `rgb(${at % 250},${at * 3 % 250},90)`;
  requestAnimationFrame(draws);
};
draws();
setTimeout(() => fetch('/answer', { method: 'POST', body: 'x' }).catch(() => {}), 250);
</script>"#;

fn main() {
    let way = std::env::args().nth(1).unwrap_or_default();
    let most: usize = std::env::args()
        .nth(2)
        .and_then(|it| it.parse().ok())
        .unwrap_or(100);
    let events = EventLoopBuilder::<Word>::with_user_event().build();
    let says = events.create_proxy();
    let mut is_open: Option<(WebView, Window)> = None;
    let mut leaves: Option<WebView> = None;
    let mut nth = 0;
    let _ = says.send_event(Word::Next);
    events.run(move |event, target, flow| {
        *flow = ControlFlow::Wait;
        // The framework lets the view go once the system says that its window has. What
        // the page drew meanwhile lies there by then.
        if let Event::WindowEvent {
            event: WindowEvent::Destroyed,
            ..
        } = &event
        {
            if let Some(view) = leaves.take() {
                std::thread::sleep(Duration::from_millis(40));
                drop(view);
                WAITS.store(true, Ordering::Release);
            }
            return;
        }
        let Event::UserEvent(word) = event else {
            return;
        };
        match word {
            Word::Next => {
                nth += 1;
                if nth > most {
                    println!(
                        "== done {most}, {} of them told of a colour after it, and {} times in all",
                        WITHIN.load(Ordering::Acquire),
                        TOLD.load(Ordering::Acquire)
                    );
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
                            return answers
                                .respond(page.body(Cow::Borrowed(PAGE.as_bytes())).unwrap());
                        }
                        let _ = tells.send_event(Word::Asked(this));
                        let ((go, goes), (gone, is_gone)) = (channel(), channel());
                        *GO.lock().unwrap() = Some(go);
                        *GONE.lock().unwrap() = Some(is_gone);
                        std::thread::spawn(move || {
                            let _ = goes.recv_timeout(Duration::from_millis(500));
                            answers.respond(Response::new(Cow::Borrowed(&b"ok"[..])));
                            let _ = gone.send(());
                        });
                    })
                    .with_url("app://localhost/")
                    .build(&window)
                    .unwrap();
                hears(&view);
                is_open = Some((view, window));
            }
            Word::Asked(this) => {
                let Some((view, window)) = &is_open else {
                    return;
                };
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
                let Some((view, window)) = is_open.take() else {
                    return;
                };
                leaves = Some(view);
                drop(window);
                println!("{this}");
                let tells = says.clone();
                std::thread::spawn(move || {
                    std::thread::sleep(Duration::from_millis(700));
                    WAITS.store(false, Ordering::Release);
                    let _ = tells.send_event(Word::Next);
                });
            }
        }
    });
}
