defmodule Bonfire.Posts.InlineMediaTest do
  @moduledoc """
  Media an author places in a post's body (an image, or a player's link, alone in its paragraph) is attached to the post as usual. Its URL has to reach the stored body as written, so the body can still be matched with its media (see `Bonfire.Files.InlineMedia`), to leave it out of the attachment list and render it where it sits.
  """
  use Bonfire.Posts.DataCase, async: false
  use Bonfire.Common.Utils

  @moduletag :backend

  alias Bonfire.Posts
  alias Bonfire.Files.InlineMedia
  alias Bonfire.Social.PostContents
  alias Bonfire.Me.Fake

  setup do
    # link previews find nothing: these tests are about the body, not unfurling
    Tesla.Mock.mock(fn _ -> %Tesla.Env{status: 404, body: ""} end)

    me = Fake.fake_user!()
    inline = Bonfire.Social.Fake.upload_media(:images, me, "inline")

    # different bytes from `inline`: identical bytes reuse the first upload's stored file and URL
    {:ok, other} =
      Bonfire.Files.upload(
        Bonfire.Files.ImageUploader,
        me,
        Bonfire.Files.Simulation.image_file(),
        %{metadata: %{label: "other"}}
      )

    {:ok, me: me, inline: inline, other: other}
  end

  defp publish!(me, body, media) do
    {:ok, post} =
      Posts.publish(
        current_user: me,
        post_attrs: %{post_content: %{html_body: body}, uploaded_media: media},
        boundary: "public"
      )

    post
  end

  defp stored_body(post) do
    Bonfire.Common.Needles.get!(id(post), skip_boundary_check: true)
    |> repo().maybe_preload(:post_content, force: true)
    |> e(:post_content, :html_body, nil)
  end

  test "an image alone in its paragraph is stored as written, and still matches its media", %{
    me: me,
    inline: inline,
    other: other
  } do
    url = Bonfire.Files.inline_url(inline)
    post = publish!(me, "Intro\n\n![](#{url})\n\nmore", [inline, other])

    assert stored_body(post) =~ "![](#{url})"
    assert InlineMedia.inline_ids(stored_body(post), [inline, other]) == [id(inline)]
  end

  test "a bare URL alone in its paragraph still matches its media", %{me: me, inline: inline} do
    post = publish!(me, "Intro\n\n#{Bonfire.Files.inline_url(inline)}\n\nmore", [inline])

    assert InlineMedia.inline_ids(stored_body(post), [inline]) == [id(inline)]
  end

  test "an image in the middle of a sentence still matches, so it shows once", %{
    me: me,
    inline: inline
  } do
    post = publish!(me, "see ![](#{Bonfire.Files.inline_url(inline)}) here", [inline])

    assert InlineMedia.inline_ids(stored_body(post), [inline]) == [id(inline)]
  end

  test "a link in the middle of a sentence doesn't place its media", %{me: me, inline: inline} do
    post = publish!(me, "see #{Bonfire.Files.inline_url(inline)} here", [inline])

    assert InlineMedia.inline_ids(stored_body(post), [inline]) == []
  end

  test "control: a body without the URL places nothing", %{me: me, inline: inline, other: other} do
    post = publish!(me, "no media in the text", [inline, other])

    assert InlineMedia.inline_ids(stored_body(post), [inline, other]) == []
  end

  test "after an edit, the new body is what places media", %{me: me, inline: inline} do
    url = Bonfire.Files.inline_url(inline)
    post = publish!(me, "Intro\n\n![](#{url})", [inline])
    assert InlineMedia.inline_ids(stored_body(post), [inline]) == [id(inline)]

    assert {:ok, _} = PostContents.edit(me, id(post), %{html_body: "no image now"})
    assert InlineMedia.inline_ids(stored_body(post), [inline]) == []

    assert {:ok, _} = PostContents.edit(me, id(post), %{html_body: "back\n\n![](#{url})"})
    assert InlineMedia.inline_ids(stored_body(post), [inline]) == [id(inline)]
  end

  # one pass over an object's media and body: which media the body places (where it's cut, or an image it shows), the cut parts to render, and the rest for the attachment list
  describe "split/3" do
    defp placed_ids(%{inline_media: inline_media}),
      do: inline_media |> Map.values() |> Enum.map(&id/1) |> Enum.uniq()

    test "a markdown body: an image alone in its paragraph is placed and cut there, the rest is listed",
         %{inline: inline, other: other} do
      url = Bonfire.Files.inline_url(inline)
      split = InlineMedia.split([inline, other], "Intro\n\n![](#{url})\n\nmore")

      assert placed_ids(split) == [id(inline)]
      assert Enum.map(split.unplaced, &id/1) == [id(other)]
      assert {:url, url} in split.parts
    end

    test "a markdown body: an image in the middle of a sentence is placed, so it shows once",
         %{inline: inline} do
      split = InlineMedia.split([inline], "see ![](#{Bonfire.Files.inline_url(inline)}) here")

      assert placed_ids(split) == [id(inline)]
      assert split.unplaced == []
    end

    # it isn't cut, so it shows only as a link in the text: its card stays in the list
    test "a markdown body: a link in the middle of a sentence isn't placed, so it keeps its card",
         %{inline: inline} do
      split = InlineMedia.split([inline], "see #{Bonfire.Files.inline_url(inline)} here")

      assert placed_ids(split) == []
      assert Enum.map(split.unplaced, &id/1) == [id(inline)]
    end

    test "an HTML body: a link alone in its paragraph is placed and cut there, one in a sentence isn't",
         %{inline: inline, other: other} do
      url = Bonfire.Files.inline_url(inline)
      other_url = Bonfire.Files.inline_url(other)

      split =
        InlineMedia.split(
          [inline, other],
          ~s(<p>a</p><p><a href="#{url}">#{url}</a></p><p>see <a href="#{other_url}">it</a> here</p>)
        )

      assert placed_ids(split) == [id(inline)]
      assert Enum.map(split.unplaced, &id/1) == [id(other)]
      assert {:url, url} in split.parts
    end

    # a remote DM's `<img src>` is the origin URL: once the row is filled its own URL is local, and the origin is only in `metadata["urls"]`
    test "an HTML body with the image at its origin URL places the filled row that cached it",
         %{inline: inline, other: other} do
      origin = "https://remote.example/files/dm-image.jpg"
      filled = %{inline | metadata: Map.put(inline.metadata || %{}, "urls", [origin])}
      body = ~s(<p>test 2<img src="#{origin}" alt=""/></p>)

      refute Bonfire.Files.inline_url(filled) == origin

      split = InlineMedia.split([filled, other], body)

      assert placed_ids(split) == [id(inline)]
      assert Enum.map(split.unplaced, &id/1) == [id(other)]
    end

    test "control: a row whose urls don't include the image's source stays unplaced",
         %{inline: inline} do
      filled = %{
        inline
        | metadata:
            Map.put(inline.metadata || %{}, "urls", ["https://remote.example/another.jpg"])
      }

      split =
        InlineMedia.split(
          [filled],
          ~s(<p>test 2<img src="https://remote.example/files/dm-image.jpg" alt=""/></p>)
        )

      assert placed_ids(split) == []
      assert Enum.map(split.unplaced, &id/1) == [id(inline)]
    end

    # a markdown image names the origin just as an HTML `<img src>` does: it shows from the row once the row has its file
    test "a markdown body with the image at its origin URL shows it from the row, in its paragraph or in a sentence",
         %{inline: inline} do
      origin = "https://remote.example/files/dm-md-image.jpg"
      filled = %{inline | metadata: Map.put(inline.metadata || %{}, "urls", [origin])}
      local = Bonfire.Common.Media.media_url(filled)

      refute local == origin

      alone = InlineMedia.split([filled], "Intro\n\n![a cat](#{origin})\n\nmore")

      assert placed_ids(alone) == [id(inline)]
      assert alone.unplaced == []
      assert {:url, local} in alone.parts
      refute inspect(alone.parts) =~ origin

      in_sentence = InlineMedia.split([filled], "see ![a cat](#{origin} \"a title\") here")

      assert placed_ids(in_sentence) == [id(inline)]
      assert [{:html, html}] = in_sentence.parts
      assert html =~ local
      refute html =~ origin
    end

    test "control: a markdown image whose URL is in no row stays as written, next to one that is",
         %{inline: inline} do
      origin = "https://remote.example/files/dm-md-image.jpg"
      unknown = "https://remote.example/files/in-no-row.jpg"
      filled = %{inline | metadata: Map.put(inline.metadata || %{}, "urls", [origin])}
      local = Bonfire.Common.Media.media_url(filled)

      split =
        InlineMedia.split(
          [filled],
          "![](#{origin})\n\n![](#{unknown})\n\nsee [a link](#{origin})"
        )

      assert {:url, local} in split.parts
      html = for {:html, h} <- split.parts, into: "", do: h
      assert html =~ unknown
      # a link is not an image: it keeps its own target
      assert html =~ ~s(href="#{origin}")
    end

    test "control: a body without any of the URLs places nothing and isn't cut",
         %{inline: inline, other: other} do
      split = InlineMedia.split([inline, other], "no media in the text")

      assert split.inline_media == %{}
      assert split.parts == nil
      assert Enum.map(split.unplaced, &id/1) == [id(inline), id(other)]
    end
  end

  # a body names a filled row by its origin URL (`metadata["urls"]`) as `split/3` does: the other functions that match a body with its media agree
  describe "a body with the origin URL of a filled row" do
    @origin "https://remote.example/files/dm-image.jpg"

    defp filled(inline, urls \\ [@origin]),
      do: %{inline | metadata: Map.put(inline.metadata || %{}, "urls", urls)}

    test "placed/2 finds the row", %{inline: inline, other: other} do
      filled = filled(inline)
      refute Bonfire.Files.inline_url(filled) == @origin

      assert [found] =
               InlineMedia.placed(
                 [filled, other],
                 ~s(<p>test 2<img src="#{@origin}" alt=""/></p>)
               )

      assert id(found) == id(inline)

      assert [found] = InlineMedia.placed([filled, other], "Intro\n\n![](#{@origin})\n\nmore")
      assert id(found) == id(inline)
    end

    test "url_map/2 gives the row by the origin URL, and by its own", %{
      inline: inline,
      other: other
    } do
      filled = filled(inline)
      map = InlineMedia.url_map([filled, other], ~s(<p>test 2<img src="#{@origin}" alt=""/></p>))

      assert id(map[@origin]) == id(inline)
      assert id(map[Bonfire.Files.inline_url(filled)]) == id(inline)
      assert map |> Map.values() |> Enum.map(&id/1) |> Enum.uniq() == [id(inline)]
    end

    test "inline_ids/2 finds the row", %{inline: inline, other: other} do
      filled = filled(inline)

      assert InlineMedia.inline_ids("Intro\n\n![](#{@origin})\n\nmore", [filled, other]) ==
               [id(inline)]

      assert InlineMedia.inline_ids("see ![](#{@origin}) here", [filled, other]) ==
               [id(inline)]
    end

    test "control: a row whose urls don't include the origin is not found", %{
      inline: inline,
      other: other
    } do
      filled = filled(inline, ["https://remote.example/another.jpg"])

      assert InlineMedia.placed(
               [filled, other],
               ~s(<p>test 2<img src="#{@origin}" alt=""/></p>)
             ) == []

      assert InlineMedia.url_map([filled, other], ~s(<p><img src="#{@origin}"/></p>)) == %{}

      assert InlineMedia.inline_ids("Intro\n\n![](#{@origin})\n\nmore", [filled, other]) == []
    end
  end

  # the composer writes `upload:<ref>` for a file not uploaded yet: at publish each becomes the stored media's URL
  describe "a row that is to be cached here and has no file yet" do
    alias Bonfire.Files.RemoteMedia

    setup %{me: me} do
      origin = "https://remote.example/files/pending-image.png"

      {:ok, row} =
        Bonfire.Files.save_url_as_media(
          me,
          origin,
          %{media_type: "image/png", client_name: origin},
          Bonfire.Files.ImageUploader
        )

      {:ok, origin: origin, row: row}
    end

    defp html_of(split), do: for({:html, h} <- split.parts, into: "", do: h)

    test "an HTML body's image of it is a link to its origin, and the row is placed, so it shows once",
         %{origin: origin, row: row} do
      pending = RemoteMedia.mark_pending(row, :direct)
      assert RemoteMedia.pending?(pending)

      split = InlineMedia.split([pending], ~s(<p>see <img src="#{origin}" alt="a cat"/> here</p>))

      assert placed_ids(split) == [id(row)]
      assert split.unplaced == []
      html = html_of(split)
      assert html =~ ~s(href="#{origin}")
      assert html =~ "a cat"
      refute html =~ "<img"
      refute html =~ ~s(src="#{origin}")
    end

    test "a markdown body's image of it is a link to its origin, a title kept", %{
      origin: origin,
      row: row
    } do
      pending = RemoteMedia.mark_pending(row, :direct)

      split = InlineMedia.split([pending], "see ![a cat](#{origin} \"a title\") here")

      assert placed_ids(split) == [id(row)]
      html = html_of(split)
      assert html =~ ~s(href="#{origin}")
      refute html =~ "<img"
    end

    test "control: a row the knobs load from its origin keeps its image as written", %{
      origin: origin,
      row: row
    } do
      not_pending = RemoteMedia.mark_pending(row, :public)
      refute RemoteMedia.pending?(not_pending)

      split =
        InlineMedia.split([not_pending], ~s(<p>see <img src="#{origin}" alt="a cat"/> here</p>))

      assert html_of(split) =~ ~s(src="#{origin}")
    end

    test "control: an image in no row stays as written next to one that is", %{
      origin: origin,
      row: row
    } do
      pending = RemoteMedia.mark_pending(row, :direct)
      unknown = "https://remote.example/files/in-no-row.png"

      split =
        InlineMedia.split(
          [pending],
          ~s(<p>a <img src="#{origin}" alt=""/> b <img src="#{unknown}" alt=""/> c</p>)
        )

      html = html_of(split)
      assert html =~ ~s(src="#{unknown}")
      refute html =~ ~s(src="#{origin}")
    end
  end

  describe "swap_upload_refs/2" do
    test "puts each stored media's URL in place of its upload ref", %{
      inline: inline,
      other: other
    } do
      body = "Intro\n\n![](upload:phx-1)\n\nmid ![](upload:phx-2) end"

      swapped =
        InlineMedia.swap_upload_refs(body, %{"phx-1" => inline, "phx-2" => other})

      assert swapped ==
               "Intro\n\n![](#{Bonfire.Files.inline_url(inline)})\n\nmid ![](#{Bonfire.Files.inline_url(other)}) end"
    end

    test "drops the image of a ref with no stored media (removed before publishing)", %{
      inline: inline
    } do
      body = "Intro\n\n![](upload:phx-1)\n\n![](upload:phx-gone)\n\nmore"

      assert InlineMedia.swap_upload_refs(body, %{"phx-1" => inline}) ==
               "Intro\n\n![](#{Bonfire.Files.inline_url(inline)})\n\n\n\nmore"
    end

    test "leaves a body without refs as it is" do
      assert InlineMedia.swap_upload_refs("no refs here", %{}) == "no refs here"
      assert InlineMedia.swap_upload_refs(nil, %{}) == nil
    end
  end

  # a URL ending a line is stored in its own paragraph, so the post federates with it alone on its line, where another instance (which gets HTML) places its media
  describe "a URL ending a line gets its own paragraph" do
    @player "https://video.example.com/w/x"

    # what another instance would cut, from the HTML it gets
    defp placed_elsewhere?(body, url) do
      {:url, url} in Bonfire.Common.Text.markdown_parts(
        Bonfire.Common.Text.maybe_markdown_to_html(body, []),
        MapSet.new([url]),
        []
      )
    end

    for {name, body} <- [
          {"after its label", "Intro\n\nWatch: #{@player}\n\nmore"},
          {"ending a paragraph", "Intro\n\nsee this #{@player}\n\nmore"},
          {"on a line of a longer paragraph", "Intro\n#{@player}\nmore"}
        ] do
      test "when published, #{name}", %{me: me} do
        post = publish!(me, unquote(body), [])

        assert placed_elsewhere?(stored_body(post), @player), stored_body(post)
      end
    end

    test "when edited", %{me: me} do
      post = publish!(me, "Intro", [])

      assert {:ok, _} = PostContents.edit(me, id(post), %{html_body: "Watch: #{@player}"})

      # an edit isn't linkified (unlike publishing), so this checks the paragraph the URL is stored in
      assert stored_body(post) =~ ~r/^Watch:\s*\n\n#{Regex.escape(@player)}$/
    end

    # the control: a URL already alone in its paragraph is placed elsewhere as stored, and one in a sentence stays where it is
    test "a URL already alone is stored as written, one in a sentence stays in it", %{me: me} do
      alone = publish!(me, "Intro\n\n#{@player}\n\nmore", [])
      assert placed_elsewhere?(stored_body(alone), @player)

      in_sentence = publish!(me, "see #{@player} there", [])
      refute placed_elsewhere?(stored_body(in_sentence), @player)
      assert stored_body(in_sentence) =~ "see "
      refute stored_body(in_sentence) =~ "\n\n"
    end
  end

  # media named in a body by its URL (eg. an image dragged in from a post) is attached to the new post, if its author may see it, so it shows as media there rather than as a plain image (`InlineMedia.referenced_media/2`)
  describe "media a body names by its URL" do
    defp attached_ids(post) do
      post
      |> repo().maybe_preload([files: [:media]], force: true)
      |> e(:files, [])
      |> Enum.map(&e(&1, :media_id, nil))
    end

    defp publish_with_boundary!(user, body, media, boundary) do
      {:ok, post} =
        Posts.publish(
          current_user: user,
          post_attrs: %{post_content: %{html_body: body}, uploaded_media: media},
          boundary: boundary
        )

      post
    end

    test "another user's image from a public post is attached", %{me: me} do
      alice = Fake.fake_user!()
      image = Bonfire.Social.Fake.upload_media(:images, alice, "theirs")
      publish_with_boundary!(alice, "mine", [image], "public")

      post = publish!(me, "look:\n\n![](#{Bonfire.Files.inline_url(image)})\n\nnice", [])

      assert id(image) in attached_ids(post)
    end

    test "my own upload, never published, placed by its relative URL, is attached", %{
      me: me,
      inline: inline
    } do
      %URI{path: path} = URI.parse(Bonfire.Files.inline_url(inline))

      post = publish!(me, "Intro\n\n![](#{path})\n\nmore", [])

      assert id(inline) in attached_ids(post)
    end

    test "an existing remote media, placed by its URL, is attached", %{me: me} do
      alice = Fake.fake_user!()
      url = "https://images.example.com/a-picture.png"
      remote = Bonfire.Files.Media.maybe_save(alice, url, %{media_type: "image/png"})
      publish_with_boundary!(alice, "theirs", [remote], "public")

      post = publish!(me, "Intro\n\n![](#{url})\n\nmore", [])

      assert id(remote) in attached_ids(post)
    end

    test "control: an image attached only to a post I may not see isn't attached", %{me: me} do
      alice = Fake.fake_user!()
      image = Bonfire.Social.Fake.upload_media(:images, alice, "private")
      publish_with_boundary!(alice, "only me", [image], "mentions")

      post = publish!(me, "Intro\n\n![](#{Bonfire.Files.inline_url(image)})\n\nmore", [])

      refute id(image) in attached_ids(post)
    end
  end

  # Linkify turns a bare URL into `[display](href)` at ingest: the href must stay the URL as written, or it no longer matches its media
  describe "Linkify keeps a player's URL alone on its line as written" do
    for url <- [
          "https://video.example.com/@user/123",
          "https://www.youtube.com/watch?v=x#t=30",
          "https://en.wikipedia.org/wiki/Foo_(bar)",
          "https://www.youtube-nocookie.com/embed/x"
        ] do
      test url, %{me: me} do
        post = publish!(me, "Intro\n\n#{unquote(url)}\n\nmore", [])

        assert Bonfire.Common.Text.standalone_urls(stored_body(post)) == [unquote(url)]
      end
    end
  end
end
