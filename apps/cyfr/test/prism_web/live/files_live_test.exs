# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.FilesLiveTest.StalledStore do
  @moduledoc false
  # The Local adapter, with every read of a custody copy a publication
  # starts from answering an error while armed: an acceptance commits and
  # its publication cannot start.
  use Arca.Storage.TestDouble

  @armed {__MODULE__, :armed}

  def arm, do: :persistent_term.put(@armed, true)
  def reset, do: :persistent_term.erase(@armed)

  def last_modified(actor, path), do: Arca.Adapters.Local.last_modified(actor, path)

  def get(actor, ["payloads", "receipts" | _] = path) do
    if :persistent_term.get(@armed, false), do: {:error, :eio}, else: super(actor, path)
  end

  def get(actor, path), do: super(actor, path)
end

defmodule PrismWeb.FilesLiveTest do
  @moduledoc """
  The Files page: the folders of the tree in their tiers, the server's
  own storage absent, a file uploaded, opened, edited, downloaded and
  deleted in `data/`, and a shaped folder saying what it is. And sending
  a copy: files picked under `data/` offered to someone the person shares
  an athanor with, the Inbox and the sent offers refreshed as each
  transition is heard on the person's own topic, and a transfer that
  failed told to its recipient.
  """

  use PrismWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]

  alias PrismWeb.FilesLiveTest.StalledStore

  setup %{conn: conn} do
    user = test_user()
    conn = log_in_user(conn, user)
    athanor = seated_athanor()
    ctx = %{Sanctum.TestContext.local() | user_id: user.user_id, athanor_id: athanor.id}
    :ok = Arca.ensure_roots(Sanctum.Context.actor(ctx))
    {:ok, conn: conn, ctx: ctx, route: Sanctum.Tenancy.Athanors.route_slug(athanor)}
  end

  test "more files than an upload takes are said beside it", %{conn: conn} do
    {view, _html} = mount_athanor(conn, "/files?p=data")
    files = for n <- 0..10, do: %{name: "f#{n}.txt", content: "x", type: "text/plain"}

    view |> file_input("#files-upload", :files, files) |> preflight_upload()

    assert has_element?(view, ~s([data-test="upload-refusal"]), "too many files, remove some")
  end

  # I10: the browser's own box says "No file chosen" once LiveView read the
  # choice, so the page says what is chosen, and Upload stands above what a
  # choice adds, never moving under the pointer.
  test "a chosen file is said, and Upload stands where it stood", %{conn: conn} do
    {view, _html} = mount_athanor(conn, "/files?p=data")
    chosen = ~s(#files-upload [data-test="upload-chosen"])
    assert has_element?(view, chosen, "No file chosen")
    before = upload_place(view)

    view
    |> file_input("#files-upload", :files, [%{name: "trip.txt", content: "x", type: "text/plain"}])
    |> preflight_upload()

    assert has_element?(view, chosen, "1 file chosen")
    assert has_element?(view, "#files-upload", "trip.txt")
    assert upload_place(view) == before
  end

  test "Upload with nothing chosen is refused under the picker, until a file is chosen",
       %{conn: conn} do
    {view, _html} = mount_athanor(conn, "/files?p=data")
    under = ~s(#files-upload #files-upload-choice-refusal[role="alert"])
    refute has_element?(view, under)

    view |> element("#files-upload") |> render_submit()
    assert has_element?(view, under, "Choose a file first.")

    assert has_element?(
             view,
             ~s(#files-upload input[type="file"][aria-describedby="files-upload-choice-refusal"])
           )

    # Said once, under the picker, and nowhere else.
    refute has_element?(view, "#files-upload-answer")
    refute has_element?(view, "#flash-error")

    # A file chosen is the form's change, as the browser sends it.
    view
    |> file_input("#files-upload", :files, [%{name: "trip.txt", content: "x", type: "text/plain"}])
    |> preflight_upload()

    view |> element("#files-upload") |> render_change()
    refute has_element?(view, under)
    refute has_element?(view, ~s(#files-upload input[type="file"][aria-describedby]))
  end

  # The browser decides whether a page scrolls sideways; what the page
  # owes it is that a name of one long word may break where it stands.
  test "a chosen file's long name may break, and its × keeps its width", %{conn: conn} do
    {view, _html} = mount_athanor(conn, "/files?p=data")
    name = String.duplicate("weeklycustomerservice", 3) <> ".txt"

    view
    |> file_input("#files-upload", :files, [%{name: name, content: "x", type: "text/plain"}])
    |> preflight_upload()

    row = view |> element(~s(#files-upload [data-test="upload-entry"])) |> render()
    row = LazyHTML.from_fragment(row)

    [named] =
      row |> LazyHTML.query(~s([data-test="upload-entry-name"])) |> LazyHTML.attribute("class")

    assert named =~ "min-w-0" and named =~ "[overflow-wrap:anywhere]"

    [cancel] =
      row |> LazyHTML.query(~s(button[phx-click="cancel_upload"])) |> LazyHTML.attribute("class")

    assert cancel == "icon-button"
  end

  test "the root lists the folders in their tiers and nothing of the server's", %{conn: conn} do
    {view, html} = mount_athanor(conn, "/files")

    # I7: a top folder offers no Delete and says nothing in its place.
    for folder <- ~w(data aqua entries threads notes) do
      assert html =~ "#{folder}/"
      assert delete_row(view, folder) == {false, nil}
    end

    refute html =~ "payloads/"
    refute html =~ "objects/"
    refute html =~ "guest/"
    refute html =~ "files-upload"
  end

  # The notes have no page of their own: they are a section of the Aqua page.
  test "notes/ says where its notes are read and forgotten", %{conn: conn} do
    {_view, html} = mount_athanor(conn, "/files?p=notes")
    assert html =~ "Read or forget them under Notes on the Aqua page."
  end

  # What a person reads on the page, without its paths, scripts or attributes.
  defp read(view) do
    view
    |> render()
    |> LazyHTML.from_document()
    |> LazyHTML.query("#files-page")
    |> LazyHTML.text()
    |> String.replace(~r/\s+/, " ")
  end

  defp answer_in(view, selector),
    do: has_element?(view, selector <> ~s( [data-test="row-answer"]))

  test "the page says in one sentence what it holds, and its top is the person's files", %{
    conn: conn
  } do
    {view, _html} = mount_athanor(conn, "/files")
    assert read(view) =~ "Your files on this CYFR, and Aqua's."
    assert has_element?(view, "#files-crumbs button[phx-value-path='']", "Your files")
  end

  test "each top folder says in one line what it holds and whether files go there", %{conn: conn} do
    {view, _html} = mount_athanor(conn, "/files")

    lines =
      for folder <- ~w(data aqua entries threads notes), into: %{} do
        line =
          view
          |> element(~s(#files-entries tr[data-entry="#{folder}"] [data-test="folder-line"]))
          |> render()
          |> LazyHTML.from_fragment()
          |> LazyHTML.text()
          |> String.trim()

        {folder, line}
      end

    assert lines["data"] == "Files you and Aqua keep. You can add files here."
    assert lines["aqua"] =~ "Aqua's instructions, crew and scrolls"
    assert lines["entries"] =~ "reagents and tinctures"
    assert lines["threads"] =~ "read and delete"
    assert lines["notes"] =~ "Aqua's notes"

    # Only the top says them: inside a folder a row is its name.
    {inside, _html} = mount_athanor(conn, "/files?p=aqua")
    refute has_element?(inside, ~s([data-test="folder-line"]))
  end

  test "nothing a person reads on the page says athanor, shaped, soul or units", %{
    conn: conn,
    ctx: ctx
  } do
    :ok = Arca.put(Sanctum.Context.actor(ctx), ["data", "a.txt"], "x")

    for place <- ["", "data", "aqua", "aqua/scrolls", "entries", "threads", "notes"] do
      {view, _html} = mount_athanor(conn, "/files?p=" <> place)
      settled(view)
      text = read(view)

      for word <- ~w(athanor shaped soul units Inbox) do
        refute text =~ ~r/\b#{word}\b/i, "#{place}/ says #{word}"
      end

      assert text =~ "Sent to you"
      assert text =~ "Nothing lands here until you accept it."
      assert text =~ "You have sent no copies."
    end
  end

  test "a press is answered where it was made: a folder's name under its form, a save beside " <>
         "the file and its row marked, an upload under its form, and the next press clears it",
       %{conn: conn, ctx: ctx} do
    :ok = Arca.put(Sanctum.Context.actor(ctx), ["data", "note.txt"], "one")
    {view, _html} = mount_athanor(conn, "/files?p=data")

    # A folder's name refused: under its field, with no notice.
    view |> element("#files-new-folder") |> render_click()
    view |> form("#files-folder-form", %{"name" => "../up"}) |> render_submit()
    assert has_element?(view, "#files-folder-form [role=alert]", "cannot name a folder")
    refute has_element?(view, "#flash-error")
    view |> element("#files-folder-form button", "Cancel") |> render_click()
    refute render(view) =~ "cannot name a folder"

    # A save: said beside the open file, its row marked, no notice.
    view |> element("#files-entries button", "note.txt") |> render_click()
    view |> element("#files-open button", "Edit") |> render_click()
    view |> form("#files-editor", %{"content" => "two"}) |> render_submit()
    assert has_element?(view, "#files-open [role=status]", "Saved data/note.txt")
    assert has_element?(view, ~s(#files-entries tr.made[data-entry="data/note.txt"]))
    refute has_element?(view, "#flash-info")

    # An upload: its files marked in the listing and said under its form.
    view
    |> file_input("#files-upload", :files, [%{name: "up.txt", content: "x", type: "text/plain"}])
    |> render_upload("up.txt")

    view |> element("#files-upload") |> render_submit()
    assert has_element?(view, "#files-upload [role=status]", "Uploaded 1 file")
    assert has_element?(view, ~s(#files-entries tr.made[data-entry="data/up.txt"]))
    refute has_element?(view, ~s(#files-entries tr.made[data-entry="data/note.txt"]))
    refute has_element?(view, "#files-open [role=status]")
    refute has_element?(view, "#flash-info")
  end

  test "a rename refused is said under its form, and a file renamed is marked where it stands",
       %{conn: conn, ctx: ctx} do
    actor = Sanctum.Context.actor(ctx)
    :ok = Arca.put(actor, ["data", "a.txt"], "a")
    :ok = Arca.put(actor, ["data", "b.txt"], "b")
    {view, _html} = mount_athanor(conn, "/files?p=data")

    view
    |> element("#files-entries button[phx-value-path='data/a.txt']", "Rename")
    |> render_click()

    view |> form("#files-move", %{"name" => "b.txt"}) |> render_submit()
    assert has_element?(view, "#files-move [role=alert]")
    refute has_element?(view, "#flash-error")
    assert {:ok, "a"} = Arca.get(actor, ["data", "a.txt"])

    view |> form("#files-move", %{"name" => "c.txt"}) |> render_submit()
    assert has_element?(view, ~s(#files-entries tr.made[data-entry="data/c.txt"]))
    assert answer_in(view, ~s(#files-entries tr[data-entry="data/c.txt"]))
    refute has_element?(view, "#flash-info")
    assert {:ok, "a"} = Arca.get(actor, ["data", "c.txt"])
  end

  test "a refusal is tied to its field and goes when the field is changed",
       %{conn: conn, ctx: ctx} do
    actor = Sanctum.Context.actor(ctx)
    :ok = Arca.put(actor, ["data", "a.txt"], "a")
    :ok = Arca.put(actor, ["data", "b.txt"], "b")
    {view, _html} = mount_athanor(conn, "/files?p=data")

    # The new folder's name.
    view |> element("#files-new-folder") |> render_click()
    assert has_element?(view, ~s(#files-folder-form label[for="files-folder-name"]))
    view |> form("#files-folder-form", %{"name" => "../up"}) |> render_submit()

    assert has_element?(
             view,
             ~s(#files-folder-name[aria-describedby="files-folder-name-refusal"] ~ #files-folder-name-refusal[role=alert]),
             "cannot name a folder"
           )

    view |> form("#files-folder-form", %{"name" => "up"}) |> render_change()
    refute has_element?(view, "#files-folder-name-refusal")
    refute render(view) =~ "cannot name a folder"
    view |> element("#files-folder-form button", "Cancel") |> render_click()

    # A rename.
    view
    |> element("#files-entries button[phx-value-path='data/a.txt']", "Rename")
    |> render_click()

    assert has_element?(
             view,
             ~s(#files-move label[for="files-move-name"]),
             "Rename data/a.txt to"
           )

    view |> form("#files-move", %{"name" => "b.txt"}) |> render_submit()
    assert has_element?(view, "#files-move-name ~ #files-move-name-refusal[role=alert]")
    view |> form("#files-move", %{"name" => "c.txt"}) |> render_change()
    refute has_element?(view, "#files-move-name-refusal")
    # Submitted again, it is done and nothing refused stands.
    view |> form("#files-move", %{"name" => "c.txt"}) |> render_submit()
    refute has_element?(view, "#files-move-name-refusal")
    refute has_element?(view, "#flash-error")
    assert {:ok, "a"} = Arca.get(actor, ["data", "c.txt"])
  end

  test "every label is tied to its control, and the page starts no call that could leave a press busy" do
    source = File.read!(Path.expand("../../../lib/prism_web/live/files_live.ex", __DIR__))

    for [label] <- Regex.scan(~r/<label\b[^>]*>/s, source) do
      assert label =~ ~r/\bfor=/, "a label tied to no control: #{label}"
    end

    # The upload's and the picker's own refusals describe their forms.
    assert source =~ ~s(aria-describedby="files-upload-answer")
    assert source =~ ~s(aria-describedby="send-copy-answer")
    # Every press is answered in its own reply; none runs off the event.
    refute source =~ ~r/start_async|assign_async|Task\./
  end

  test "each open form has one Cancel, beside its solid button", %{conn: conn, ctx: ctx} do
    :ok = Arca.put(Sanctum.Context.actor(ctx), ["data", "a.txt"], "a")
    {view, _html} = mount_athanor(conn, "/files?p=data")

    cancels = fn form ->
      view
      |> element(form)
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("button")
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
      |> Enum.count(&(&1 == "Cancel"))
    end

    view |> element("#files-new-folder") |> render_click()
    assert cancels.("#files-folder-form") == 1
    refute has_element?(view, "#files-new-folder")

    view
    |> element("#files-entries button[phx-value-path='data/a.txt']", "Rename")
    |> render_click()

    assert cancels.("#files-move") == 1

    view |> element("#files-entries button", "a.txt") |> render_click()
    view |> element("#files-open button", "Edit") |> render_click()
    assert cancels.("#files-editor") == 1
    refute has_element?(view, "#files-open button", "Edit")
  end

  test "data/ takes an upload, opens, edits, downloads and deletes a file", %{
    conn: conn,
    ctx: ctx,
    route: route
  } do
    {view, html} = mount_athanor(conn, "/files?p=data")
    assert html =~ "Nothing here yet"
    assert html =~ ~r/>\s*Aqua can edit\s*</

    view
    |> file_input("#files-upload", :files, [
      %{name: "hello.txt", content: "hello there", type: "text/plain"}
    ])
    |> render_upload("hello.txt")

    html = view |> element("#files-upload") |> render_submit()
    assert html =~ "hello.txt"
    assert {:ok, "hello there"} = Arca.get(Sanctum.Context.actor(ctx), ["data", "hello.txt"])

    # Open shows the text; Edit and Save write it back.
    html = view |> element("#files-entries button", "hello.txt") |> render_click()
    assert html =~ "hello there"

    view |> element("#files-open button", "Edit") |> render_click()

    view
    |> form("#files-editor", %{"content" => "hello again"})
    |> render_submit()

    assert {:ok, "hello again"} = Arca.get(Sanctum.Context.actor(ctx), ["data", "hello.txt"])
    assert render(view) =~ "hello again"

    # The download route streams the bytes as a download.
    response = get(conn, "/a/#{route}/files/download/data/hello.txt")
    assert response.status == 200
    assert response.resp_body == "hello again"
    assert get_resp_header(response, "content-type") == ["text/plain"]
    assert [disposition] = get_resp_header(response, "content-disposition")
    assert disposition =~ ~s(attachment; filename="hello.txt")

    # Delete is asked first; answered, it takes the file, and its open
    # panel, away.
    view |> element("#files-entries button", "Delete") |> render_click()

    assert ask_card(view) == %{
             title: "Delete data/hello.txt?",
             sentence: "It cannot be brought back.",
             label: "Delete"
           }

    assert Arca.exists?(Sanctum.Context.actor(ctx), ["data", "hello.txt"])
    answer_ask(view)
    refute has_element?(view, "#files-entries")
    refute has_element?(view, "#files-open")
    refute Arca.exists?(Sanctum.Context.actor(ctx), ["data", "hello.txt"])
  end

  # A whole 1x1 PNG: its header, one pixel's compressed data and its end.
  @png Base.decode16!(
         "89504E470D0A1A0A0000000D49484452000000010000000108060000001F15C489" <>
           "0000000D49444154789C636068F8FF1F000482027FE7D85A6C0000000049454E44AE426082"
       )

  test "a picture opens in the panel; other bytes and markup, whatever their name, are not drawn",
       %{
         conn: conn,
         ctx: ctx
       } do
    actor = Sanctum.Context.actor(ctx)
    :ok = Arca.put(actor, ["data", "dot.png"], @png)
    :ok = Arca.put(actor, ["data", "fake.png"], <<0, 1, 2, 3, 255>>)

    {view, _html} = mount_athanor(conn, "/files?p=data")

    view |> element("#files-entries button", "dot.png") |> render_click()

    assert view |> element("#files-picture") |> render() =~
             ~s(src="data:image/png;base64,#{Base.encode64(@png)}")

    refute render(view) =~ "Binary content"

    view |> element("#files-entries button", "fake.png") |> render_click()
    refute has_element?(view, "#files-picture")
    assert render(view) =~ "Binary content — download it to open."

    # Markup named as a picture is text, shown as text and never drawn.
    svg = ~s[<svg xmlns="http://www.w3.org/2000/svg"><script>alert(1)</script></svg>]
    html = ~s[<html><body><script>alert(2)</script></body></html>]
    :ok = Arca.put(actor, ["data", "vector.png"], svg)
    :ok = Arca.put(actor, ["data", "page.gif"], html)
    {view, _html} = mount_athanor(conn, "/files?p=data")

    for {name, markup} <- [{"vector.png", svg}, {"page.gif", html}] do
      view |> element("#files-entries button", name) |> render_click()
      refute has_element?(view, "#files-picture")
      refute render(view) =~ "data:image"

      assert view |> element("#files-open pre") |> render() =~
               Phoenix.HTML.html_escape(markup) |> Phoenix.HTML.safe_to_string()
    end
  end

  test "a new folder is held until a file lands there, and Rename and Move relocate a file", %{
    conn: conn,
    ctx: ctx,
    route: route
  } do
    actor = Sanctum.Context.actor(ctx)
    :ok = Arca.put(actor, ["data", "q3.csv"], "a,b\n")

    {view, _html} = mount_athanor(conn, "/files?p=data")

    view |> element("#files-new-folder") |> render_click()
    view |> form("#files-folder-form", %{"name" => "../up"}) |> render_submit()
    assert render(view) =~ "cannot name a folder"

    view |> form("#files-folder-form", %{"name" => "reports"}) |> render_submit()
    assert_patch(view, "/a/#{route}/files?p=data%2Freports")
    assert render(view) =~ "Nothing here yet"

    # Storage holds no empty folder; the page lists the one it holds.
    refute Arca.exists?(actor, ["data", "reports"])
    view |> element("#files-crumbs button", "data") |> render_click()
    assert has_element?(view, "#files-entries button[phx-value-path='data/reports']")

    view
    |> element("#files-entries button[phx-value-path='data/q3.csv']", "Rename")
    |> render_click()

    view |> form("#files-move", %{"name" => "q4.csv"}) |> render_submit()
    assert render(view) =~ "Moved data/q3.csv to data/q4.csv"
    refute Arca.exists?(actor, ["data", "q3.csv"])

    view
    |> element("#files-entries button[phx-value-path='data/q4.csv']", "Move")
    |> render_click()

    view |> form("#files-move", %{"folder" => "data/reports"}) |> render_submit()
    assert render(view) =~ "Moved data/q4.csv to data/reports/q4.csv"
    assert {:ok, "a,b\n"} = Arca.get(actor, ["data", "reports", "q4.csv"])
    refute Arca.exists?(actor, ["data", "q4.csv"])

    # A move onto a name that is taken, or under a file, is refused in words.
    :ok = Arca.put(actor, ["data", "taken.csv"], "t")
    :ok = Arca.put(actor, ["data", "reports", "taken.csv"], "r")
    view |> element("#files-crumbs button", "data") |> render_click()

    view
    |> element("#files-entries button[phx-value-path='data/taken.csv']", "Move")
    |> render_click()

    view |> form("#files-move", %{"folder" => "data/reports"}) |> render_submit()
    assert render(view) =~ "already exists"
    assert {:ok, "t"} = Arca.get(actor, ["data", "taken.csv"])

    # Once a file lands in it, the folder is a stored one: renamed and
    # deleted through storage, leaving nothing of its old name behind.
    view
    |> element("#files-entries button[phx-value-path='data/reports']", "Rename")
    |> render_click()

    view |> form("#files-move", %{"name" => "archive"}) |> render_submit()
    assert render(view) =~ "Moved data/reports to data/archive"
    refute has_element?(view, "#files-entries button[phx-value-path='data/reports']")
    assert {:ok, "r"} = Arca.get(actor, ["data", "archive", "taken.csv"])

    view
    |> element("#files-entries button[phx-value-path='data/archive']", "Delete")
    |> render_click()

    assert ask_card(view) == %{
             title: "Delete data/archive and everything in it?",
             sentence: "It cannot be brought back.",
             label: "Delete"
           }

    answer_ask(view)
    assert render(view) =~ "Deleted data/archive"
    refute has_element?(view, "#files-entries button[phx-value-path='data/archive']")
    refute Arca.exists?(actor, ["data", "archive", "taken.csv"])
    refute Arca.exists?(actor, ["data", "archive", "q4.csv"])

    # A held folder offers Remove alone, which lets it go with the held
    # folders under it.
    view |> element("#files-new-folder") |> render_click()
    view |> form("#files-folder-form", %{"name" => "outer"}) |> render_submit()
    view |> element("#files-new-folder") |> render_click()
    view |> form("#files-folder-form", %{"name" => "inner"}) |> render_submit()
    assert_patch(view, "/a/#{route}/files?p=data%2Fouter%2Finner")

    view |> element("#files-crumbs button", "data") |> render_click()
    outer = "#files-entries button[phx-value-path='data/outer']"
    assert has_element?(view, outer, "Remove")

    for action <- ~w(Rename Move Delete) do
      refute has_element?(view, outer, action)
    end

    view |> element(outer, "Remove") |> render_click()
    assert render(view) =~ "Removed the empty folder data/outer"
    refute has_element?(view, outer)
    view |> element("#files-new-folder") |> render_click()
    view |> form("#files-folder-form", %{"name" => "outer"}) |> render_submit()
    refute has_element?(view, "#files-entries button[phx-value-path='data/outer/inner']")

    # New folder refuses a name already there, stored or held.
    :ok = Arca.put(actor, ["data", "stored", "f.txt"], "f")
    view |> element("#files-crumbs button", "data") |> render_click()

    for name <- ~w(stored outer) do
      unless has_element?(view, "#files-folder-form"),
        do: view |> element("#files-new-folder") |> render_click()

      view |> form("#files-folder-form", %{"name" => name}) |> render_submit()
      assert render(view) =~ "&#39;#{name}&#39; already exists here — choose another name"
      assert has_element?(view, "#files-folder-form")
    end

    assert {:ok, "f"} = Arca.get(actor, ["data", "stored", "f.txt"])
  end

  test "on a narrow page a row's actions take a line of their own under its name", %{
    conn: conn,
    ctx: ctx
  } do
    :ok = Arca.put(Sanctum.Context.actor(ctx), ["data", "a-long-report-name.csv"], "x")
    {view, _html} = mount_athanor(conn, "/files?p=data")

    page = view |> render() |> LazyHTML.from_document()

    # While the listing (a size container) is narrower than 36rem, a
    # phone's or one beside Aqua's docked panel or beside the preview, the
    # row is a wrapping flex line and the actions cell is a whole line; from
    # 36rem up both are table parts again. The browser's hit test on them is
    # the canvas proof's (aqua_docked).
    assert page
           |> LazyHTML.query("#files-entries tr")
           |> LazyHTML.attribute("class")
           |> Enum.map(&String.trim/1) ==
             ["flex flex-wrap items-center hover:bg-surface-overlay @xl:table-row"]

    assert page
           |> LazyHTML.query("#files-entries td[data-row-actions]")
           |> LazyHTML.attribute("class") ==
             [
               "w-full px-3 pb-2 text-left @xl:table-cell @xl:w-auto @xl:pt-2 @xl:text-right " <>
                 "@xl:whitespace-nowrap"
             ]

    # A name breaks anywhere in a narrow listing; in a wide one between
    # words, and inside a word only where it is longer than the listing.
    assert page
           |> LazyHTML.query("#files-entries td span.font-mono")
           |> LazyHTML.attribute("class") ==
             ["font-mono break-all text-left @xl:break-normal @xl:wrap-anywhere"]

    actions = page |> LazyHTML.query("#files-entries td[data-row-actions] :is(a, button)")

    assert actions |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim())) ==
             ~w(Download Rename Move Delete)

    # An underlined link ends at its last letter: no space is underlined after it.
    download = page |> LazyHTML.query("#files-entries td[data-row-actions] a")
    assert LazyHTML.text(download) == "Download"
  end

  test "the download route knows no folder the page does not show", %{conn: conn, route: route} do
    assert get(conn, "/a/#{route}/files/download/payloads/sha256/abc").status == 404
    assert get(conn, "/a/#{route}/files/download/data/missing.txt").status == 404
    assert get(conn, "/a/#{route}/files/download/data").status == 404
  end

  test "a file missing from a folder the page shows answers a plain 404, not a download",
       %{conn: conn, route: route} do
    response = get(conn, "/a/#{route}/files/download/data/missing.txt")
    assert response.status == 404
    assert get_resp_header(response, "content-disposition") == []
    assert response.resp_body == "Not found"
  end

  test "a folder its own page manages says so, and what comes with CYFR offers no delete and says the store's reason",
       %{conn: conn, ctx: ctx} do
    {view, html} = mount_athanor(conn, "/files?p=entries")
    assert html =~ ~r/>\s*managed by its page\s*</

    # The page it sends a person to is a link: the lite view's menu and
    # Search leave the Compendium out.
    assert has_element?(
             view,
             ~s(a[data-test="files-compendium-page"][href$="/compendium"]),
             "the Compendium"
           )

    {view, html} = mount_athanor(conn, "/files?p=aqua")
    assert html =~ ~r/>\s*managed by its page\s*</
    assert html =~ "Aqua page"
    # The scrolls are switched where they live now, not on Aqua's page.
    assert html =~ "from the Aqua page, and the scrolls there under Tool Permissions."
    assert html =~ "scrolls/"
    assert html =~ "aqua.md"

    # A unit the server ships is never offered a delete the store refuses:
    # its row says why in Delete's place.
    assert delete_row(view, "aqua/aqua.md") ==
             {false, "'aqua/aqua.md' comes with CYFR and cannot be deleted"}

    # The packs are folders of aqua/scrolls/; CYFR's own ships and refuses to go.
    {view, html} = mount_athanor(conn, "/files?p=aqua/scrolls")
    assert html =~ "cyfr/"
    assert html =~ "makes one. A pack you brought in, and cyfr, change only by an update."

    # CYFR's record of a pack is no file of the person's: the folder's
    # listing leaves it out.
    {_view, html} = mount_athanor(conn, "/files?p=aqua/scrolls/cyfr")
    assert html =~ "skills/"
    refute html =~ ".cyfr-pack.json"

    assert delete_row(view, "aqua/scrolls/cyfr") ==
             {false, "'aqua/scrolls/cyfr' comes with CYFR and cannot be deleted"}

    # A pack of the person's own beside it is theirs to delete.
    {:ok, _} =
      Aqua.Providers.Aqua.handle(ctx, %{
        "action" => "skill_create",
        "name" => "mine:how",
        "description" => "d",
        "content" => "c"
      })

    {view, _html} = mount_athanor(conn, "/files?p=aqua/scrolls")
    assert delete_row(view, "aqua/scrolls/mine") == {true, nil}

    {_view, html} = mount_athanor(conn, "/files?p=notes")
    assert html =~ ~r/>\s*read-only\s*</
    refute html =~ "files-upload"
  end

  # A folder inside CYFR's own pack, and a folder that holds units: the
  # store refuses each delete, so the row offers none and says the store's
  # own reason, the one the delete answers.
  for {parent, name} <- [{"aqua/scrolls/cyfr", "skills"}, {"aqua", "scrolls"}] do
    test "#{parent}/#{name} offers no Delete and says the store's reason",
         %{conn: conn, ctx: ctx} do
      path = unquote(parent) <> "/" <> unquote(name)
      {view, _html} = mount_athanor(conn, "/files?p=" <> unquote(parent))

      assert {:error, {:invalid_argument, reason}} =
               Arca.Files.delete(Sanctum.Context.actor(ctx), path)

      assert delete_row(view, path) == {false, reason}
    end
  end

  test "threads/ offers Delete with its confirmation and nothing that writes", %{
    conn: conn,
    ctx: ctx
  } do
    actor = Sanctum.Context.actor(ctx)
    :ok = Arca.put(actor, ["threads", "t1", "m1", "0-a.png"], @png)
    :ok = Arca.put(actor, ["threads", "t1", "m2", "0-b.txt"], "b")

    {view, html} = mount_athanor(conn, "/files?p=threads/t1/m1")
    assert html =~ ~r/>\s*read and delete\s*</
    assert html =~ "the post then says the file was removed"
    refute html =~ "files-upload"
    refute has_element?(view, "#files-new-folder")
    refute has_element?(view, "#files-entries button", "Rename")
    refute has_element?(view, "#files-entries button", "Move")

    assert has_element?(
             view,
             ~s(#files-entries button[phx-value-path="threads/t1/m1/0-a.png"]),
             "Delete"
           )

    # An open file has no Edit.
    view |> element("#files-entries button", "0-a.png") |> render_click()
    assert has_element?(view, "#files-open")
    refute has_element?(view, "#files-open button", "Edit")

    view |> element("#files-entries button", "Delete") |> render_click()

    assert ask_card(view) == %{
             title: "Delete threads/t1/m1/0-a.png?",
             sentence: "It cannot be brought back.",
             label: "Delete"
           }

    assert Arca.exists?(actor, ["threads", "t1", "m1", "0-a.png"])
    answer_ask(view)
    refute has_element?(view, "#files-open")
    refute Arca.exists?(actor, ["threads", "t1", "m1", "0-a.png"])

    # A thread's whole folder goes from its parent.
    {view, _html} = mount_athanor(conn, "/files?p=threads")
    assert has_element?(view, ~s(#files-entries button[phx-value-path="threads/t1"]), "Delete")

    view
    |> element(~s(#files-entries button[phx-value-path="threads/t1"]), "Delete")
    |> render_click()

    assert ask_card(view) == %{
             title: "Delete threads/t1 and everything in it?",
             sentence: "It cannot be brought back.",
             label: "Delete"
           }

    answer_ask(view)
    refute has_element?(view, "#files-entries")
    refute Arca.exists?(actor, ["threads", "t1", "m2", "0-b.txt"])

    # The folder itself is a place, not something listed to delete.
    {view, _html} = mount_athanor(conn, "/files")
    refute has_element?(view, ~s(#files-entries button[phx-value-path="threads"]), "Delete")
  end

  # ---------------------------------------------------------------------------
  # Sending a copy
  # ---------------------------------------------------------------------------

  describe "sending a copy" do
    test "an offer reaches the Inbox as it is made, as names, sizes and its sender, never the " <>
           "bytes, and is accepted into the folder shown or declined",
         %{conn: conn, ctx: ctx} do
      {view, html} = mount_athanor(conn, "/files")
      assert html =~ "Nothing is waiting for you"

      sender = sharing_person!(ctx, name: "Sam Sender")
      put!(sender, "q3.csv", "quarterly figures 4471")
      put!(sender, "notes.txt", "notes body 9902")

      {:ok, %{offer_id: offer_id}} =
        call(sender.ctx, "offer", %{
          "paths" => ["data/q3.csv", "data/notes.txt"],
          "to" => ctx.user_id
        })

      html = settled(view)
      assert has_element?(view, "#offer-#{offer_id}", "q3.csv")
      assert has_element?(view, "#offer-#{offer_id}", "notes.txt")
      assert has_element?(view, "#offer-#{offer_id}", "Sam Sender")

      assert has_element?(
               view,
               "#offer-#{offer_id}",
               PrismWeb.DisplayHelpers.format_bytes(byte_size("quarterly figures 4471"))
             )

      # Before acceptance the recipient holds the names and sizes alone.
      for bytes <- ["quarterly figures 4471", "notes body 9902"] do
        refute html =~ bytes
        refute inspect(assigns(view), limit: :infinity, printable_limit: :infinity) =~ bytes
      end

      # The accept form's folder is the one an acceptance without one lands in.
      assert {:ok, %{inbox: [%{folder: folder} | _]}} = call(ctx, "offers")
      assert has_element?(view, ~s(#accept-#{offer_id} input[name="folder"][value="#{folder}"]))

      view |> form("#accept-#{offer_id}") |> render_submit()

      landed = String.split(folder, "/") ++ [offer_id]
      assert {:ok, "quarterly figures 4471"} = Arca.get(actor(ctx), landed ++ ["q3.csv"])
      assert {:ok, "notes body 9902"} = Arca.get(actor(ctx), landed ++ ["notes.txt"])
      settled(view)
      refute has_element?(view, "#offer-#{offer_id}")

      # The accepted offer stays listed with where it landed, and opens there.
      shown = Enum.join(landed, "/") <> "/"
      assert has_element?(view, "#accepted-#{offer_id}", "Sam Sender")
      assert has_element?(view, "#accepted-#{offer_id}", "landed in")
      assert has_element?(view, "#accepted-#{offer_id}", shown)
      assert has_element?(view, "#accepted-#{offer_id}", "q3.csv")

      # The card's words, its folder among them, may break on a narrow
      # screen, and so may a file's name.
      wraps = ~s([class*="min-w-0"][class*="[overflow-wrap:anywhere]"])
      card = "#accepted-#{offer_id}"
      assert has_element?(view, card <> ~s( [data-test="accepted-said"]) <> wraps, shown)
      assert has_element?(view, card <> ~s( [data-test="accepted-file"] span) <> wraps, "q3.csv")
      view |> element("#accepted-#{offer_id} button", "Open") |> render_click()
      assert has_element?(view, "#files-entries button[phx-value-path='#{shown}q3.csv']")

      # Another offer, declined from the page.
      {:ok, %{offer_id: second}} =
        call(sender.ctx, "offer", %{"paths" => ["data/notes.txt"], "to" => ctx.user_id})

      settled(view)
      view |> element("#offer-#{second} button", "Decline") |> render_click()
      assert settled(view) =~ "Nothing is waiting for you"
      refute has_element?(view, "#offer-#{second}")

      assert {:ok, %{outbox: outbox}} = call(sender.ctx, "offers")
      assert %{status: "declined"} = Enum.find(outbox, &(&1.offer_id == second))
    end

    test "an offer from a person with no display name names them by their one name, never " <>
           "their email",
         %{conn: conn, ctx: ctx} do
      {view, _html} = mount_athanor(conn, "/files")
      sender = sharing_person!(ctx, [])
      record_namespace!(sender)
      name = Sanctum.Tenancy.Users.public_name(Arca.Test.SuiteBoot.instance(), sender.user_id)
      assert name == "@" <> sender.namespace
      put!(sender, "q3.csv", "quarterly figures 4471")

      {:ok, %{offer_id: offer_id}} =
        call(sender.ctx, "offer", %{"paths" => ["data/q3.csv"], "to" => ctx.user_id})

      settled(view)
      assert has_element?(view, "#offer-#{offer_id}", name)
      refute has_element?(view, "#offer-#{offer_id}", sender.email)
    end

    test "files picked under data/ are offered to someone picked from the people sharing a " <>
           "thread, and once accepted the offer shows accepted with no withdraw",
         %{conn: conn, ctx: ctx} do
      recipient = sharing_person!(ctx, name: "Rita Recipient")
      _stranger = test_user(name: "Stan Stranger")
      archived = sharing_person!(ctx, name: "Archie Archived")

      Arca.Test.SharedThreads.close!(archived.thread.id)

      :ok = Arca.put(actor(ctx), ["data", "a.txt"], "alpha")
      :ok = Arca.put(actor(ctx), ["data", "b.txt"], "beta")

      # Only a file under data/ is picked.
      {view, _html} = mount_athanor(conn, "/files?p=aqua")
      refute has_element?(view, ~s(#files-entries input[type="checkbox"]))

      {view, _html} = mount_athanor(conn, "/files?p=data")
      refute has_element?(view, "#files-send-copy")

      for name <- ~w(a.txt b.txt) do
        view
        |> element(~s(#files-entries input[phx-value-path="data/#{name}"]))
        |> render_click()
      end

      assert has_element?(view, "#files-selection", "2 selected")

      html = view |> element("#files-send-copy") |> render_click()
      assert has_element?(view, "#send-copy-form", "Rita Recipient")
      refute html =~ "Stan Stranger"
      refute html =~ "Archie Archived"

      view |> form("#send-copy-form", %{"to" => recipient.user_id}) |> render_submit()
      refute has_element?(view, "#files-selection")

      assert {:ok, %{outbox: [%{offer_id: offer_id} | _] = outbox}} = call(ctx, "offers")
      assert Enum.sort(Enum.map(outbox, & &1.filename)) == ["a.txt", "b.txt"]
      assert Enum.all?(outbox, &(&1.recipient == recipient.user_id))

      settled(view)
      assert has_element?(view, "#sent-#{offer_id}", "Rita Recipient")
      assert has_element?(view, "#sent-#{offer_id} button", "Withdraw")

      # The offer is said under Sent and marked there, with no notice.
      assert has_element?(view, "#files-sent [role=status]", "Offered a copy of 2 files")
      assert has_element?(view, "#sent-#{offer_id}.made")
      refute has_element?(view, "#flash-info")

      # The recipient accepts, in an athanor of theirs; the sender hears it.
      assert {:ok, %{folder: _}} = call(recipient.ctx, "accept", %{"offer_id" => offer_id})
      settled(view)
      assert has_element?(view, "#sent-#{offer_id}", "accepted")
      refute has_element?(view, "#sent-#{offer_id} button", "Withdraw")
    end

    test "a transfer that could not be delivered is told in the Inbox as it fails",
         %{conn: conn, ctx: ctx} do
      sender = sharing_person!(ctx, name: "Sam Sender")
      put!(sender, "lost.csv", "never landed")

      {:ok, %{offer_id: offer_id}} =
        call(sender.ctx, "offer", %{"paths" => ["data/lost.csv"], "to" => ctx.user_id})

      {view, _html} = mount_athanor(conn, "/files")
      stall_publication!()

      # The acceptance commits; its publication cannot start.
      assert {:ok, %{receipts: [%{status: "received"}]}} =
               call(ctx, "accept", %{"offer_id" => offer_id})

      settled(view)
      assert has_element?(view, ~s([data-receipt="#{offer_id}"]), "lost.csv")
      assert has_element?(view, ~s([data-receipt="#{offer_id}"]), "still landing")

      # Received past `file_receipt_days` with no write ever sent: the sweep
      # fails it, and the page hears so.
      {1, _} =
        Arca.Repo.update_all(
          from(r in Arca.Schemas.FileReceipt, where: r.offer_id == ^offer_id),
          set: [inserted_at: DateTime.add(DateTime.utc_now(), -10 * 86_400, :second)]
        )

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, _} = Arca.Retention.FileReceipts.prune(sweeper(ctx), 7, false)
      end)

      settled(view)
      assert has_element?(view, ~s([data-receipt="#{offer_id}"]), "could not be delivered")
      assert has_element?(view, ~s([data-receipt="#{offer_id}"]), "Sam Sender")
      refute has_element?(view, ~s([data-receipt="#{offer_id}"]), "still landing")
    end

    test "an acceptance still landing says so with no Open, then opens where it landed once " <>
           "the sweep lands it beside a folder of the same name",
         %{conn: conn, ctx: ctx, route: route} do
      sender = sharing_person!(ctx, name: "Sam Sender")
      put!(sender, "late.csv", "landed on the sweep")

      {:ok, %{offer_id: offer_id}} =
        call(sender.ctx, "offer", %{"paths" => ["data/late.csv"], "to" => ctx.user_id})

      assert {:ok, %{inbox: [%{folder: into}]}} = call(ctx, "offers")

      # The offer's own folder is taken already, so the delivery lands
      # beside it.
      :ok = Arca.put(actor(ctx), String.split(into, "/") ++ [offer_id, "mine.txt"], "mine")

      {view, _html} = mount_athanor(conn, "/files")
      stall_publication!()
      settled(view)

      view |> form("#accept-#{offer_id}") |> render_submit()
      card = "#accepted-#{offer_id}"
      assert has_element?(view, card, "still landing")
      refute has_element?(view, "#{card} button", "Open")

      StalledStore.reset()
      assert {:ok, 1} = Arca.Retention.FileReceipts.prune(sweeper(ctx), 7, false)

      assert {:ok, "landed on the sweep"} =
               Arca.get(actor(ctx), String.split(into, "/") ++ ["#{offer_id}-2", "late.csv"])

      settled(view)
      refute has_element?(view, card, "still landing")
      assert has_element?(view, card, "landed in a folder under")
      assert has_element?(view, card, into <> "/")

      view |> element("#{card} button", "Open") |> render_click()
      assert_patch(view, "/a/#{route}/files?" <> URI.encode_query(%{"p" => into}))

      assert has_element?(
               view,
               "#files-entries button[phx-value-path='#{into}/#{offer_id}-2']"
             )
    end

    test "an acceptance whose delivery fails says it failed, with no Open",
         %{conn: conn, ctx: ctx} do
      sender = sharing_person!(ctx, name: "Sam Sender")
      put!(sender, "lost.csv", "never landed")

      {:ok, %{offer_id: offer_id}} =
        call(sender.ctx, "offer", %{"paths" => ["data/lost.csv"], "to" => ctx.user_id})

      {view, _html} = mount_athanor(conn, "/files")
      stall_publication!()
      settled(view)

      view |> form("#accept-#{offer_id}") |> render_submit()
      card = "#accepted-#{offer_id}"
      assert has_element?(view, card, "still landing")

      {1, _} =
        Arca.Repo.update_all(
          from(r in Arca.Schemas.FileReceipt, where: r.offer_id == ^offer_id),
          set: [inserted_at: DateTime.add(DateTime.utc_now(), -10 * 86_400, :second)]
        )

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, _} = Arca.Retention.FileReceipts.prune(sweeper(ctx), 7, false)
      end)

      settled(view)
      assert has_element?(view, card, "could not be delivered")
      refute has_element?(view, card, "still landing")
      refute has_element?(view, "#{card} button", "Open")
    end

    test "a failure the page heard settles the card though its read errors, and a receipt " <>
           "retention removed later does not turn it into a landing",
         %{conn: conn, ctx: ctx} do
      sender = sharing_person!(ctx, name: "Sam Sender")
      put!(sender, "lost.csv", "never landed")

      {:ok, %{offer_id: offer_id}} =
        call(sender.ctx, "offer", %{"paths" => ["data/lost.csv"], "to" => ctx.user_id})

      {view, _html} = mount_athanor(conn, "/files")
      stall_publication!()
      settled(view)
      card = "#accepted-#{offer_id}"

      # 1. Accepted; the delivery waits.
      view |> form("#accept-#{offer_id}") |> render_submit()
      assert has_element?(view, card, "still landing")

      # 2. The failure is heard, and the read it asks for cannot answer.
      offers_unreadable(fn ->
        send(view.pid, Cyfr.Bus.FileOffer.new(:failed, offer_id, sender.ctx.user_id, "lost.csv"))
        settled(view)
      end)

      assert has_element?(view, card, "could not be delivered")
      refute has_element?(view, "#{card} button", "Open")

      # 3. Retention removes the failed receipt.
      {1, _} =
        Arca.Repo.update_all(
          from(r in Arca.Schemas.FileReceipt, where: r.offer_id == ^offer_id),
          set: [
            status: "failed",
            updated_at: DateTime.add(DateTime.utc_now(), -30 * 86_400, :second)
          ]
        )

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, _} = Arca.Retention.FileReceipts.prune(sweeper(ctx), 7, false)
      end)

      refute Arca.Repo.exists?(
               from(r in Arca.Schemas.FileReceipt, where: r.offer_id == ^offer_id)
             )

      # 4. A later read lists nothing of it; the card stays failed.
      send(view.pid, :load_offers)
      settled(view)
      assert has_element?(view, card, "could not be delivered")
      refute has_element?(view, card, "landed")
      refute has_element?(view, "#{card} button", "Open")
    end

    test "receipts gone with no sign say the delivery is no longer listed; a landing heard " <>
           "then says it landed",
         %{conn: conn, ctx: ctx} do
      sender = sharing_person!(ctx, name: "Sam Sender")
      put!(sender, "late.csv", "landed")

      {:ok, %{offer_id: offer_id}} =
        call(sender.ctx, "offer", %{"paths" => ["data/late.csv"], "to" => ctx.user_id})

      assert {:ok, %{inbox: [%{folder: into}]}} = call(ctx, "offers")

      {view, _html} = mount_athanor(conn, "/files")
      stall_publication!()
      settled(view)
      card = "#accepted-#{offer_id}"

      view |> form("#accept-#{offer_id}") |> render_submit()
      assert has_element?(view, card, "still landing")

      {1, _} =
        Arca.Repo.delete_all(from(r in Arca.Schemas.FileReceipt, where: r.offer_id == ^offer_id))

      send(view.pid, :load_offers)
      settled(view)
      assert has_element?(view, card, "no longer listed")
      assert has_element?(view, card, into <> "/")
      refute has_element?(view, card, "landed")

      send(view.pid, Cyfr.Bus.FileOffer.new(:landed, offer_id, sender.ctx.user_id, "late.csv"))
      settled(view)
      assert has_element?(view, card, "landed in a folder under")
      assert has_element?(view, card, into <> "/")
      assert has_element?(view, "#{card} button", "Open")
    end

    test "an acceptance made while the offers could not be read expects the files its own " <>
           "receipts name, landing only once every one has",
         %{conn: conn, ctx: ctx} do
      sender = sharing_person!(ctx, name: "Sam Sender")
      put!(sender, "a.txt", "alpha")
      put!(sender, "b.txt", "beta")

      {:ok, %{offer_id: offer_id}} =
        call(sender.ctx, "offer", %{"paths" => ["data/a.txt", "data/b.txt"], "to" => ctx.user_id})

      {view, _html} = mount_athanor(conn, "/files")
      stall_publication!()
      settled(view)
      card = "#accepted-#{offer_id}"

      # 1. A read of the offers fails; the page holds no offers.
      offers_unreadable(fn ->
        send(view.pid, :load_offers)
        settled(view)
      end)

      assert render(view) =~ "Your offers could not be read."

      # 2. The acceptance a form drawn before then sends: two receipts, both waiting.
      render_submit(view, "accept", %{"offer_id" => offer_id})
      assert has_element?(view, card, "still landing")
      assert has_element?(view, card, "a.txt")
      assert has_element?(view, card, "b.txt")

      # 3. One of the two lands: still landing, no Open.
      send(view.pid, Cyfr.Bus.FileOffer.new(:landed, offer_id, sender.ctx.user_id, "a.txt"))
      settled(view)
      assert has_element?(view, card, "still landing")
      refute has_element?(view, card, "landed in")
      refute has_element?(view, "#{card} button", "Open")

      # 4. The other fails: the card says so.
      send(view.pid, Cyfr.Bus.FileOffer.new(:failed, offer_id, sender.ctx.user_id, "b.txt"))
      settled(view)
      assert has_element?(view, card, "could not be delivered")
      refute has_element?(view, "#{card} button", "Open")
    end

    test "a read that errors leaves an accepted card as it was", %{conn: conn, ctx: ctx} do
      sender = sharing_person!(ctx, name: "Sam Sender")
      put!(sender, "late.csv", "landed")

      {:ok, %{offer_id: offer_id}} =
        call(sender.ctx, "offer", %{"paths" => ["data/late.csv"], "to" => ctx.user_id})

      {view, _html} = mount_athanor(conn, "/files")
      stall_publication!()
      settled(view)
      card = "#accepted-#{offer_id}"

      view |> form("#accept-#{offer_id}") |> render_submit()
      before = view |> element(card) |> render()
      assert before =~ "still landing"

      offers_unreadable(fn ->
        send(view.pid, :load_offers)
        settled(view)
      end)

      assert view |> element(card) |> render() == before
      assert render(view) =~ "Your offers could not be read."
    end

    test "a transfer the sweep lands later leaves the Inbox as it lands", %{conn: conn, ctx: ctx} do
      sender = sharing_person!(ctx, name: "Sam Sender")
      put!(sender, "late.csv", "landed on the sweep")

      {:ok, %{offer_id: offer_id}} =
        call(sender.ctx, "offer", %{"paths" => ["data/late.csv"], "to" => ctx.user_id})

      assert {:ok, %{inbox: [%{folder: folder}]}} = call(ctx, "offers")

      {view, _html} = mount_athanor(conn, "/files")
      stall_publication!()

      # The acceptance commits; its publication cannot start.
      assert {:ok, %{receipts: [%{status: "received"}]}} =
               call(ctx, "accept", %{"offer_id" => offer_id})

      settled(view)
      assert has_element?(view, ~s([data-receipt="#{offer_id}"]), "still landing")

      # Storage answers again, and the receipts sweep finishes the transfer.
      StalledStore.reset()
      assert {:ok, 1} = Arca.Retention.FileReceipts.prune(sweeper(ctx), 7, false)

      assert {:ok, "landed on the sweep"} =
               Arca.get(actor(ctx), String.split(folder, "/") ++ [offer_id, "late.csv"])

      html = settled(view)
      refute has_element?(view, ~s([data-receipt="#{offer_id}"]))
      refute html =~ "still landing"
      assert html =~ "Nothing is waiting for you"
    end

    test "the picker lists someone who shares only a thread with the person, and a copy reaches them",
         %{conn: conn, ctx: ctx} do
      rita = test_user(name: "Thread Rita")

      {:ok, thread} =
        Sanctum.SharedThreads.create(Arca.Test.SuiteBoot.instance(), ctx.user_id, "Plans")

      {:ok, :added} =
        Sanctum.SharedThreads.add(Arca.Test.SuiteBoot.instance(), ctx.user_id, thread.id,
          user_id: rita.user_id
        )

      # Someone with no display name is named by the one function that
      # names a person, never by their email (which the picker shows
      # beside the name, as its own line).
      quinn = test_user()

      {:ok, :added} =
        Sanctum.SharedThreads.add(Arca.Test.SuiteBoot.instance(), ctx.user_id, thread.id,
          user_id: quinn.user_id
        )

      {:ok, gone} =
        Sanctum.SharedThreads.create(Arca.Test.SuiteBoot.instance(), ctx.user_id, "Gone")

      ola = test_user(name: "Archived Ola")

      {:ok, :added} =
        Sanctum.SharedThreads.add(Arca.Test.SuiteBoot.instance(), ctx.user_id, gone.id,
          user_id: ola.user_id
        )

      Arca.Test.SharedThreads.close!(gone.id)

      :ok = Arca.put(actor(ctx), ["data", "a.txt"], "alpha")

      {view, _html} = mount_athanor(conn, "/files?p=data")
      view |> element(~s(#files-entries input[phx-value-path="data/a.txt"])) |> render_click()
      html = view |> element("#files-send-copy") |> render_click()
      assert has_element?(view, "#send-copy-form", "Thread Rita")

      quinn_name =
        Sanctum.Tenancy.Users.public_name(Arca.Test.SuiteBoot.instance(), quinn.user_id)

      refute quinn_name == quinn.email
      assert has_element?(view, "#send-copy-form label", quinn_name)
      refute html =~ "Archived Ola"

      view |> form("#send-copy-form", %{"to" => rita.user_id}) |> render_submit()
      assert {:ok, %{outbox: [%{recipient: recipient, filename: "a.txt"}]}} = call(ctx, "offers")
      assert recipient == rita.user_id
    end

    test "a refused read of the people sharing a thread is told, never shown as no one",
         %{conn: conn, ctx: ctx} do
      # The page's context stays fresh across the click, so the event
      # reads nothing of the store before the people read it makes.
      original = Application.get_env(:sanctum, :caller_memo_ttl_ms)
      Application.put_env(:sanctum, :caller_memo_ttl_ms, 60_000)

      on_exit(fn ->
        if original,
          do: Application.put_env(:sanctum, :caller_memo_ttl_ms, original),
          else: Application.delete_env(:sanctum, :caller_memo_ttl_ms)
      end)

      _rita = sharing_person!(ctx, name: "Rita Recipient")
      :ok = Arca.put(actor(ctx), ["data", "a.txt"], "alpha")

      {view, _html} = mount_athanor(conn, "/files?p=data")
      view |> element(~s(#files-entries input[phx-value-path="data/a.txt"])) |> render_click()

      Arca.Repo.query!("ALTER TABLE thread_members RENAME TO thread_members_gone")

      html =
        try do
          view |> element("#files-send-copy") |> render_click()
        after
          Arca.Repo.query!("ALTER TABLE thread_members_gone RENAME TO thread_members")
        end

      refute html =~ "You share no thread with anyone yet."
      refute has_element?(view, "#send-copy-form")
      assert html =~ "Who you share a thread with could not be read."
    end
  end

  # Someone `ctx`'s person seated with them in a shared thread of theirs,
  # working in their own athanor in a session of theirs, with its tree in
  # place.
  defp sharing_person!(ctx, attrs) do
    person = test_user(attrs)
    own = Sanctum.Test.People.athanor!(person.user_id)

    {:ok, thread} =
      Sanctum.SharedThreads.create(
        Arca.Test.SuiteBoot.instance(),
        ctx.user_id,
        "Shared #{person.namespace}"
      )

    {:ok, :added} =
      Sanctum.SharedThreads.add(Arca.Test.SuiteBoot.instance(), ctx.user_id, thread.id,
        user_id: person.user_id
      )

    session =
      Sanctum.Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: person.user_id,
        athanor_id: own.id,
        permissions: Sanctum.Context.person_permissions(),
        scope: :athanor,
        auth_method: :session,
        authenticated: true,
        via: :screen
      )

    :ok = Arca.ensure_roots(Sanctum.Context.actor(session))
    Map.merge(person, %{ctx: session, thread: thread})
  end

  defp put!(who, name, content),
    do: :ok = Arca.put(Sanctum.Context.actor(who.ctx), ["data", name], content)

  defp call(ctx, action, args \\ %{}),
    do: Sanctum.Gate.call_external("file", ctx, Map.put(args, "action", action))

  defp actor(ctx), do: Sanctum.Context.actor(ctx)

  # The retention sweep's actor for the athanor: the server's own, narrowed.
  defp sweeper(ctx),
    do: %{
      Prima.Actor.system(Arca.Test.SuiteBoot.instance())
      | athanor_id: ctx.athanor_id,
        scope: :athanor
    }

  # Storage under `StalledStore` for the rest of the test, its custody
  # reads failing until `StalledStore.reset/0`.
  defp stall_publication! do
    previous = Application.get_env(:arca, :test_storage_adapter)
    Application.put_env(:arca, :test_storage_adapter, StalledStore)
    StalledStore.arm()

    on_exit(fn ->
      StalledStore.reset()

      if previous,
        do: Application.put_env(:arca, :test_storage_adapter, previous),
        else: Application.delete_env(:arca, :test_storage_adapter)
    end)
  end

  # The page once every message already sent to it has been handled.
  # The page's reads of `file.offers` fail while `fun` runs: the receipts
  # table is out of reach, and is back before this returns or raises.
  defp offers_unreadable(fun) do
    ExUnit.CaptureLog.capture_log(fn ->
      Arca.Repo.query!("ALTER TABLE file_receipts RENAME TO file_receipts_gone")

      try do
        fun.()
      after
        Arca.Repo.query!("ALTER TABLE file_receipts_gone RENAME TO file_receipts")
      end
    end)
  end

  defp settled(view) do
    :sys.get_state(view.pid)
    render(view)
  end

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  # Where Upload stands in the upload form: the texts before it.
  defp upload_place(view) do
    html = view |> element("#files-upload") |> render()
    [before | _after] = String.split(html, ~r{<button[^>]*type="submit"})
    before |> LazyHTML.from_fragment() |> LazyHTML.text() |> String.split() |> Enum.join(" ")
  end

  # Whether a row offers Delete, and what it says in its place.
  defp delete_row(view, path) do
    said = ~s([data-delete-refused="#{path}"])

    {has_element?(
       view,
       ~s(#files-entries button[phx-click="ask_delete"][phx-value-path="#{path}"])
     ),
     if has_element?(view, said) do
       view
       |> element(said)
       |> render()
       |> LazyHTML.from_fragment()
       |> LazyHTML.text()
       |> String.trim()
     end}
  end
end
