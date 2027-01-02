// A window with a page whose words are drawn in different ways, most of it taking nothing.
use tao::dpi::LogicalSize;
use tao::event_loop::{ControlFlow, EventLoop};
use tao::window::WindowBuilder;
use wry::WebViewBuilder;

const PAGE: &str = r#"<!doctype html><title>the page</title><style>
html, body { margin: 0; height: 100%; } body { display: grid; grid-template-rows: auto auto 1fr; overflow: hidden; }
.unseen { position: absolute; width: 1px; height: 1px; overflow: hidden; clip-path: inset(50%); }
.noclip { position: absolute; width: 1px; height: 1px; overflow: hidden; }
.clip { position: absolute; width: 1px; height: 1px; clip-path: inset(50%); }
.wide { position: absolute; overflow: hidden; clip-path: inset(50%); }
.notes { min-width: 0; }
.asked { position: fixed; inset: 0; background: #0003; pointer-events: none; }
</style><body><nav inert><button>A key that takes nothing</button></nav>
<div class="notes"><p role="status"></p><div id="a" class="unseen" role="status"></div><div id="b" class="noclip" role="status"></div><div id="c" class="clip" role="status"></div><div id="d" class="wide" role="status"></div><div id="e" role="status"></div><div id="f" class="unseen"></div><p role="alert"></p></div>
<main inert><p>What was written here</p></main><div class="asked"></div>
<script>setTimeout(() => { for (const [id, says] of Object.entries({ a: 'as the app has it', b: 'without clip-path', c: 'without overflow', d: 'as wide as it is', e: 'seen', f: 'unseen and no status' })) document.getElementById(id).textContent = says; }, 2000)</script>"#;

fn main() {
    let events = EventLoop::new();
    let window = WindowBuilder::new()
        .with_title("the window")
        .with_inner_size(LogicalSize::new(600.0, 400.0))
        .build(&events)
        .unwrap();
    let view = WebViewBuilder::new().with_html(PAGE).build(&window).unwrap();
    events.run(move |_, _, flow| {
        let _ = (&view, &window);
        *flow = ControlFlow::Wait;
    });
}
