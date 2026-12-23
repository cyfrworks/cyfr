// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

// Centered "Loading…" overlay for live navigations.
//
// Listens for Phoenix's built-in phx:page-loading-start / phx:page-loading-stop
// window events and toggles `hidden` on its own element, whose `waits`
// (app.css) keeps it unseen while a move is quick.
//
// The same events fire for human-driven <.link navigate> clicks AND for the
// data-phx-link anchors that the Aqua intent dispatcher synthesizes, so this
// one hook covers both.

const PageLoadingIndicator = {
  mounted() {
    this._onStart = () => this.el.classList.remove("hidden")
    this._onStop = () => this.el.classList.add("hidden")

    window.addEventListener("phx:page-loading-start", this._onStart)
    window.addEventListener("phx:page-loading-stop", this._onStop)
  },

  destroyed() {
    window.removeEventListener("phx:page-loading-start", this._onStart)
    window.removeEventListener("phx:page-loading-stop", this._onStop)
  }
}

export default PageLoadingIndicator
