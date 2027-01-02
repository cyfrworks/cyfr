---
name: "avatars"
description: "Draw a hat, eyes, gear, clothes or a whole character in the style of CYFR's avatar parts, as an SVG file the person keeps"
---

# Avatars

CYFR's avatars are put together from parts: a character, its eyes, and what
it wears. The parts that ship are beside this scroll, one SVG file each, in a
folder for each slot. This scroll is for drawing another in their style.

Each of the person's crew has an avatar on their screen, put together from the
parts that ship: by that one's name, until the person chooses another. To
choose it they open Settings, Your Aqua, and press that one's picture: a
part for each slot, the fur, the light, and a part's own two colours, all by
their names in the set that ships. `crew.list` says what each wears where it was chosen
(`avatar`), by the names of the parts beside this scroll. You cannot change an
avatar: tell the person where they do. No screen takes a part of the person's
own. Say so before you draw one, so that they know it is a picture to keep.

## Drawing a part

1. Read one that ships in the same slot, such as `hat/scholar-beret.svg`
   beside this file, for how it is built.
2. Draw it as one SVG, by what is below.
3. Keep it among the person's files with `file.write`, at
   `data/avatars/<slot>/<name>.svg`. The name is lower-case letters, digits
   and `-`: `red-cap`.
4. Tell the person where it is.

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
  liquid, a flame, a crystal. It is one colour for the whole avatar, the light
  the person chose or else the set's purple, never the one written here,
  so never draw a lit thing in the part's own two or in a colour of its own.
  `var(--glow-core, #c4f0f9)` is its pale middle.
- On a character: `var(--fur, #cca466)`, `var(--line, #775927)`,
  `var(--snout, #9d7535)`, `var(--ear, #775927)`, `var(--shade, #775927)`.

## What a part may hold

`g`, `path`, `circle`, `ellipse`, `rect`, `line`, `polyline` and `polygon`,
with fills, strokes, opacity and transforms. No gradient, picture, text, link,
script, `use`, `style` element, dashed line, mask or filter. At most 8 KB and
200 shapes.

## The set

`set.json` beside this file is the set the parts are of: its slots with the
place of each, its colours, and its swatches.
