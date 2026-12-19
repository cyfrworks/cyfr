# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
#
# The words tesseract passes over in a picture of a page however it is
# turned: dark words on a light box drawn on a dark page, and light words on
# a dark box on a light one, the app's main button in either mode. Each such
# box is read alone, as one line, dark on light. For the two readers of a
# screen: this folder's screen.py and tests/desktop-proof/box/screen.py,
# which box.sh lays beside it.
from PIL import Image, ImageOps


def boxed(img, scale, tesseract):
    """Each word in a box of img, read at `scale` times its size by
    `tesseract(picture, psm)`: which box, then the word as (text, x0, y0,
    x1, y1, line) in img's pixels."""
    light = img.convert("L")
    for side, shown in (("light", light), ("dark", ImageOps.invert(light))):
        grey = shown.resize((img.width * scale, img.height * scale), Image.LANCZOS)
        for b, (x0, y0, x1, y1) in enumerate(light_boxes(shown)):
            inner = grey.crop((x0 * scale, y0 * scale, x1 * scale, y1 * scale))
            for text, x, y, w, h, line in tesseract(ImageOps.expand(inner, border=20, fill=255), 7):
                x, y = x - 20 + x0 * scale, y - 20 + y0 * scale
                yield side, (text, x // scale, y // scale, (x + w) // scale, (y + h) // scale, (b,) + line[1:])


def light_boxes(img, least=(40, 20)):
    """Each light box on the display at least `least` wide and high: its
    top edge and left edge light from its top left corner, as a button's
    are, where its words are not."""
    px = img.convert("L").load()
    W, H = img.size
    boxes = []
    for y in range(0, H, 2):
        for x in range(0, W, 2):
            if px[x, y] <= 200 or any(b[0] <= x <= b[2] and b[1] <= y <= b[3] for b in boxes):
                continue
            x1, y1 = x, y
            while x1 + 1 < W and px[x1 + 1, y] > 200:
                x1 += 1
            while y1 + 1 < H and px[x, y1 + 1] > 200:
                y1 += 1
            if x1 - x >= least[0] and y1 - y >= least[1]:
                boxes.append((x, y, x1, y1))
    return boxes
