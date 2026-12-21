---
name: "avatars"
description: "Draw a hat, eyes, gear, clothes or a whole character for the crew's avatars, when a person asks for a part of their own"
---

# Avatars

Each crew member wears an avatar put together from parts: a character, its
eyes, and what it wears. The parts beside this scroll ship with CYFR. A part
a person asks for is one SVG file beside a scroll of their own.

## Adding a part

1. The person's own parts stand beside the scroll `mine:avatars`. Look for
   it with `aqua.skill_list`. When it is not there, make it first:
   `aqua.skill_create(name: "mine:avatars", description: "My avatar parts",
   content: "The avatar parts I added.")`.
2. Write the part with `aqua.skill_file`: `name: "mine:avatars"`,
   `path: "skills/avatars/<slot>/<name>.svg"`, `content` the SVG. The name is
   lower-case letters, digits and `-`, and is what the person reads: `red-cap`
   shows as "Red cap".
3. A refusal says what the file holds that a part may not. Change that and
   write it again.
4. Tell the person it is ready to choose: Aqua's page, Edit on a crew
   member, Avatar. Choosing it is theirs.

To change a part, write the same path again. Read one that ships as an
example with `aqua.skill_get(name: "cyfr:avatars",
path: "skills/avatars/hat/scholar-beret.svg")`.

## The slots

`head` the character itself, `marking` on its face, `eyes`, `worn` at the
shoulders, `hat`, `eyewear`, `beside` at the picture's left.

## The canvas

A square of 512. The shipped character's face is centred at x 256: its ears
are near (152, 170) and (360, 170) with the crown at y 165 between them, its
eyes at (165, 255) and (347, 255), its nose is between y 270 and 385, and its
shoulders meet the bottom edge from x 55 to 457.

    <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512"
         data-place="canvas" data-main="#82384c">
      <path d="M124 162C100 130 126 86 190 72C246 60 318 70 354 102C380 124 370 156 348 166C300 182 174 182 124 162Z"
            fill="var(--main, #82384c)" stroke="var(--main, #381621)" stroke-width="11"/>
    </svg>

- `data-place="canvas"` keeps the shapes where they are drawn. Without it the
  drawing is fitted into its slot, whatever its own size.
- Few bold shapes, with an outline 8 to 12 wide in a dark tone of the fill:
  it is read at 28 pixels.
- `data-from="48"` on a shape draws it from 48 pixels up: use it for thin
  lines. `data-below="33"` draws one below 33.
- `data-layer="behind"` on a `g` straight under the `svg` draws it behind the
  character: the back of a hood.

## Colours

Write each as `#rrggbb`. One a person may change is written with its name and
the colour it has until then:

- `var(--main, #82384c)` and `var(--accent, #d4a650)`: the part's own two.
  Write the light and dark tones of one with the same name, and name the
  middle tone on the `svg` as `data-main` or `data-accent`.
- `var(--glow, #55d5ef)`: everything lit, whatever it is on: a wire, a lens, a
  liquid, a flame, a crystal. It is one colour for the whole face, the Arcane
  colour the person chose or else the set's purple, never the one written here,
  so never draw a lit thing in the part's own two or in a colour of its own.
  `var(--glow-core, #c4f0f9)` is its pale middle.
- On a character: `var(--fur, #cca466)`, `var(--line, #775927)`,
  `var(--snout, #9d7535)`, `var(--ear, #775927)`, `var(--shade, #775927)`.

## What a part may hold

`g`, `path`, `circle`, `ellipse`, `rect`, `line`, `polyline` and `polygon`,
with fills, strokes, opacity and transforms. No gradient, picture, text, link,
script, `use`, `style` element, dashed line, mask or filter. At most 8 KB and
200 shapes.

## A set of its own

A pack whose `skills/avatars/` holds a `set.json` is a set apart, with its own
slots, colours and character, instead of adding to CYFR's. The first of its
`arcane` swatches is what lights a face until the person chooses. Copy this
scroll into a new pack to begin from what ships.
