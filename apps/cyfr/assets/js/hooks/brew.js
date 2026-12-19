// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.
//
// The flask that says Aqua is at work (PrismWeb.Drawings.brew/1) holds
// still while it is out of sight, which `data-out` says (css/sparkle.css):
// work may run for an hour behind a list the person has scrolled away.

const Brew = {
  mounted() {
    this.sight = new IntersectionObserver(([{isIntersecting}]) => this.el.toggleAttribute("data-out", !isIntersecting))
    this.sight.observe(this.el)
  },
  destroyed() {
    this.sight.disconnect()
  }
}

export default Brew
