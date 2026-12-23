// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

import assert from "node:assert/strict"
import {describe, test} from "node:test"

import {splitFinished} from "../../js/hooks/writing_content.js"

// Which blocks of an answer being written are finished: that later text
// changes none of them on the page is tests/markdown-proof's, in a browser.
// Here is that what is done is let go, so an update parses the end alone.
describe("the finished blocks of an answer being written", () => {
  const closed = () => true
  const cases = [
    ["nothing before a second block began", "one\ntwo\n\n", [], "one\ntwo\n\n"],
    ["nothing while the second block's first line is not whole", "one\n\ntw", [], "one\n\ntw"],
    ["a paragraph, once the next block's first line is whole", "one\n\ntwo\n", ["one\n\n"], "two\n"],
    ["a list, once a block that is no item of it began", "- a\n\n- b\n\nend\nmore", ["- a\n\n- b\n\n"], "end\nmore"],
    ["not a list whose next line may be an item", "1. a\n\n2", [], "1. a\n\n2"],
    ["a table, at the blank line after it", "a | b\n--- | ---\n1 | 2\n\nend\n", ["a | b\n--- | ---\n1 | 2\n\n"], "end\n"],
    ["a fence, blank lines and all, once it is closed", "```js\na\n\nb\n```\n\nend\n", ["```js\na\n\nb\n```\n\n"], "end\n"],
    ["not an open fence", "one\n\n```js\na\n\nb\n", ["one\n\n"], "```js\na\n\nb\n"],
    ["a definition, and one that repeats its name", "[a]: /a\n\n[a]: /b\n\nend\n", ["[a]: /a\n\n", "[a]: /b\n\n"], "end\n"],
    ["not a definition whose title is open", "[a]: /a \"on\n\nand\n\nend\n", [], "[a]: /a \"on\n\nand\n\nend\n"]
  ]
  for (const [name, text, finished, rest] of cases) {
    test(name, () => assert.deepEqual(splitFinished(text, closed), {finished, rest}))
  }

  test("HTML left open takes in the blocks up to the one that closes it", () => {
    const whole = (block) => (block.match(/<div>/g) || []).length === (block.match(/<\/div>/g) || []).length
    assert.deepEqual(splitFinished("a\n\n<div>\n\nb\n\n</div>\n\nend\n", whole), {
      finished: ["a\n\n", "<div>\n\nb\n\n</div>\n\n"],
      rest: "end\n"
    })
  })
})
