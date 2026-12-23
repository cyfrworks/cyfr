# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

# The facade roster: for each foundation and domain root, the facade
# modules its Boundary `exports` must hold beyond the additions
# `Cyfr.BoundaryDeclarationsTest` rosters with their reasons. That test
# (`apps/cyfr/test/cyfr/boundary_declarations_test.exs`) is its one reader,
# and it fails when a root's declared exports differ from this list plus
# its additions, so a change to a facade's exports is made here, by hand,
# in the same change.
%{
  "Arca" => [
    "Arca.BrowserTabs",
    "Arca.CanvasPrefs",
    "Arca.CanvasVersions",
    "Arca.Cards",
    "Arca.FencedPublication",
    "Arca.FencedPublication.Change",
    "Arca.FileOffers",
    "Arca.Files",
    "Arca.Layouts",
    "Arca.PlatformSettings",
    "Arca.Retention",
    "Arca.ThreadArrangements"
  ],
  "Sanctum" => [
    "Sanctum.Annotations",
    "Sanctum.Attach",
    "Sanctum.Authority.Manifest",
    "Sanctum.Consent",
    "Sanctum.Decisions",
    "Sanctum.DeviceCerts",
    "Sanctum.Gate",
    "Sanctum.Pairing",
    "Sanctum.Policy.Ceiling",
    "Sanctum.Questions",
    "Sanctum.RegistryCredentials",
    "Sanctum.CallLog",
    "Sanctum.Resources",
    "Sanctum.RunningTasks",
    "Sanctum.Shares",
    "Sanctum.TinctureAccess",
    "Sanctum.VirtualTools",
    "Sanctum.Visibility",
    "Sanctum.Webhook"
  ],
  "Compendium" => ["Compendium.Providers.Entry"],
  "Opus" => [],
  "Aqua" => ["Aqua.Text"]
}
