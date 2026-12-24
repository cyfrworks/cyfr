# The system layer proof

`run.sh` proves, on the browser harness's Playwright image
(`tests/browser/`), that a prompt of the system layer
(`apps/cyfr/assets/js/system_layer/index.js`) stays a modal dialog when
the page's patch moves the layer. A dialog's modality is the browser's:
LiveView moves a keyed element with `insertBefore`, and a moved dialog
leaves the top layer and stays open as a plain one, drawn where the page
put it, scrolled with the page and deaf to Escape. Node has no top layer,
so the JavaScript suite pins the layer's state machine and effects
(`apps/cyfr/assets/test/system_layer/`) and the move is proved here, in
Chromium.

No release and no server run. `system_layer.mjs` opens a page of its own,
`http://system-layer.test/`, whose requests it answers itself: the page,
and the hook and the modules it imports, read from the console's assets,
which `playwright_run` mounts read-only at `/assets`. The page lays the
layer out as Programs does, a working line drawn just before it and a form
two screens tall after it, and is scrolled to the form's foot. It mounts
the hook as LiveView does and opens a prompt, then removes the working
line as LiveView's patch does (the keyed layer moved before the line, the
line removed), and checks:

- the prompt opens modal and wholly in view;
- after the move it is modal and wholly in view again, and holds focus;
- Escape then reaches the hook, which pushes `escape` for its prompt;
- a waiting question, whose dialog the server draws `closedby="none"`,
  stays modal through two presses of Escape, and nothing is pushed;
- no console error.

Usage: `tests/system-layer-proof/run.sh`. It writes `system-layer.json`,
each check with the dialog's facts, into `SYSTEM_LAYER_OUT` (default: a
scratch directory removed when the run ends).
