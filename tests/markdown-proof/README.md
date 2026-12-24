# The markdown proof

`run.sh` proves, on the browser harness's Playwright image
(`tests/browser/`), what the console's markdown hook
(`apps/cyfr/assets/js/hooks/markdown_content.js`) puts in the page: the
markup marked makes of a message, after DOMPurify has sanitized it with the
hook's policy. DOMPurify sanitizes against a browser's own DOM, and Node
has none, so the JavaScript suite pins the hook's parse step alone
(`apps/cyfr/assets/test/markdown/`) and the sanitized result is proved here,
in Chromium.

No release and no server run. `markdown.mjs` opens a page of its own,
`http://markdown.test/`, whose requests it answers itself: the page, and
the hook and the vendored modules it imports, read from the console's
assets, which `playwright_run` mounts read-only at `/assets`. Each case sets
the element's `data-raw-content` and runs the hook's `mounted` callback,
then `updated` for every later case, as LiveView does, and compares the
element's `innerHTML` with the expected markup exactly:

- lists, nested lists, paragraphs with their line breaks, and trailing
  blank lines;
- task items, tight, loose and nested, whose checkbox inputs the sanitizer
  removes;
- a link, which opens apart (`target="_blank"`, `rel="noopener noreferrer"`);
- on an element that names `data-link-base`, as Legal's does, a link on a
  path resolved against that base in each form a page may write it
  (inline, reference, angle-bracket, single-quoted HTML), a link with an
  address of its own and code that shows a link left as they are, and a
  base the content names itself never read; with no base named, a link on
  a path left as it was;
- on an element that names `data-own`, as a chat's line of another person's
  Aqua does, raw HTML as its words, a picture as its description with nothing
  asked for, a visit of this CYFR moving the page, a web address opening
  apart, and any other link, one whose words are another address among them,
  as its words, each character reference read once;
- a script element, an event handler attribute, a `javascript:` link, a
  form with its controls and an iframe, each removed, a removed element's
  text kept.

The image the handler case offers is answered 404, so it fails and a
handler left on it would run; the proof waits for that image's error before
it reads whether anything ran. A render the hook catches and logs, and any
other console error, fails the run.

`writing.mjs` proves the hook of an answer being written
(`apps/cyfr/assets/js/hooks/writing_content.js`), which is sent what was
written since and draws only the blocks from the first that changed. Its
page stands in for LiveView: it draws the element as markup with the text
the server holds, sends the hook each piece as `aqua:written` and answers
`draw_answers` with the whole text as a piece that begins at 0. After every piece the element must hold exactly what
`markdown_content.js` makes of the text so far:

- texts of every kind of block a later line can still change (headings,
  lists, tables, fences, indented code, link definitions, HTML left open
  over several blocks, what the sanitizer removes), written letter by
  letter, and opened or come back to at each letter;
- 4,000 random texts put together from the marks of Markdown and HTML, the
  same ones every run;
- a missed piece and a repeated one;
- text selected in a part that did not change, which stays selected, also
  as the answer is sent whole again;
- a link's address and title, against those written out in the proof.

It also measures an update of answers of 3, 10, 30 and 60 KB, the whole
text parsed and one piece added. The times are recorded and never checked.

Usage: `tests/markdown-proof/run.sh`. It writes `markdown.json`, each case
with its expected and actual markup, and `writing.json`, each check and the
times, into `MARKDOWN_OUT` (default: a scratch directory removed when the
run ends).
