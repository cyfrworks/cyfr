# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.Tincture.RulesTest do
  @moduledoc """
  The frame's rules: the served types, the capabilities and what each
  opens in the sandbox and the permissions policy (never a forbidden
  token), the entry page's policy derived against the frame facts
  `tests/browser/README.md` records, the templates and the lockfile rule,
  and the declaration grammar — a capability the rules do not list, a
  placement, a stream no provider declares, and a feed's write or the
  layout's among the system actions each refused. A canvas is its
  version's own page on the vanilla or the react template, and is held
  tighter: its policy is the one string the plan names, naming only its
  own files, the SDK's one path and its open's data path, its sandbox is
  scripts and forms alone, each declaration it may not make is refused with its own
  sentence, its page is among its files, and it reads only streams that
  declare a shape, each feed by its name; a stream that declares a shape
  is a canvas's alone. A frame connects to CYFR alone: a manifest that
  declares `tincture.connect` is refused, and no policy names another
  origin. The facade answers what the module answers.
  """

  use ExUnit.Case, async: true

  alias Compendium.Tincture.Rules
  alias Prima.Manifest.Tincture

  @root Path.expand("../../../../..", __DIR__)
  @endpoint "https://cyfr.test"
  @nonce "bm9uY2Utb2YtdGhlLXBhZ2U"
  # The path a private version's files are served under.
  @files "/_s/Y3JlZGVudGlhbC1vZi1hcHA/local/app/1.0.0/"
  @opts %{endpoint: @endpoint, nonce: @nonce, files: @files}

  # The sandbox tokens no frame ever carries, whatever it is granted.
  @forbidden ~w(
    allow-same-origin
    allow-top-navigation allow-top-navigation-by-user-activation
    allow-top-navigation-to-custom-protocols
    allow-popups allow-popups-to-escape-sandbox
  )

  @runs "r:local.runs"

  # The tincture block of an app, or of a desktop on the vanilla template.
  defp app_or_desktop(tincture, false), do: tincture

  defp app_or_desktop(tincture, true),
    do: Map.merge(tincture, %{"canvas" => %{}, "entry" => "index.html"})

  defp manifest(tincture),
    do: %{
      "tincture" => tincture,
      "dependencies" => %{"static" => [%{"ref" => @runs, "reason" => "the runs it counts"}]}
    }

  describe "served types" do
    test "every family the frame serves has its type, and the listing's blocked raster is not served" do
      types = Rules.served_types()

      for {ext, mime} <- [
            {".html", "text/html"},
            {".js", "text/javascript"},
            {".css", "text/css"},
            {".json", "application/json"},
            {".map", "application/json"},
            {".woff2", "font/woff2"},
            {".svg", "image/svg+xml"},
            {".png", "image/png"},
            {".wasm", "application/wasm"},
            {".pck", "application/octet-stream"},
            {".ogg", "audio/ogg"},
            {".gltf", "model/gltf+json"},
            {".glb", "model/gltf-binary"},
            {".bin", "application/octet-stream"},
            {".ktx2", "image/ktx2"}
          ] do
        assert types[ext] == mime, "#{ext} is served as #{inspect(types[ext])}"
      end

      refute Map.has_key?(types, ".webp")
      refute Map.has_key?(types, ".db")
    end
  end

  describe "the sandbox and the permissions policy" do
    test "allow-scripts and allow-forms always, and pointer lock only when granted" do
      assert Rules.sandbox_tokens([]) == {:ok, ["allow-scripts", "allow-forms"]}

      assert Rules.sandbox_tokens(["pointer_lock"]) ==
               {:ok, ["allow-scripts", "allow-forms", "allow-pointer-lock"]}

      assert Rules.sandbox_tokens(["fullscreen", "gamepad", "audio_autoplay"]) ==
               {:ok, ["allow-scripts", "allow-forms"]}
    end

    # A tincture's form runs as its author wrote it, whatever the frame is
    # granted; where a form may be sent stays the control: every page
    # policy refuses every form's send.
    test "every frame runs its forms, and every policy refuses their send" do
      grants = [[] | Enum.map(Rules.frame_capabilities(), &[&1])] ++ [Rules.frame_capabilities()]

      for granted <- grants do
        {:ok, tokens} = Rules.sandbox_tokens(granted)
        assert "allow-forms" in tokens, inspect(granted)
      end

      assert "allow-forms" in Rules.canvas_sandbox_tokens()
      assert "allow-forms" in Rules.playground_sandbox_tokens()

      policies = [
        Rules.frame_policy(manifest(%{}), @opts),
        Rules.canvas_page_csp(canvas_opts()),
        Rules.playground_page_csp(%{shell: @endpoint})
      ]

      for policy <- policies do
        d = directives(policy)
        assert d["form-action"] == ["'none'"]
        assert "allow-forms" in d["sandbox"]
      end
    end

    test "the allow attribute names fullscreen, gamepad and autoplay only when granted" do
      assert Rules.allow_attribute([]) == {:ok, ""}
      assert Rules.allow_attribute(["fullscreen"]) == {:ok, "fullscreen"}

      assert Rules.allow_attribute(["gamepad", "audio_autoplay", "fullscreen", "pointer_lock"]) ==
               {:ok, "autoplay; fullscreen; gamepad"}
    end

    test "a capability the rules do not list is refused" do
      for granted <- [["camera"], ["background"], ["pointer_lock", "same_origin"], [:fullscreen]] do
        assert {:error, {:invalid_tincture, _}} = Rules.sandbox_tokens(granted)
        assert {:error, {:invalid_tincture, _}} = Rules.allow_attribute(granted)
      end
    end

    test "no grant emits a forbidden token" do
      all = Rules.frame_capabilities()
      {:ok, tokens} = Rules.sandbox_tokens(all)

      for forbidden <- @forbidden, do: refute(forbidden in tokens)
    end
  end

  describe "the entry page's policy" do
    defp directives(csp) do
      csp
      |> String.split("; ")
      |> Map.new(fn directive ->
        [name | sources] = String.split(directive, " ")
        {name, sources}
      end)
    end

    test "is derived from the declaration and the endpoint, as the plan names each directive" do
      csp = Rules.csp(manifest(%{}), @opts)

      d = directives(csp)
      own = @endpoint <> @files
      assert d["default-src"] == ["'none'"]
      assert d["script-src"] == [own, "'nonce-#{@nonce}'", "'wasm-unsafe-eval'"]
      assert d["worker-src"] == ["blob:", own]

      # The wire's routes, its stream connection over the endpoint's
      # WebSocket origin and the version's own files: CYFR alone.
      assert d["connect-src"] == [
               "https://cyfr.test/_f/v1/action",
               "https://cyfr.test/_f/v1/invoke",
               "wss://cyfr.test/_f/v1/socket",
               @endpoint <> @files
             ]

      # An endpoint served over `http` has its stream connection over `ws`.
      assert Rules.csp(manifest(%{}), %{@opts | endpoint: "http://localhost:4000"})
             |> directives()
             |> Map.fetch!("connect-src") == [
               "http://localhost:4000/_f/v1/action",
               "http://localhost:4000/_f/v1/invoke",
               "ws://localhost:4000/_f/v1/socket",
               "http://localhost:4000" <> @files
             ]

      assert d["frame-ancestors"] == [@endpoint]
      assert d["form-action"] == ["'none'"]
      assert d["object-src"] == ["'none'"]

      assert Rules.csp(manifest(%{}), Map.put(@opts, :shell, "https://shell.test"))
             |> directives()
             |> Map.fetch!("frame-ancestors") == ["https://shell.test"]
    end

    # F9: WebKit sends the person's session cookie with a frame's request
    # to another path of the site, loads an image the session answers and
    # fires a preload's `load` or `error` by whether the path holds a file
    # (tests/hostile-frame-proof, `session_image` and `session_preload_*`),
    # so no directive names the whole endpoint or `'self'`: a script, a
    # style, an image, a font, a sound, a worker or a `<base>` reaches the
    # version's own files, and a fetch the wire's routes beside them;
    # everything else is `'none'`.
    test "an app's page loads nothing of the site but its own files and data path" do
      for endpoint <- [@endpoint, "http://localhost:4000"],
          files <- [@files, "/t/@home/local/app/"] do
        d =
          manifest(%{})
          |> Rules.csp(%{@opts | endpoint: endpoint, files: files})
          |> directives()

        own = endpoint <> files
        socket = String.replace_prefix(endpoint, "http", "ws") <> "/_f/v1/socket"

        assert d["default-src"] == ["'none'"]
        assert d["script-src"] == [own, "'nonce-#{@nonce}'", "'wasm-unsafe-eval'"]
        assert d["worker-src"] == ["blob:", own]
        assert d["style-src"] == [own, "'unsafe-inline'"]
        assert d["img-src"] == [own, "data:", "blob:"]
        assert d["font-src"] == [own]
        assert d["media-src"] == [own, "blob:"]
        assert d["base-uri"] == [own]

        assert d["connect-src"] ==
                 Enum.map(["/_f/v1/action", "/_f/v1/invoke"], &(endpoint <> &1)) ++
                   [socket, own]

        assert Enum.sort(Map.values(Prima.TinctureWire.routes())) ==
                 ["/_f/v1/action", "/_f/v1/invoke"]

        assert Prima.TinctureWire.socket_path() == "/_f/v1/socket"

        for {directive, sources} <- d do
          refute "'self'" in sources, directive
          if directive != "frame-ancestors", do: refute(endpoint in sources, directive)
        end
      end
    end

    test "the document policy is the CSP with the sandbox the declaration opens, whole" do
      opts = @opts
      pointer = manifest(%{"frame" => %{"capabilities" => ["pointer_lock"]}})

      assert Rules.frame_policy(pointer, opts) ==
               Rules.csp(pointer, opts) <>
                 "; sandbox allow-scripts allow-forms allow-pointer-lock"

      assert Compendium.tincture_frame_policy(pointer, opts) == Rules.frame_policy(pointer, opts)

      # A declaration the rules refuse opens nothing beyond scripts and forms.
      refused = manifest(%{"frame" => %{"capabilities" => ["camera"]}})

      assert Rules.frame_policy(refused, opts) ==
               Rules.csp(refused, opts) <> "; sandbox allow-scripts allow-forms"
    end

    test "an origin, a nonce or a files path outside its grammar raises rather than reaching a header" do
      for bad <- ["https://cyfr.test/path", "cyfr.test", "https://cyfr.test; script-src *"] do
        assert_raise ArgumentError, fn -> Rules.csp(%{}, %{@opts | endpoint: bad}) end
      end

      assert_raise ArgumentError, fn -> Rules.csp(%{}, %{@opts | nonce: "x'; y"}) end

      for bad <- [
            "/_s/cred/local/app/1.0.0",
            "_s/cred/",
            "/",
            "/_s/../",
            "/_s/./app/",
            "/_s/a b/",
            "/_s/a;b/",
            "/_s/a,b/",
            "/_s/a'/",
            "/_s/%zz/",
            "/_s//app/",
            nil
          ] do
        assert_raise ArgumentError, fn -> Rules.csp(%{}, %{@opts | files: bad}) end
      end
    end

    # The canvas policy is its own function; every other tincture's page is
    # served under the frame policy alone, byte for byte.
    test "a tincture that is no canvas keeps its policy byte for byte" do
      own = @endpoint <> @files

      assert Rules.csp(manifest(%{}), @opts) ==
               "default-src 'none'; " <>
                 "script-src #{own} 'nonce-#{@nonce}' 'wasm-unsafe-eval'; " <>
                 "worker-src blob: #{own}; style-src #{own} 'unsafe-inline'; " <>
                 "img-src #{own} data: blob:; font-src #{own}; " <>
                 "media-src #{own} blob:; " <>
                 "connect-src https://cyfr.test/_f/v1/action https://cyfr.test/_f/v1/invoke " <>
                 "wss://cyfr.test/_f/v1/socket #{own}; " <>
                 "object-src 'none'; " <>
                 "base-uri #{own}; frame-ancestors https://cyfr.test; form-action 'none'"
    end

    test "honours every frame fact the browser record holds" do
      # Prose wraps; the facts are read with its line breaks folded.
      record =
        @root
        |> Path.join("tests/browser/README.md")
        |> File.read!()
        |> String.replace(~r/\s+/, " ")

      # The facts the rules are frozen against are still the record's.
      assert record =~ "The document's origin is `null` in all three browsers"
      assert record =~ "CSP `connect-src 'self'` does not match the frame's own origin"
      assert record =~ "`<script>` from another tincture's path on the origin"
      assert record =~ "Worker from a `blob:` URL"
      assert record =~ "`script-src` lacks `'wasm-unsafe-eval'`"
      # A form runs, its submit handler included, and its send is refused
      # by `form-action 'none'` alone, before any request leaves.
      assert record =~
               ~s(violates the following Content Security Policy directive: "form-action 'none'")

      assert record =~ "its submit handler calling `preventDefault()` | allowed: the handler ran"

      d = directives(Rules.csp(manifest(%{}), @opts))

      # A null-origin frame's fetch: paths of the endpoint by name, never 'self'.
      assert (@endpoint <> @files) in d["connect-src"]
      refute "'self'" in d["connect-src"]
      # A blob worker and WebAssembly are permitted.
      assert "blob:" in d["worker-src"]
      assert "'wasm-unsafe-eval'" in d["script-src"]
      # A form runs (its submit handler, the record's `form_handler` row)
      # and its send is refused by the policy alone.
      assert d["form-action"] == ["'none'"]
      {:ok, tokens} = Rules.sandbox_tokens(Rules.frame_capabilities())
      assert "allow-forms" in tokens
      refute "allow-same-origin" in tokens
      # A script from another tincture's path runs under `script-src
      # 'self'` (the record), so `script-src` names the version's own files.
      assert (@endpoint <> @files) in d["script-src"]
      refute "'self'" in d["script-src"]
    end
  end

  describe "templates and the lockfile" do
    test "vanilla, Vite and React, each with its entry" do
      assert Enum.map(Rules.templates(), & &1.name) == ~w(vanilla vite react)

      for %{build: build, entry: entry} <- Rules.templates() do
        assert entry == if(build, do: "dist/index.html", else: "index.html")
      end
    end

    test "a built tincture ships its lockfile; an unbuilt one need not" do
      assert Rules.lockfile() == "package-lock.json"
      assert Rules.lockfile_required?(manifest(%{"build" => %{"tool" => "vite"}}))
      refute Rules.lockfile_required?(manifest(%{"entry" => "index.html"}))
      refute Rules.lockfile_required?(%{})
    end
  end

  describe "the declaration" do
    @declared %{
      "frame" => %{
        "capabilities" => ["pointer_lock"],
        "background" => true,
        "size" => %{"preferred" => %{"w" => 400, "h" => 640}, "tile" => "right"}
      },
      "actions" => ["execution.list"],
      "streams" => [%{"name" => "executions.deltas", "subject" => "*"}]
    }

    @deltas %Prima.Provider.Stream{
      name: "executions.deltas",
      topic: :execution_events,
      projection: ["seq", "delta"],
      subject: ~S"\Aexec_[a-z0-9-]{1,64}\z",
      deadline_bound: 600
    }

    test "a declaration that keeps the rules is answered as the struct" do
      assert {:ok, %Tincture{} = decl} = Rules.validate_declaration(manifest(@declared))
      assert decl.frame.background
      assert Compendium.tincture_declaration(manifest(@declared)) == {:ok, decl}

      assert {:ok, %Tincture{streams: [], actions: []}} =
               Rules.validate_declaration(manifest(%{"entry" => "index.html"}))
    end

    test "a capability the rules do not list, or any placement, is refused" do
      for frame <- [
            %{"capabilities" => ["camera"]},
            %{"capabilities" => ["background"]},
            %{"placement" => "sidebar"}
          ] do
        assert {:error, {:invalid_tincture, _}} =
                 Rules.validate_declaration(manifest(Map.put(@declared, "frame", frame)))
      end
    end

    test "frame.placement is refused whatever it names: a desktop is a declaration with the block" do
      for placement <- ["canvas", "float", "desktop"] do
        assert Rules.validate_declaration(manifest(%{"frame" => %{"placement" => placement}})) ==
                 {:error,
                  {:invalid_tincture, "tincture.frame declares unknown key(s): placement"}},
               placement
      end
    end

    test "a size hint is held to its bounds at publish, and an app's hint within them is kept" do
      assert {:ok, %Tincture{frame: %{size: size}}} =
               Rules.validate_declaration(manifest(@declared))

      assert size == %Prima.Manifest.Tincture.Size{preferred: %{w: 400, h: 640}, tile: "right"}

      for hint <- [
            %{"min" => %{"w" => 99, "h" => 100}},
            %{"preferred" => %{"w" => 4001, "h" => 100}},
            %{"aspect" => %{"w" => 0, "h" => 1}},
            %{"tile" => "bottom"},
            %{"max" => %{"w" => 100, "h" => 100}}
          ] do
        assert {:error, {:invalid_tincture, "tincture.frame.size" <> _}} =
                 Rules.validate_declaration(manifest(%{"frame" => %{"size" => hint}})),
               inspect(hint)
      end
    end

    for action <- ~w(feed.bind feed.remove feed.press) do
      test "#{action} among the system actions is refused, for an app and a desktop" do
        action = unquote(action)

        sentence =
          "tincture.actions names #{action}: a tincture never binds, removes or presses a feed; the person does"

        for desktop? <- [false, true] do
          tincture = app_or_desktop(%{"actions" => ["execution.list", action]}, desktop?)

          assert Rules.validate_declaration(%{"tincture" => tincture}) ==
                   {:error, {:invalid_tincture, sentence}},
                 inspect(desktop?)
        end

        # Reading the feeds is not one of them.
        assert {:ok, _} =
                 Rules.validate_declaration(
                   manifest(Map.put(@declared, "actions", ["execution.list", "feed.list"]))
                 )
      end
    end

    test "layout.edit among the system actions is refused, for an app and a desktop" do
      sentence = "tincture.actions names layout.edit: a tincture never writes the person's layout"

      for desktop? <- [false, true] do
        tincture = app_or_desktop(%{"actions" => ["execution.list", "layout.edit"]}, desktop?)
        manifest = %{"tincture" => tincture}

        assert Rules.validate_declaration(manifest) == {:error, {:invalid_tincture, sentence}},
               inspect(desktop?)

        assert Compendium.tincture_declaration(manifest) ==
                 {:error, {:invalid_tincture, sentence}}
      end

      # Reading the layout is not refused here.
      assert {:ok, _} =
               Rules.validate_declaration(
                 manifest(Map.put(@declared, "actions", ["execution.list", "layout.get"]))
               )
    end

    for action <- ["schedule.create", "schedule.update"] do
      test "#{action} among the system actions is refused, for an app and a desktop" do
        action = unquote(action)

        sentence =
          "tincture.actions names #{action}: a tincture never creates or changes a schedule"

        for desktop? <- [false, true] do
          tincture = app_or_desktop(%{"actions" => ["execution.list", action]}, desktop?)
          manifest = %{"tincture" => tincture}

          assert Rules.validate_declaration(manifest) == {:error, {:invalid_tincture, sentence}},
                 inspect(desktop?)

          assert Compendium.tincture_declaration(manifest) ==
                   {:error, {:invalid_tincture, sentence}}
        end
      end
    end

    test "every tool only an agent asks for is refused among the system actions; a schedule's other actions are not" do
      for tool <- Prima.Manifest.Caps.agent_only_tools() do
        assert {:error, {:invalid_tincture, "tincture.actions names " <> _}} =
                 Rules.validate_declaration(
                   manifest(Map.put(@declared, "actions", ["execution.list", tool]))
                 ),
               tool
      end

      for action <- ["schedule.list", "schedule.get", "schedule.delete", "schedule.pause"] do
        assert {:ok, _} =
                 Rules.validate_declaration(
                   manifest(Map.put(@declared, "actions", ["execution.list", action]))
                 ),
               action
      end
    end

    test "a frame may invoke a reagent its dependencies.static names, and no other" do
      declared = manifest(@declared)

      refute Rules.invokes?(declared, "r:local.stripe")
      assert Rules.invokes?(declared, "r:local.runs:1.0.0")
      assert Rules.invokes?(declared, "r:local.runs")
      refute Rules.invokes?(declared, "r:local.runs-two")
      refute Rules.invokes?(declared, nil)
      assert Compendium.tincture_invokes?(declared, @runs)

      pinned = %{
        "dependencies" => %{"static" => ["r:local.runs:1.0.0"]}
      }

      refute Rules.invokes?(pinned, "r:local.runs:2.0.0")
      assert Rules.invokes?(pinned, "r:local.runs")
    end

    test "a tincture that is no canvas keeps its dependencies and capabilities" do
      assert {:ok, _} =
               Rules.validate_declaration(
                 manifest(%{"frame" => %{"capabilities" => ["pointer_lock"]}})
               )
    end

    test "a malformed block is refused as the shapes refuse it" do
      assert {:error, {:invalid_tincture, _}} =
               Rules.validate_declaration(manifest(%{"streams" => "nope"}))
    end

    test "a stream a provider does not declare is refused, and a subject the stream does not take" do
      {:ok, decl} = Rules.validate_declaration(manifest(@declared))

      assert Rules.check_streams(decl, [@deltas]) == :ok
      assert Compendium.tincture_check_streams(decl, [@deltas]) == :ok

      assert {:error, {:invalid_tincture, sentence}} = Rules.check_streams(decl, [])
      assert sentence =~ "no provider declares"

      literal = %{
        decl
        | streams: [%Tincture.Stream{name: "executions.deltas", subject: "exec_1"}]
      }

      assert Rules.check_streams(literal, [@deltas]) == :ok

      wrong = %{decl | streams: [%Tincture.Stream{name: "executions.deltas", subject: "other"}]}
      assert {:error, {:invalid_tincture, _}} = Rules.check_streams(wrong, [@deltas])

      none = %{decl | streams: [%Tincture.Stream{name: "executions.deltas", subject: nil}]}
      assert {:error, {:invalid_tincture, _}} = Rules.check_streams(none, [@deltas])

      subjectless = %{@deltas | subject: nil}
      assert {:error, {:invalid_tincture, _}} = Rules.check_streams(decl, [subjectless])
      assert Rules.check_streams(none, [subjectless]) == :ok

      # A holder-bound stream is declared with no subject: the gate
      # supplies the holder's own, and a declared one is refused.
      held = %{@deltas | bind: :holder}
      assert Rules.check_streams(none, [held]) == :ok
      assert {:error, {:invalid_tincture, _}} = Rules.check_streams(decl, [held])
      assert {:error, {:invalid_tincture, _}} = Rules.check_streams(literal, [held])
    end
  end

  describe "a canvas's policy" do
    @shell "https://shell.test"
    @credential "assetcred_0123456789abcdef"
    @frame "frm_canvas_0001"
    @sdk "/_c/v1/sdk/0123456789abcdef.js"

    defp canvas_opts(overrides \\ %{}) do
      Map.merge(
        %{
          endpoint: @endpoint,
          shell: @shell,
          asset_credential: @credential,
          frame_id: @frame,
          sdk_path: @sdk
        },
        overrides
      )
    end

    test "is exactly the plan's policy: the version's files, the SDK's path and the open's data path" do
      files = "https://cyfr.test/_s/#{@credential}/"
      data = "wss://cyfr.test/_f/v1/o/#{@frame}/"

      policy = Rules.canvas_page_csp(canvas_opts())

      assert policy ==
               "default-src 'none'; script-src #{files} https://cyfr.test#{@sdk}; " <>
                 "style-src #{files} 'unsafe-inline'; worker-src blob: #{files}; " <>
                 "img-src #{files} data: blob:; font-src #{files}; media-src #{files}; " <>
                 "connect-src #{data} #{files}; frame-src 'none'; object-src 'none'; " <>
                 "base-uri #{files}; form-action 'none'; frame-ancestors #{@shell}; " <>
                 "sandbox allow-scripts allow-forms"

      assert files == @endpoint <> "/" <> Prima.TinctureUrl.asset_prefix() <> "/#{@credential}/"
      assert data == "wss://cyfr.test" <> Prima.TinctureWire.data_path(@frame)
      assert Compendium.tincture_canvas_page_csp(canvas_opts()) == policy

      # An endpoint served over `http` has its stream connection over `ws`.
      assert Rules.canvas_page_csp(canvas_opts(%{endpoint: "http://localhost:4000"}))
             |> directives()
             |> Map.fetch!("connect-src") == [
               "ws://localhost:4000" <> Prima.TinctureWire.data_path(@frame),
               "http://localhost:4000/_s/#{@credential}/"
             ]
    end

    test "weakens nothing: no 'self', no nonce, no inline script, no host source but its own" do
      policy = Rules.canvas_page_csp(canvas_opts())
      d = directives(policy)

      refute policy =~ "'self'"
      refute policy =~ "nonce"
      refute policy =~ "unsafe-eval"
      refute policy =~ "wasm-unsafe-eval"
      refute String.ends_with?(policy, "; ")

      # Scripts are the version's files and the SDK's one path, never an
      # origin, an inline script or a nonce.
      assert d["script-src"] == [
               "https://cyfr.test/_s/#{@credential}/",
               "https://cyfr.test" <> @sdk
             ]

      # An inline style is the one inline allowance.
      inline = for {name, sources} <- d, "'unsafe-inline'" in sources, do: name
      assert inline == ["style-src"]

      allowed = [
        "https://cyfr.test/_s/#{@credential}/",
        "https://cyfr.test" <> @sdk,
        "wss://cyfr.test/_f/v1/o/#{@frame}/",
        @shell
      ]

      hosts =
        for {_directive, sources} <- d,
            source <- sources,
            String.contains?(source, "://"),
            uniq: true,
            do: source

      assert Enum.sort(hosts) == Enum.sort(allowed)

      # No source is a whole origin: each names a path under it.
      for host <- hosts -- [@shell], do: assert(URI.parse(host).path not in [nil, "", "/"])

      # The open's stream connection and its own files are the only
      # connections; a `<base>` names its own files alone; the shell alone
      # may frame it; the sandbox is the canvas's tokens.
      assert d["connect-src"] == [
               "wss://cyfr.test/_f/v1/o/#{@frame}/",
               "https://cyfr.test/_s/#{@credential}/"
             ]

      assert d["base-uri"] == ["https://cyfr.test/_s/#{@credential}/"]
      assert d["frame-ancestors"] == [@shell]
      assert d["frame-src"] == ["'none'"]
      assert d["sandbox"] == Rules.canvas_sandbox_tokens()
      assert d["default-src"] == ["'none'"]

      # Another open's policy names another data path.
      other = directives(Rules.canvas_page_csp(canvas_opts(%{frame_id: "frm_canvas_0002"})))
      refute other["connect-src"] == d["connect-src"]
    end

    test "a value outside its grammar raises, and the sentence names no value" do
      canary = "CANARYcredential0123456789"

      for {key, bad} <- [
            endpoint: "https://cyfr.test/#{canary}",
            shell: "#{canary}; script-src *",
            asset_credential: canary <> "/..",
            asset_credential: "." <> canary,
            frame_id: canary <> "/x",
            frame_id: "short",
            sdk_path: canary <> ".js",
            sdk_path: "/_c/v1/sdk/../" <> canary,
            sdk_path: "/_c/v1/sdk/#{canary}.js; script-src *",
            sdk_path: "https://cdn.example/#{canary}.js"
          ] do
        error =
          assert_raise ArgumentError, fn -> Rules.canvas_page_csp(canvas_opts(%{key => bad})) end

        refute Exception.message(error) =~ canary
        refute Exception.message(error) =~ "CANARY"
      end

      error =
        assert_raise ArgumentError, fn ->
          Rules.canvas_page_csp(Map.delete(canvas_opts(%{asset_credential: canary}), :sdk_path))
        end

      refute Exception.message(error) =~ canary
    end

    test "a canvas's sandbox is scripts and forms alone, never with the same origin" do
      assert Rules.canvas_sandbox_tokens() == ["allow-scripts", "allow-forms"]
      assert Compendium.tincture_canvas_sandbox_tokens() == ["allow-scripts", "allow-forms"]

      for token <- Rules.canvas_sandbox_tokens(), do: refute(token in @forbidden)
    end

    test "a canvas page's connection allowlist names the origin that served it" do
      assert Rules.canvas_connection_allowlist() == "(response-origin)"

      assert Compendium.tincture_canvas_connection_allowlist() ==
               Rules.canvas_connection_allowlist()
    end
  end

  describe "the playground's policy" do
    @playground_shell "https://shell.test"

    test "is exactly K8's sealed policy: inline only, no address, framed by the shell alone" do
      policy = Rules.playground_page_csp(%{shell: @playground_shell})

      assert policy ==
               "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; " <>
                 "img-src data: blob:; font-src data: blob:; media-src data: blob:; " <>
                 "connect-src 'none'; frame-src 'none'; object-src 'none'; base-uri 'none'; " <>
                 "form-action 'none'; frame-ancestors #{@playground_shell}; " <>
                 "sandbox allow-scripts allow-forms"

      assert Compendium.tincture_playground_page_csp(%{shell: @playground_shell}) == policy
    end

    test "names no address but the shell's, and nothing but scripts runs" do
      policy = Rules.playground_page_csp(%{shell: @playground_shell})
      d = directives(policy)

      refute policy =~ "'self'"
      refute policy =~ "nonce"
      refute policy =~ "unsafe-eval"
      refute policy =~ "wasm-unsafe-eval"
      refute policy =~ "*"

      hosts = for {_name, sources} <- d, source <- sources, source =~ "://", do: source
      assert hosts == [@playground_shell]
      assert d["frame-ancestors"] == [@playground_shell]

      for directive <- ~w(connect-src frame-src form-action base-uri default-src object-src),
          do: assert(d[directive] == ["'none'"], directive)

      for directive <- ~w(img-src font-src media-src),
          do: assert(d[directive] == ["data:", "blob:"], directive)

      # Inline scripts and styles are the page; no URL is a script, so no
      # worker starts either.
      assert d["script-src"] == ["'unsafe-inline'"]
      assert d["style-src"] == ["'unsafe-inline'"]
      refute Map.has_key?(d, "worker-src")

      # In Chromium no connection leaves either, not even to CYFR's origin,
      # which a canvas page's allowlist admits.
      assert Rules.playground_connection_allowlist() == "()"
      assert Compendium.tincture_playground_connection_allowlist() == "()"
      refute Rules.playground_connection_allowlist() == Rules.canvas_connection_allowlist()

      assert d["sandbox"] == Rules.playground_sandbox_tokens()
      assert Rules.playground_sandbox_tokens() == ["allow-scripts", "allow-forms"]
      assert Compendium.tincture_playground_sandbox_tokens() == ["allow-scripts", "allow-forms"]
      for token <- Rules.playground_sandbox_tokens(), do: refute(token in @forbidden)
    end

    test "a shell outside its grammar raises, and the sentence names no value" do
      canary = "CANARYshell0123456789"

      for bad <- ["#{canary}; script-src *", "https://cyfr.test/#{canary}", nil] do
        error =
          assert_raise ArgumentError, fn -> Rules.playground_page_csp(%{shell: bad}) end

        refute Exception.message(error) =~ "CANARY"
      end

      assert_raise ArgumentError, fn -> Rules.playground_page_csp(%{}) end
    end
  end

  describe "a canvas" do
    @vanilla %{"entry" => "index.html"}
    @react %{"entry" => "dist/index.html", "build" => %{"tool" => "vite"}}
    @template_sentence "a canvas declares tincture.entry index.html with no tincture.build, " <>
                         "or tincture.entry dist/index.html with tincture.build.tool vite"

    defp canvas(tincture \\ %{}, extra \\ %{}) do
      %{
        "tincture" => Map.merge(Map.put(@vanilla, "canvas", %{}), tincture)
      }
      |> Map.merge(extra)
    end

    defp canvas_refused(manifest, sentence) do
      assert Rules.validate_declaration(manifest) ==
               {:error, {:invalid_tincture, "tincture.canvas: " <> sentence}}

      assert Compendium.tincture_declaration(manifest) == Rules.validate_declaration(manifest)
    end

    defp object_shape(fields) do
      {:ok, shape} =
        Prima.Canvas.Shape.validate(%{
          "type" => "object",
          "fields" => Map.new(fields, &{&1, %{"type" => "json"}})
        })

      shape
    end

    defp canvas_table do
      [
        %Prima.Provider.Stream{
          name: "runs.changes",
          topic: :executions,
          projection: ["kind", "execution_id"],
          deadline_bound: 600,
          shape: object_shape(["kind", "execution_id"])
        },
        %Prima.Provider.Stream{
          name: "feed.results",
          topic: :feeds,
          projection: ["feed", "result"],
          subject: ~S"\A[a-z0-9][a-z0-9-]{0,47}\z",
          deadline_bound: 600,
          shape: object_shape(["feed", "result"]),
          filter: "feed"
        },
        @deltas
      ]
    end

    defp desktop_of(block) do
      {:ok, declaration} = Rules.validate_declaration(canvas(%{"canvas" => block}))
      declaration
    end

    test "that declares acts names the stream of its thread's cards in its data" do
      for data <- [[], ["runs.changes"]] do
        canvas_refused(
          canvas(%{"canvas" => %{"data" => data, "acts" => ["answer.words"]}}),
          "a canvas that declares acts names cards.changes in tincture.canvas.data: " <>
            "it acts on the cards that stream hands it"
        )
      end

      assert %Tincture{desktop: %{acts: ["answer.words", "change.params"]}} =
               desktop_of(%{
                 "data" => ["cards.changes"],
                 "acts" => ["answer.words", "change.params"]
               })

      # A canvas that declares no acts names the stream or not, as it chooses.
      assert %Tincture{desktop: %{acts: []}} = desktop_of(%{"data" => ["runs.changes"]})
    end

    test "a vanilla canvas and a react canvas that keep the rules are answered as the struct" do
      for template <- [@vanilla, @react] do
        assert {:ok, %Tincture{} = decl} =
                 Rules.validate_declaration(
                   canvas(Map.put(template, "canvas", %{"feeds" => ["btc"]}))
                 )

        assert Tincture.canvas?(decl)
        assert decl.streams == [%Tincture.Stream{name: "feed.results", subject: "btc"}]
      end

      # A react canvas is built, so it ships its lockfile; a vanilla one is not.
      assert Rules.lockfile_required?(canvas(@react))
      refute Rules.lockfile_required?(canvas(@vanilla))
    end

    test "a canvas declares one of its two templates' entry and build, and nothing else" do
      for tincture <- [
            %{"entry" => nil},
            %{"entry" => ""},
            %{"entry" => "canvas.js"},
            %{"entry" => "page.html"},
            %{"entry" => "dist/index.html"},
            %{"entry" => "index.html", "build" => %{"tool" => "vite"}},
            %{"entry" => "index.html", "build" => %{}},
            %{"entry" => "dist/index.html", "build" => %{"tool" => "webpack"}},
            %{"entry" => "dist/index.html", "build" => "vite"},
            %{"entry" => "dist/index.html", "build" => %{}},
            %{"entry" => "build/index.html", "build" => %{"tool" => "vite"}}
          ] do
        canvas_refused(canvas(tincture), @template_sentence)
      end
    end

    test "each declaration a canvas may not make is refused with its own sentence" do
      refusals = [
        {canvas(%{}, %{"caps" => %{"egress" => %{"domains" => ["api.example.com"]}}}),
         "a canvas declares no caps.egress"},
        {canvas(%{}, %{"dependencies" => %{"static" => ["r:local.runs"]}}),
         "a canvas declares no dependency on an entry, static or dynamic"},
        {canvas(%{}, %{"dependencies" => %{"dynamic" => %{"discover" => true}}}),
         "a canvas declares no dependency on an entry, static or dynamic"},
        {canvas(%{"frame" => %{"capabilities" => ["fullscreen"]}}),
         "a canvas declares no frame capability"},
        {canvas(%{"actions" => ["execution.list"]}), "a canvas declares no system action"},
        {canvas(%{"frame" => %{"size" => %{"preferred" => %{"w" => 400, "h" => 640}}}}),
         "a canvas declares no size: it fills the screen"},
        {canvas(%{"subjects" => ["run"]}),
         "a canvas declares no tincture.subjects: it is never opened with one"}
      ]

      for {manifest, sentence} <- refusals, do: canvas_refused(manifest, sentence)

      # A react canvas is held to them alike.
      for {manifest, sentence} <- refusals do
        canvas_refused(update_in(manifest, ["tincture"], &Map.merge(&1, @react)), sentence)
      end

      # Each says which: no two kinds of refusal share a sentence.
      sentences = refusals |> Enum.map(&elem(&1, 1)) |> Enum.uniq()
      assert length(sentences) == length(refusals) - 1

      # Declared as empty, each is no declaration at all.
      assert {:ok, _} =
               Rules.validate_declaration(
                 canvas(%{"actions" => []}, %{
                   "dependencies" => %{"static" => []}
                 })
               )
    end

    test "a canvas declaring background is refused" do
      canvas_refused(
        canvas(%{"frame" => %{"background" => true}}),
        "a canvas declares no background: hidden, it reads and acts on nothing"
      )

      assert {:ok, %Tincture{frame: %{background: false}}} =
               Rules.validate_declaration(canvas(%{"frame" => %{"background" => false}}))
    end

    test "a desktop's data are streams that declare a shape and take no subject; its feeds are read by name" do
      table = canvas_table()

      ok = desktop_of(%{"data" => ["runs.changes"], "feeds" => ["btc", "eth"]})
      assert Rules.check_streams(ok, table) == :ok
      assert Compendium.tincture_check_streams(ok, table) == :ok

      subjected = %Prima.Provider.Stream{
        name: "notes.changes",
        topic: :notes,
        projection: ["name"],
        subject: ~S"\A[a-z]{1,8}\z",
        deadline_bound: 600,
        shape: object_shape(["name"])
      }

      # A stream bound to the frame's thread takes its subject from the
      # gate, so a canvas names it with none.
      threaded = %{subjected | bind: :thread}

      assert Rules.check_streams(desktop_of(%{"data" => ["notes.changes"]}), [threaded | table]) ==
               :ok

      for {block, table, sentence} <- [
            {%{"data" => ["executions.deltas"]}, table,
             "tincture.canvas.data names executions.deltas, which a canvas cannot read: " <>
               "the stream declares no shape"},
            {%{"data" => ["builds.progress"]}, table,
             "tincture.canvas.data names builds.progress, which no provider declares"},
            {%{"data" => ["feed.results"]}, table,
             "tincture.canvas.data names feed.results, which is read by name: " <>
               "a canvas names each feed in tincture.canvas.feeds"},
            {%{"data" => ["notes.changes"]}, [subjected | table],
             "tincture.canvas.data names notes.changes, whose subject a canvas would have to name"},
            {%{"feeds" => ["btc"]}, Enum.reject(table, &(&1.name == "feed.results")),
             "tincture.canvas.feeds names feeds, and no provider declares feed.results for a " <>
               "canvas to read them"}
          ] do
        assert Rules.check_streams(desktop_of(block), table) ==
                 {:error, {:invalid_tincture, sentence}},
               inspect(block)
      end
    end

    test "a canvas's files hold its page, and only its page is required of them" do
      vanilla = canvas()
      react = canvas(@react)

      assert Rules.check_canvas_files(vanilla, ["index.html", "app.js", "about.html"]) == :ok

      assert Rules.check_canvas_files(react, [
               "index.html",
               "src/main.tsx",
               "package.json",
               "package-lock.json",
               "dist/index.html",
               "dist/assets/index-abc.js"
             ]) == :ok

      for {manifest, entry, paths} <- [
            {vanilla, "index.html", ["app.js", "dist/index.html"]},
            {vanilla, "index.html", []},
            # A react canvas's page is its build's: its sources alone hold none.
            {react, "dist/index.html", ["index.html", "src/main.tsx", "package.json"]}
          ] do
        assert Rules.check_canvas_files(manifest, paths) ==
                 {:error,
                  {:invalid_tincture,
                   "tincture.canvas: its page #{entry} is not among the " <>
                     "version's files"}}
      end

      # An app's files are no canvas's to hold.
      app = %{"tincture" => %{"frame" => %{"capabilities" => ["pointer_lock"]}}}
      assert Rules.check_canvas_files(app, []) == :ok

      assert Compendium.tincture_check_canvas_files(react, ["index.html"]) ==
               Rules.check_canvas_files(react, ["index.html"])
    end
  end

  describe "a stream that declares a shape" do
    defp declared(frame, entries) do
      {:ok, declaration} =
        Rules.validate_declaration(%{
          "tincture" => %{"frame" => frame, "streams" => entries}
        })

      declaration
    end

    defp shaped_refusal(name),
      do:
        {:error,
         {:invalid_tincture,
          "tincture.streams names #{name}, which declares a shape: " <>
            "a stream that declares a shape is read by a canvas alone, in tincture.canvas.data"}}

    test "is refused in an app, framed or not, whatever its subject" do
      table = canvas_table()

      for frame <- [%{"capabilities" => ["pointer_lock"]}, %{}],
          entry <- [
            %{"name" => "feed.results", "subject" => "btc"},
            %{"name" => "feed.results", "subject" => "*"},
            %{"name" => "runs.changes"}
          ] do
        declaration = declared(frame, [entry])

        assert Rules.check_streams(declaration, table) == shaped_refusal(entry["name"]),
               inspect({frame, entry})

        assert Compendium.tincture_check_streams(declaration, table) ==
                 shaped_refusal(entry["name"])
      end

      # Beside a stream it may open, the shaped one is still named.
      mixed =
        declared(%{}, [
          %{"name" => "executions.deltas", "subject" => "*"},
          %{"name" => "runs.changes"}
        ])

      assert Rules.check_streams(mixed, table) == shaped_refusal("runs.changes")
    end

    test "the schedules' two streams, as the catalog declares them, are a canvas's alone " <>
           "and take no subject" do
      table = Sanctum.Catalog.streams()

      for name <- ["schedules.changes", "schedule_runs.changes"] do
        assert Rules.check_streams(desktop_of(%{"data" => [name]}), table) == :ok, name

        for frame <- [%{"capabilities" => ["pointer_lock"]}, %{}] do
          assert Rules.check_streams(declared(frame, [%{"name" => name}]), table) ==
                   shaped_refusal(name)

          for subject <- ["sch_1", "*"] do
            assert {:error, {:invalid_tincture, _}} =
                     Rules.check_streams(
                       declared(frame, [%{"name" => name, "subject" => subject}]),
                       table
                     ),
                   "#{name} took the subject #{subject}"
          end
        end
      end
    end

    test "an app names frame.state and frame.told, with no subject, and no other that declares one" do
      table = Sanctum.Catalog.streams()

      for frame <- [%{"capabilities" => ["pointer_lock"]}, %{}] do
        both = declared(frame, [%{"name" => "frame.state"}, %{"name" => "frame.told"}])
        assert Rules.check_streams(both, table) == :ok
        assert Compendium.tincture_check_streams(both, table) == :ok

        for name <- ["frame.state", "frame.told"] do
          assert {:error, {:invalid_tincture, _}} =
                   Rules.check_streams(
                     declared(frame, [%{"name" => name, "subject" => "*"}]),
                     table
                   ),
                 "#{name} took a subject"
        end

        for name <- ["cards.changes", "runs.changes", "files.changes"] do
          assert Rules.check_streams(
                   declared(frame, [%{"name" => "frame.state"}, %{"name" => name}]),
                   table
                 ) == shaped_refusal(name)
        end
      end
    end

    test "an app names what its own schedules answered, with no subject, and a canvas never" do
      table = Sanctum.Catalog.streams()
      name = "schedule_answers.changes"
      assert Rules.check_streams(declared(%{}, [%{"name" => name}]), table) == :ok

      for declaration <- [
            declared(%{}, [%{"name" => name, "subject" => "*"}]),
            desktop_of(%{"data" => [name]})
          ],
          do: assert({:error, {:invalid_tincture, _}} = Rules.check_streams(declaration, table))
    end

    test "is a canvas's to declare, and a stream without one stays any tincture's" do
      table = canvas_table()

      canvas = desktop_of(%{"data" => ["runs.changes"], "feeds" => ["btc"]})
      assert Rules.check_streams(canvas, table) == :ok

      for frame <- [%{"capabilities" => ["pointer_lock"]}, %{}] do
        assert Rules.check_streams(
                 declared(frame, [%{"name" => "executions.deltas", "subject" => "*"}]),
                 table
               ) == :ok
      end
    end
  end

  describe "an app's requests" do
    test "a request never names card.act, while thread.send is still asked for" do
      assert Rules.request_operation("card.act") ==
               {:error,
                {:invalid_tincture,
                 "a request for card.act, which no frame reaches but a canvas: a canvas sends " <>
                   "a card's act with cyfr.card"}}

      assert Rules.request_operation("thread.send") == :ok
    end

    test "no app's request asks for an act the person makes on CYFR's own page, one whose answer a request would drop among them" do
      refused =
        ~w(question.answer question.set question.forget schedule.close_answer browser.turn_on
           vault.delete pairing.remove
           registry.tokens_issue registry.sync registry.claim_publisher registry.verify_publisher
           registry.appeal registry.report confirmation.request vault.authorize)

      why = "which no frame asks for: the person does it on CYFR's own page"

      # A positive control: each is a person's own act every other rule
      # admits, an operation outside a run, no read, asking for the
      # person's confirmation, no administrator's and no step of the walk.
      operations =
        for {tool, {_provider, %{operations: operations}}} <- Sanctum.Catalog.operations(),
            %Prima.Operation{action: action} = op <- operations,
            into: %{},
            do: {"#{tool}.#{action}", op}

      for operation <- refused do
        assert %Prima.Operation{consent: :interactive, scope: scope, permission: permission} =
                 op = operations[operation],
               operation

        assert :external in op.planes and op.kind != :read, operation
        assert scope != :platform and permission != :admin, operation
      end

      for operation <- refused do
        assert Rules.request_operation(operation) ==
                 {:error, {:invalid_tincture, "a request for #{operation}, #{why}"}},
               operation

        assert Compendium.desktop_request(Sanctum.TestContext.local(), operation, %{}) ==
                 {:error, {:invalid_argument, "a request for #{operation}, #{why}"}},
               operation
      end

      # The person's other confirmed acts are still asked for.
      for operation <- ["vault.create", "vault.revoke", "pairing.approve"] do
        assert Rules.request_operation(operation) == :ok, operation
      end
    end

    test "a request names a person-only act: an agent-only tool or one that asks for confirmation" do
      for operation <-
            Prima.Manifest.Caps.agent_only_tools() ++ ["vault.create", "thread.archive"] do
        assert Rules.request_operation(operation) == :ok, operation
      end

      for {operation, why} <- [
            {"nothing.here", "names an operation no provider declares"},
            {"schedule.pause", "names an operation that is not the person's own act"},
            {"execution.run", "names an operation that is not the person's own act"},
            {"schedule.delete", "names an operation that is not the person's own act"},
            {"connections.create", "which is an administrator's"},
            {"thread.list", "which is a read"},
            {"source.write", "which runs only inside a run"}
          ] do
        assert {:error, {:invalid_tincture, sentence}} = Rules.request_operation(operation),
               operation

        assert sentence =~ "a request for #{operation}", operation
        assert sentence =~ why, operation
      end
    end
  end

  describe "a desktop's chrome" do
    defp chrome_of(path) do
      {:ok, declaration} =
        Rules.validate_declaration(%{
          "tincture" => %{"entry" => "index.html", "canvas" => %{"chrome" => path}}
        })

      declaration
    end

    defp reader(files), do: &Map.fetch(files, &1)

    defp png(width, height, pad \\ 0),
      do:
        <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, 13::32, "IHDR", width::32, height::32, 8, 6, 0, 0,
          0>> <>
          :binary.copy(<<0>>, pad)

    defp svg(attributes),
      do: ~s|<?xml version="1.0"?>\n<svg xmlns="http://www.w3.org/2000/svg" #{attributes}></svg>|

    defp woff2(pad \\ 0), do: "wOF2" <> :binary.copy(<<0>>, pad)

    defp chrome_check(css, files, path \\ "chrome.css"),
      do: Rules.check_chrome(chrome_of(path), reader(Map.put(files, path, css)))

    test "answers the tokens, nil for a desktop that names none and for an app" do
      assert {:ok, %{"radius" => 8}} = chrome_check(":root { --chrome-radius: 8px; }", %{})

      assert Compendium.tincture_check_chrome(
               chrome_of("chrome.css"),
               reader(%{"chrome.css" => ""})
             ) == {:ok, %{"fonts" => []}}

      {:ok, bare} =
        Rules.validate_declaration(%{"tincture" => %{"entry" => "index.html", "canvas" => %{}}})

      assert Rules.check_chrome(bare, reader(%{})) == {:ok, nil}
      {:ok, app} = Rules.validate_declaration(manifest(%{}))
      assert Rules.check_chrome(app, reader(%{})) == {:ok, nil}
    end

    test "a file that is absent, or outside the grammar, is refused naming the file and its line" do
      assert Rules.check_chrome(chrome_of("chrome.css"), reader(%{})) ==
               {:error,
                {:invalid_tincture,
                 "tincture.canvas.chrome chrome.css is not among the version's files"}}

      assert chrome_check(":root {\n  --chrome-radius: 30px;\n}", %{}, "themes/night.css") ==
               {:error,
                {:invalid_tincture,
                 "tincture.canvas.chrome themes/night.css line 2: --chrome-radius is a whole number of px from 0 to 24"}}
    end

    test "a texture is a PNG or an SVG in the version, at most 512 KiB and 2048 pixels a side" do
      cap = Prima.Manifest.Chrome.file_caps()
      assert cap.bytes == 524_288 and cap.texture_pixels == 2048
      css = ":root { --chrome-texture-title: url(t.png); --chrome-texture-shelf: url(s.svg); }"
      fits = %{"t.png" => png(2048, 1), "s.svg" => svg(~s(width="2048px" height="64"))}

      assert {:ok, %{"texture-title" => "t.png", "texture-shelf" => "s.svg"}} =
               chrome_check(css, fits)

      at_cap = png(16, 16)
      at_cap = at_cap <> :binary.copy(<<0>>, cap.bytes - byte_size(at_cap))
      assert {:ok, _} = chrome_check(css, %{fits | "t.png" => at_cap})

      where = "tincture.canvas.chrome chrome.css"

      for {files, sentence} <- [
            {Map.delete(fits, "t.png"), "#{where}: t.png is not among the version's files"},
            {%{fits | "t.png" => at_cap <> <<0>>},
             "#{where}: t.png is 524289 bytes, over the cap of 524288"},
            {%{fits | "t.png" => png(2049, 16)},
             "#{where}: t.png is 2049 by 16 pixels; a texture is at most 2048 a side"},
            {%{fits | "t.png" => png(16, 0)},
             "#{where}: t.png is 16 by 0 pixels; a texture is at most 2048 a side"},
            {%{fits | "t.png" => "GIF89a"}, "#{where}: t.png is not a PNG image"},
            {%{fits | "s.svg" => svg(~s(width="4096" height="64"))},
             "#{where}: s.svg is 4096 by 64 pixels; a texture is at most 2048 a side"},
            {%{fits | "s.svg" => svg(~s(viewBox="0 0 10 10"))},
             "#{where}: s.svg: an SVG texture's root element says its width and height in pixels"},
            {%{fits | "s.svg" => svg(~s(width="100%" height="64"))},
             "#{where}: s.svg: an SVG texture's root element says its width and height in pixels"},
            {%{fits | "s.svg" => svg(~s(data-width="64" height="64"))},
             "#{where}: s.svg: an SVG texture's root element says its width and height in pixels"},
            {%{
               fits
               | "s.svg" =>
                   ~s(<!DOCTYPE svg [<!ENTITY w "64">]><svg width="64" height="64"></svg>)
             },
             "#{where}: s.svg: an SVG texture's root element says its width and height in pixels"},
            {%{fits | "s.svg" => ~s(<g><svg width="64" height="64"></svg></g>)},
             "#{where}: s.svg: an SVG texture's root element says its width and height in pixels"}
          ] do
        assert chrome_check(css, files) == {:error, {:invalid_tincture, sentence}}, sentence
      end
    end

    # Review of A1, finding 3: a comment holding an svg tag is no root.
    test "SVG texture dimensions come from the actual root" do
      css = ":root { --chrome-texture-title: url(t.svg); }"
      big = ~s(<svg xmlns="http://www.w3.org/2000/svg" width="4096" height="4096"></svg>)
      where = "tincture.canvas.chrome chrome.css: t.svg"

      for prolog <- [
            ~s(<!-- <svg width="1" height="1"> -->\n),
            ~s(<?xml version="1.0"?>\n<!-- <svg width="1" height="1"> -->\n),
            ~s(<?svg width="1" height="1"?>)
          ] do
        assert chrome_check(css, %{"t.svg" => prolog <> big}) ==
                 {:error,
                  {:invalid_tincture,
                   "#{where} is 4096 by 4096 pixels; a texture is at most 2048 a side"}},
               prolog
      end

      # A prolog of a declaration, comments and a byte order mark, then the
      # root with single-quoted attributes, reads as that root.
      fits =
        <<0xEF, 0xBB, 0xBF>> <>
          ~s(<?xml version="1.0"?>\n<!-- logo -->\n<svg width='64px' height='32'></svg>)

      assert {:ok, _} = chrome_check(css, %{"t.svg" => fits})
    end

    test "a font is a WOFF2 in the version, at most 512 KiB, and needs no licence file" do
      css = ~s|@font-face { font-family: "Inter"; src: url("fonts/inter.woff2"); }|

      assert {:ok, %{"fonts" => [%{"src" => "fonts/inter.woff2"}]}} =
               chrome_check(css, %{"fonts/inter.woff2" => woff2()})

      where = "tincture.canvas.chrome chrome.css: fonts/inter.woff2"

      for {files, sentence} <- [
            {%{"fonts/inter.woff2" => "wOFF" <> "rest"}, "#{where} is not a WOFF2 font"},
            {%{"fonts/inter.woff2" => woff2(524_285)},
             "#{where} is 524289 bytes, over the cap of 524288"},
            {%{}, "#{where} is not among the version's files"}
          ] do
        assert chrome_check(css, files) == {:error, {:invalid_tincture, sentence}}, sentence
      end
    end
  end

  describe "the origins a frame connects to" do
    # D14: a page talks to CYFR alone; a reagent reaches another host
    # through its own manifest, the host asking the person.
    test "a manifest that declares connect domains is refused, and connect-src names CYFR alone" do
      declared = manifest(%{"connect" => ["api.example.com", "*.example.org"]})

      assert {:error, {:invalid_manifest, [invalid_tincture: sentence]}} =
               Prima.Manifest.validate(declared, fn _path -> true end)

      assert sentence =~ "tincture.connect is not a key a tincture declares"

      # Even a map that carries the key, which nothing installs, opens no
      # origin beyond the wire's routes, its stream connection and the
      # version's own files.
      assert declared |> Rules.csp(@opts) |> directives() |> Map.fetch!("connect-src") ==
               manifest(%{}) |> Rules.csp(@opts) |> directives() |> Map.fetch!("connect-src")

      assert declared |> Rules.csp(@opts) |> directives() |> Map.fetch!("connect-src") == [
               "https://cyfr.test/_f/v1/action",
               "https://cyfr.test/_f/v1/invoke",
               "wss://cyfr.test/_f/v1/socket",
               @endpoint <> @files
             ]
    end
  end

  test "the facade answers what the rules answer" do
    assert Compendium.tincture_served_types() == Rules.served_types()

    assert Compendium.tincture_sandbox_tokens(["pointer_lock"]) ==
             Rules.sandbox_tokens(["pointer_lock"])

    assert Compendium.tincture_allow_attribute(["gamepad"]) == Rules.allow_attribute(["gamepad"])
    assert Compendium.tincture_templates() == Rules.templates()
    assert Compendium.tincture_lockfile_required?(%{}) == Rules.lockfile_required?(%{})
  end
end
