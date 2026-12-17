defmodule Bonfire.Posts do
  @moduledoc "./README.md" |> File.stream!() |> Enum.drop(1) |> Enum.join()

  use Arrows
  import Untangle
  use Bonfire.Common.E
  import Bonfire.Boundaries.Queries
  alias Bonfire.Data.Social.Post
  # alias Bonfire.Data.Social.Replied
  # alias Bonfire.Data.Social.Activity

  # alias Bonfire.Boundaries.Circles
  # alias Bonfire.Boundaries.Verbs

  alias Bonfire.Social.Activities
  # alias Bonfire.Social.FeedActivities
  # alias Bonfire.Social.Feeds
  alias Bonfire.Social.Objects
  alias Bonfire.Social.PostContents
  alias Bonfire.Social.Threads

  # alias Ecto.Changeset

  use Bonfire.Common.Repo,
    schema: Post,
    searchable_fields: [:id],
    sortable_fields: [:id]

  use Bonfire.Common.Utils

  # import Bonfire.Boundaries.Queries

  @behaviour Bonfire.Common.QueryModule
  @behaviour Bonfire.Common.ContextModule
  def schema_module, do: Post
  def query_module, do: __MODULE__

  @behaviour Bonfire.Federate.ActivityPub.FederationModules
  # NOTE: the `Article` AP type is handled by the `bonfire_articles` extension (`Bonfire.Articles`).
  def federation_module,
    do: [
      "Note",
      "ChatMessage",
      {"Create", "Note"},
      {"Update", "Note"}
    ]

  @doc """
  TODO: Creates a draft post. Not implemented yet.

  ## Parameters

  - `creator`: The creator of the draft post.
  - `attrs`: Attributes for the draft post.
  """
  def draft(_creator, _attrs) do
    # TODO: create as private
    # with {:ok, post} <- create(creator, attrs) do
    #   {:ok, post}
    # end
    {:error, :not_implemented}
  end

  @doc """
  Publishes a post.

  ## Parameters

  - `opts`: Options for publishing the post.

  ## Returns

  `{:ok, post}` on success, `{:error, reason}` on failure.

  ## Examples

      iex> Bonfire.Posts.publish(
        current_user: me, 
        boundary: "public",
        post_attrs: %{
          post_content: %{
            name: "test post title",
            html_body: "<p>epic html message</p>"
          }
        })
      {:ok, %Post{}}
  """
  def publish(opts) do
    opts = to_options(opts)

    # preload the creator's `:peered` before the epic runs (resolves local vs remote — a post can be
    # created either way), so the `created.creator` that flows into the post carries it and
    # federation's `is_local?` check needs no per-object preload
    opts =
      case Bonfire.Common.Utils.current_user(opts) do
        %{} = creator ->
          Keyword.put(
            opts,
            :current_user,
            repo().maybe_preload(creator, character: [:peered])
          )

        _ ->
          opts
      end

    run_epic(:publish, opts)
  end

  def publish(post_attrs, opts) do
    publish(to_options(opts) |> Keyword.put(:post_attrs, post_attrs))
  end

  @doc """
  Publishes, as `author`, an article imported from elsewhere (eg. a Ghost article, a WordPress post): an `Article` when `Bonfire.Articles` is enabled for the author, else a post; backdated to `attrs.published_at` (so an old article doesn't surface as new); then records `attrs.canonical_url` as where it came from, which is how a later import finds it.

  `attrs` has `name`, `summary`, `html_body` (as is: sanitise anything from a source you don't trust first), `published_at`, `canonical_url` and `uploaded_media`. `opts` go to `publish/1`, eg. `boundary:`, `to_circles:`, `context_id:`, `mentions:`.
  """
  def publish_imported(author, %{} = attrs, opts \\ []) do
    # settings: `imported_schema/1` reads the author's settings via `module_enabled?`
    author = repo().maybe_preload(author, :settings)
    published = attrs[:published_at]
    post_id = (published && Bonfire.Common.DatesTimes.generate_ulid_if_past(published)) || nil

    with {:ok, post} <-
           publish(
             Keyword.merge(to_options(opts),
               current_user: author,
               schema: imported_schema(author),
               auto_boost_at: published,
               post_id: post_id,
               post_attrs: %{
                 id: post_id,
                 post_content: %{
                   name: attrs[:name],
                   summary: attrs[:summary],
                   html_body: attrs[:html_body] || ""
                 },
                 uploaded_media: attrs[:uploaded_media]
               }
             )
           ) do
      maybe_save_canonical_url(post, attrs[:canonical_url])
      {:ok, post}
    end
  end

  @doc "The schema `publish_imported/3` publishes as for `author`, for reading the result back: `Bonfire.Articles.Article` when that extension is enabled for the author, else nil, meaning a post."
  def imported_schema(author) do
    if Bonfire.Common.Extend.module_enabled?(Bonfire.Articles, author),
      do: Bonfire.Articles.Article
  end

  @doc """
  Hides, instance-wide, a post imported from elsewhere that its source no longer publishes (eg. a Ghost article unpublished or deleted, a WordPress post gone from its site), without deleting it, so its replies and likes are kept: out of the feeds, and unreadable even by direct link. `by` is who the moderation log records as hiding it (eg. its author). Reversed by `restore_imported/1`.
  """
  def retract_imported(post_id, by) do
    with {:ok, _} <-
           Bonfire.Boundaries.Blocks.block(post_id, :hide,
             current_user: by,
             scope: :instance_wide,
             skip_boundary_check: true
           ),
         # `:hide` only unlists (it grants `:can_only_read`), so reading is denied too
         :ok <- set_read_denial(post_id, :deny) do
      {:ok, :hidden}
    end
  end

  @doc """
  Shows again a post hidden by `retract_imported/2`, when its source publishes it again. Safe to call on a post that was never hidden, which is how importers use it on every update (a `:hide` block can't be checked for).
  """
  def restore_imported(post_id) do
    Bonfire.Boundaries.Blocks.unblock(post_id, :hide,
      scope: :instance_wide,
      skip_boundary_check: true
    )

    # else a post published again returns to the feeds but stays unreadable
    set_read_denial(post_id, :allow)
  rescue
    e -> warn(e, "Could not show again a previously hidden imported post")
  end

  defp set_read_denial(post_id, :deny) do
    with {:ok, acl} <-
           Bonfire.Boundaries.Acls.get_or_create_object_custom_acl(post_id,
             skip_boundary_check: true
           ) do
      apply_read_denial(acl, :deny)
    end
  end

  # get-only, never get_or_create: `restore_imported/1` runs on every update, so creating here would make a custom ACL for every imported post on its first edit (and `single()` errors for good if two concurrent updates each made one). No custom ACL, nothing to lift
  defp set_read_denial(post_id, :allow) do
    case Bonfire.Boundaries.Acls.get_object_custom_acl(post_id) do
      {:ok, acl} -> apply_read_denial(acl, :allow)
      _ -> :ok
    end
  end

  defp apply_read_denial(acl, deny_or_allow) do
    circles = Bonfire.Boundaries.Blocks.instance_wide_circles([:guest, :local, :activity_pub])

    result =
      case deny_or_allow do
        :deny ->
          Bonfire.Boundaries.Grants.grant_role(circles, acl, :cannot_read,
            scope: :instance_wide,
            skip_boundary_check: true
          )

        :allow ->
          Bonfire.Boundaries.Grants.remove_role(circles, acl, :cannot_read,
            scope: :instance_wide,
            skip_boundary_check: true
          )
      end

    if Enums.all_ok?(result) do
      :ok
    else
      error(result, "Could not #{deny_or_allow} reading a hidden imported post")
    end
  end

  defp maybe_save_canonical_url(_post, nil), do: :ok

  defp maybe_save_canonical_url(post, url) do
    case Bonfire.Common.Utils.maybe_apply(
           Bonfire.Federate.ActivityPub.Peered,
           :save_canonical_uri,
           [
             post,
             url
           ]
         ) do
      {:ok, _} ->
        :ok

      err ->
        error(
          err,
          "Could not save where an imported article came from, so importing it again may duplicate it"
        )
    end
  end

  @create_post_document """
  mutation ($post_content: PostContentInput!, $boundary: String) {
    create_post(post_content: $post_content, boundary: $boundary) {
      id
      activity { canonical_uri }
    }
  }
  """

  @doc "Runs `action` as the `current_user` in `opts` through `Bonfire.Federate.ActivityPub.Nomad`: `:publish` as `publish/1` does, for a local `current_user`; through the `create_post` mutation, for a local user asking for GraphQL (`nomad_transport: :graphql`), or a user from elsewhere with a token for their Bonfire's GraphQL API (`bonfire_graphql_token`), giving back the post's `id` and its activity's `canonical_uri`; as a status, for a user from elsewhere with a token for their server's Mastodon API (`mastodon_api_token`); for anyone else, it refuses (`{:error, {:not_supported, :publish, transport}}`)."
  def nomad(:publish = action, opts) do
    if nomad = maybe_module(Bonfire.Federate.ActivityPub.Nomad) do
      nomad.run(action, [opts],
        local: &publish/1,
        graphql: {@create_post_document, &graphql_create_post_variables/1},
        mastodon_api: action
      )
    else
      {:error, :not_found}
    end
  end

  defp graphql_create_post_variables(opts) do
    opts = to_options(opts)
    post_content = get_in(opts, [:post_attrs, :post_content]) || %{}

    %{
      "post_content" => Map.new(post_content, fn {key, value} -> {to_string(key), value} end),
      "boundary" => opts[:boundary]
    }
  end

  @doc """
  Deletes a post.

  Note: You should use `Bonfire.Social.Objects.delete/2` instead.

  ## Parameters

  - `object`: The post object to delete.
  - `opts`: Options for deleting the post.

  ## Returns

  `{:ok, deleted_post}` on success, `{:error, reason}` on failure.

  ## Examples

      iex> Bonfire.Posts.delete(post)
      {:ok, %Post{}}
  """
  def delete(object, opts \\ []) do
    opts =
      to_options(opts)
      |> Keyword.put(:object, object)
      # the delete epic's acts read the action from the options (eg. the search act unindexes on `:delete`, and indexes the object again otherwise); `Objects.delete/2` sets it, a direct call here didn't
      |> Keyword.put_new(:action, :delete)

    # TODO: should we only delete the PostContent and the activity? so as to preserve thread and nesting integrity

    object = repo().maybe_preload(object, [:media])
    delete_media = e(object, :media, [])

    opts
    |> Keyword.update(
      :delete_media,
      delete_media,
      &Enum.uniq(List.wrap(&1) ++ delete_media)
    )
    |> Keyword.put(
      :delete_associations,
      # adds per-type assocs
      (opts[:delete_associations] || []) ++
        [
          :post_content
        ]
    )
    |> run_epic(:delete, ..., :object)
  end

  @doc """
  Runs a series of post `Bonfire.Epics` operations based on configured acts for this module.

  ## Parameters

  - `type`: The type of epic operation to run.
  - `options`: Options for the epic operation.
  - `on`: The key in the epic assigns to return (default: `:post`).

  ## Returns

  `{:ok, result}` on success, `{:error, reason}` on failure.

  ## Examples

      iex> Bonfire.Posts.run_epic(:publish, [])
      {:ok, %Post{}}
  """
  def run_epic(type, options \\ [], on \\ :post) do
    # settings: acts read the user's settings (eg. to check which modules are enabled for them)
    options = repo().maybe_preload_in_opts(options, :current_user, :settings)

    Bonfire.Epics.run_epic(__MODULE__, type, Keyword.put(options, :on, on))
  end

  # def reply(creator, attrs) do
  #   with  {:ok, published} <- publish(creator, attrs),
  #         {:ok, r} <- get_replied(published.post.id) do
  #     reply = Map.merge(r, published)
  #     # |> IO.inspect
  #     PubSub.broadcast(e(reply, :thread_id, nil), {{Bonfire.Social.Threads.LiveHandler, :new_reply}, reply}) # push to online users

  #     {:ok, reply}
  #   end
  # end

  @doc """
  Creates a changeset for a post.

  ## Parameters

  - `action`: The action to perform (`:create`).
  - `attrs`: Attributes for the post.

  ## Returns

  A `%Changeset{}` for the post.

  ## Examples

      iex> Bonfire.Posts.changeset(:create, %{title: "New Post"})
  """
  def changeset(action, attrs, creator \\ nil, preset \\ nil, schema \\ Post)

  def changeset(_, attrs, _creator, _preset, schema) when attrs == %{} do
    # keep it simple for forms
    schema.changeset(struct(schema), attrs)
  end

  def changeset(:create, attrs, _creator, _preset_or_custom_boundary, schema) do
    attrs
    |> prepare_post_attrs()
    |> debug("post_attrs")
    |> schema.changeset(struct(schema), ...)
  end

  def changeset(_, attrs, _creator, _preset_or_custom_boundary, schema) do
    schema.changeset(struct(schema), attrs)
  end

  def prepare_post_attrs(attrs, opts \\ []) do
    # FIXME: find a less nasty way (this is to support graceful degradation with the textarea inside noscript)
    body =
      e(attrs, :html_body, nil) || e(attrs, :post, :post_content, :html_body, nil) ||
        e(attrs, :fallback_post, :post_content, :html_body, nil)

    body =
      case opts[:append_url] do
        url when is_binary(url) and url != "" ->
          String.trim_trailing(body || "") <> "\n\n" <> url

        _ ->
          body
      end

    attrs
    |> debug("pre")
    |> deep_merge(%{post: %{post_content: %{html_body: body}}})
  end

  @doc """
  Attempts to fetch a post by its ID, if the current user has permission to read it.

  ## Parameters

  - `post_id`: The ID of the post to read.
  - `opts`: Options, incl. current user.

  ## Returns

  The post if found, `nil` otherwise.

  ## Examples

      iex> Bonfire.Posts.read("post_123")
      %Post{}
  """
  def read(post_id, opts \\ [])
      when is_binary(post_id) do
    opts =
      to_options(opts)
      |> Keyword.put(:verbs, [:read])

    query([id: post_id], opts)
    |> Objects.read(
      opts
      |> Keyword.put(:skip_boundary_check, true)
      # ^ to avoid checking boundary twice
    )
  end

  @doc """
  Lists posts created by a user that are in their outbox and are not replies.

  ## Parameters

  - `by_user`: The user whose posts to list.
  - `opts`: Options for listing posts.

  ## Returns

  A list of posts.

  ## Examples

      iex> Bonfire.Posts.list_by(user)
      [%Post{}, %Post{}]
  """
  def list_by(by_user, opts \\ []) do
    # query FeedPublish
    # [posts_by: {by_user, &filter/3}]
    Objects.maybe_filter(query_base(opts), {:creators, by_user})
    # posts, not replies, which have their own verb?
    # |> Activities.maybe_filter({:exclude_activity_types, [:reply]}, [])
    |> list_paginated(to_options(opts) ++ [subject_user: by_user])
  end

  @doc """
  Lists posts with pagination.

  ## Parameters

  - `filters`: Filters to apply to the query.
  - `opts`: Options for pagination.

  ## Returns

  A paginated list of posts.

  ## Examples

      iex> Bonfire.Posts.list_paginated([])
      %{edges: [%Post{}, %Post{}], page_info: %{}}
  """
  def list_paginated(filters, opts \\ [])

  def list_paginated(filters, opts)
      when is_list(filters) or is_struct(filters) do
    filters
    # |> debug("filters")
    |> query_paginated(opts)
    |> Objects.list_paginated(opts)
  end

  @doc """
  Queries posts with pagination.

  ## Parameters

  - `filters`: Filters to apply to the query.
  - `opts`: Options for pagination.

  ## Returns

  A paginated query for posts.

  ## Examples

      iex> Bonfire.Posts.query_paginated([])
      #Ecto.Query<>
  """
  def query_paginated(filters, opts \\ [])

  def query_paginated([], opts), do: query_paginated(query_base(opts), opts)

  def query_paginated(filters, opts)
      when is_list(filters) or is_struct(filters) do
    # |> debug("filters")
    Objects.list_query(filters, opts)
    # |> proload([:post_content])

    # |> FeedActivities.query_paginated(opts, Post)
    # |> debug("after FeedActivities.query_paginated")
  end

  # query_paginated(filters \\ [], current_user_or_socket_or_opts \\ [],  query \\ FeedPublish)
  def query_paginated({a, b}, opts), do: query_paginated([{a, b}], opts)

  @doc """
  Queries posts.

  ## Parameters

  - `filters`: Filters to apply to the query.
  - `opts`: Query options.

  ## Returns

  An Ecto query for posts.

  ## Examples

      iex> Bonfire.Posts.query([id: "post_123"])
      #Ecto.Query<>
  """
  def query(filters \\ [], opts \\ nil)

  def query(filters, opts) when is_list(filters) or is_tuple(filters) do
    query_base(opts)
    |> query_filter(filters, nil, nil)
    |> boundarise(main_object.id, opts)
  end

  defp query_base(opts) do
    from(main_object in query_schema(opts), as: :main_object)
    |> repo().maybe_filter_out_future_ulids(opts)
    |> proload([:post_content])
  end

  # The pointable/virtual schema to query (and create). Defaults to `Post`, but
  # `Bonfire.Articles` (and any other extension reusing this module) can pass
  # `schema: SomeSchema` to query/create its own type while reusing all the logic.
  defp query_schema(opts) when is_list(opts), do: opts[:schema] || Post
  defp query_schema(_), do: Post

  @doc """
  Query for posts, optionally filtered by federation origin (`:local`, `:remote`, or `:all`/`nil`).
  Reuses `query_base/1` (so it shares future-ULID filtering etc.) and the shared
  `Bonfire.Federate.ActivityPub.Peered.filter_by_origin/2` for the local/remote semantics.
  """
  def query_by_origin(origin \\ nil, opts \\ []) do
    query = query_base(opts)

    if peered = maybe_module(Bonfire.Federate.ActivityPub.Peered) do
      peered.filter_by_origin(query, origin)
    else
      query
    end
  end

  @doc """
  Searches for posts.

  ## Parameters

  - `search`: The search term to look for in the title, summary, or body.
  - `opts`: Search options.

  ## Returns

  A list of matching posts.

  ## Examples

      iex> Bonfire.Posts.search("example")
      [%Post{}, %Post{}]
  """
  def search(search, opts \\ []) do
    Utils.maybe_apply(
      Bonfire.Search,
      :search_by_type,
      [search, Post, opts],
      &none/2
    ) ||
      search_query(search, opts) |> repo().many_maybe_paginated(opts[:paginate?], opts)
  end

  defp none(_, _), do: nil

  def search_query(search, opts \\ []), do: Bonfire.Social.PostContents.search_query(search, opts)

  @doc """
  Publishes an ActivityPub activity for a post.

  ## Parameters

  - `subject`: The subject of the activity.
  - `verb`: The verb of the activity.
  - `post`: The post to publish.

  ## Returns

  `{:ok, activity}` on success, `{:error, reason}` on failure.

  ## Examples

      iex> Bonfire.Posts.ap_publish_activity(user, :create, post)
      {:ok, %ActivityPub.Activity{}}
  """
  # TODO: federated delete, in addition to create:
  def ap_publish_activity(subject, verb, post, opts \\ []) do
    id = uid!(post)

    # TODO: move preloads to the caller of the epic, so they benefit all acts and side effects
    post =
      post
      |> repo().maybe_preload([
        :post_content,
        # with the cover flag of each media (`Bonfire.Files.media_preloader/0`), for the outgoing `image`
        {:media, maybe_apply(Bonfire.Files, :media_preloader, [], fallback_return: [])},
        :created,
        :sensitive,
        replied: [thread: [:created], reply_to: [:created]],
        tags: [:character]
      ])
      |> Activities.object_preload_create_activity()
      |> debug("post to federate")

    with adapter_utils when is_atom(adapter_utils) <-
           maybe_module(Bonfire.Federate.ActivityPub.AdapterUtils) || {:error, :not_found},
         subject = adapter_utils.ap_outgoing_subject(subject, post),
         {:ok, params} <-
           adapter_utils.ap_build_outgoing_object(
             subject,
             verb,
             post,
             fn object, %{context: context} ->
               ap_id = object["id"] || federated_ap_id(verb, post)

               {apply_ap_object_transform(object, ap_id, opts)
                |> Map.merge(%{"id" => ap_id}),
                %{
                  context: context,
                  published:
                    DatesTimes.date_from_pointer(id)
                    |> DateTime.to_iso8601()
                }}
             end,
             recipients_opts: [cc: opts[:cc], verb: verb]
           ),
         {:ok, activity} <-
           ap_create_or_update(
             verb,
             params
           ) do
      {:ok, activity}
    end
  end

  # an edit refers to the post by the id its Create went out with, as likes and replies do: `URIs.canonical_url/1` would give an imported post's original URL instead, which the fediverse doesn't know it by
  defp federated_ap_id(verb, post) when verb in [:edit, :update] do
    if adapter_utils = maybe_module(Bonfire.Federate.ActivityPub.AdapterUtils),
      do: adapter_utils.federated_object_id(post),
      else: URIs.canonical_url(post)
  end

  defp federated_ap_id(_verb, post), do: URIs.canonical_url(post)

  # Posts federate as the plain `Note` built by `PostContents.ap_prepare_object_note/7`.
  # Other object types reusing this pipeline (e.g. `Bonfire.Articles`) can pass an
  # `ap_object_transform: fn object, ap_id -> object end` to reshape the AP object
  # (keeping this module free of any type-specific knowledge).
  defp apply_ap_object_transform(object, url, opts) do
    case opts[:ap_object_transform] do
      fun when is_function(fun, 2) -> fun.(object, url)
      _ -> object
    end
  end

  defp ap_create_or_update(edit_verb, params) when edit_verb in [:edit, :update] do
    ActivityPub.update(
      params
      |> debug("params for ActivityPub / edit - Update")
    )
  end

  defp ap_create_or_update(other_verb, params) do
    ActivityPub.create(
      params
      |> debug("params for ActivityPub / #{inspect(other_verb)}")
    )
    |> debug("result of ActivityPub / #{inspect(other_verb)}")
  end

  @doc """
  Receives an incoming ActivityPub post.

  ## Parameters

  - `creator`: The creator of the post.
  - `activity`: The ActivityPub activity.
  - `object`: The ActivityPub object.
  - `circles`: The circles to publish to (default: `[]`).

  ## Returns

  `{:ok, post}` on success, `{:error, reason}` on failure.

  ## Examples

      iex> Bonfire.Posts.ap_receive_activity(creator, activity, object)
      {:ok, %Post{}}
  """
  # `opts[:schema]` lets `Bonfire.Articles` reuse this to receive `Article` objects
  # (defaults to creating/reading `Post`).
  def ap_receive_activity(creator, ap_activity, ap_object, opts \\ [])

  def ap_receive_activity(
        creator,
        %{data: %{"type" => "Update"} = activity_data} = _ap_activity,
        ap_object,
        opts
      ) do
    # debug(activity_data, "do_an_update")
    post_data = e(ap_object, :data, %{})

    #  with %{pointer_id: pointer_id} = _original_object when is_binary(pointer_id) <-
    #    ActivityPub.Object.get_activity_for_object_ap_id(post_data) do
    with {:ok, original_pointer, pointer_id} <- get_pointer_to_update(ap_object),
         true <-
           is_binary(pointer_id) ||
             error(:not_found, "No pointer_id in the object so we can't find it to update"),
         {:ok, post} <-
           original_pointer || read(pointer_id, Keyword.merge(opts, skip_boundary_check: true)),
         _ = debug(post, "post before update"),
         {:ok, attrs, updated_post_content} <-
           PostContents.ap_receive_update(creator, activity_data, post_data, pointer_id),
         # an edit that says nothing about being sensitive (Lemmy and PieFed comments never do) leaves the mark as it is, eg. one given by the group it was posted in (`maybe_sensitive_from_group/3`)
         attrs =
           if(Map.has_key?(post_data, "sensitive"),
             do: attrs,
             else: Map.delete(attrs, :sensitive)
           ),
         _ = debug(attrs, "attrs from ap_receive_update"),
         _ = debug(updated_post_content, "updated_post_content from ap_receive_update"),
         post =
           post
           |> Map.put(:post_content, updated_post_content) do
      # Update metadata too: sensitive, hashtags, mentions, media

      update_post_assocs(creator, post, attrs)
      |> debug("result from update_post_assocs")

      # else
      #   e ->
      #     error(e, "Could not find the object being updated.")
    end
  end

  def ap_receive_activity(
        creator,
        ap_activity,
        ap_object,
        opts
      )
      when not is_nil(creator) do
    # debug(creator: creator)
    # debug(ap_activity, "ap_receive_activity: Create")
    # debug(ap_object, "ap_object")

    activity_data = e(ap_activity, :data, %{})
    post_data = e(ap_object, :data, %{})
    id = e(ap_object, :pointer_id, nil)

    # `thread_under_id` is only for threading: whether this is a message still goes by `reply_to_id`, what we actually hold
    {reply_to_ap_object, thread_under_id} = Threads.ap_receive_reply_to(activity_data, post_data)

    # the AP row of what it replies to may be pruned while we still hold it
    held_parent = if !reply_to_ap_object, do: held_reply_to(activity_data, post_data)
    reply_to_id = e(reply_to_ap_object, :pointer_id, nil) || e(held_parent, :id, nil)

    is_public? =
      maybe_apply(
        Bonfire.Federate.ActivityPub.AdapterUtils,
        :is_public?,
        [ap_activity, ap_object],
        fallback_return: false,
        no_argument_rescue: true
      )
      |> debug("is_public?")

    direct_recipients =
      maybe_apply(
        Bonfire.Federate.ActivityPub.AdapterUtils,
        :all_known_recipient_characters,
        [activity_data, post_data],
        fallback_return: [],
        no_argument_rescue: true
      )
      |> debug("direct_recipients")

    {boundary, to_circles} =
      maybe_apply(
        Bonfire.Federate.ActivityPub.AdapterUtils,
        :recipients_boundary_circles,
        [direct_recipients, ap_activity, is_public?, post_data["interactionPolicy"]],
        fallback_return: {"custom", []},
        no_argument_rescue: true
      )
      |> debug("boundary & to_circles")

    attrs =
      PostContents.ap_receive_attrs_prepare(
        creator,
        activity_data,
        post_data,
        direct_recipients,
        # already loaded to thread this reply, so comparing titles costs no query
        e(reply_to_ap_object, :data, "name", nil) || e(held_parent, :post_content, :name, nil)
      )
      |> maybe_sensitive_from_group(post_data, opts[:publish_in])

    attrs =
      Map.merge(attrs, %{
        id: id,
        # huh?
        canonical_url: nil,
        #  needed here for Messages
        to_circles: to_circles,
        reply_to_id: thread_under_id,
        uploaded_media:
          maybe_apply(
            Bonfire.Files,
            :ap_receive_attachments,
            [creator, attrs[:primary_image], attrs[:attachments] |> debug("ap_attachments")],
            fallback_return: nil,
            no_argument_rescue: true
          )
          |> debug("ap_receive_attachments done")
      })
      |> debug("attrs for incoming post creation")

    # debug(to_circles, "to_circles")
    # debug(reply_to_id, "reply_to_id")

    # not a message to the instance's federation bot: a message names its recipients, so the moderators it is for would see each other. It is a private post that mentions the bot instead
    # not a message either when addressed to its author's followers: that is a followers-only post (which may also mention people), not a direct message, and its `to_circles` include the author's followers circle
    # a message is sent to someone: the characters it's addressed to, not `to_circles`, which also holds the grants of its interaction policy (eg. Mastodon's `canQuote` for its author only, on every non-public post), so a post addressed to nobody we know would be taken for a message with no one to send it to
    if !is_public? and not Enum.empty?(direct_recipients || []) and
         not maybe_apply(
           Bonfire.Federate.ActivityPub.AdapterUtils,
           :addressed_to_author_followers?,
           [ap_activity],
           fallback_return: false,
           no_argument_rescue: true
         ) and
         not maybe_apply(
           Bonfire.Federate.ActivityPub.AdapterUtils,
           :service_character_among?,
           [to_circles],
           fallback_return: false
         ) and
         (!reply_to_id or
            Bonfire.Common.Types.object_type(
              held_parent ||
                repo().maybe_preload(reply_to_ap_object, :pointer)
                |> e(:pointer, nil)
            )
            |> debug("replying_to_type") ==
              Bonfire.Data.Social.Message) do
      debug("treat as Message if private with @ mentions that isn't a reply to a non-DM")

      maybe_apply(Bonfire.Messages, :send, [creator, attrs])
      |> maybe_cache_remote_media(
        :direct,
        attrs[:uploaded_media],
        local_recipient_id(direct_recipients),
        post_data["id"]
      )
    else
      info(is_public?, "treat as Post - public?")

      # a post from a remote instance addressed to one of OUR groups is published INTO that group, which is what then makes the group boost and announce it onward. For a group we merely follow, belonging still comes from that group's own `Announce` instead. Derived once by `Bonfire.Federate.ActivityPub.Incoming.ap_receive_args/4` and passed to every handler, rather than here, so a poll or an unrecognised object addressed to the same group is filed the same way.
      publish(
        Keyword.merge(attrs[:opts] || [],
          local: false,
          current_user: creator,
          post_attrs: attrs,
          boundary: boundary,
          to_circles: to_circles,
          publish_in: opts[:publish_in],
          # so `Bonfire.Social.Acts.Federate` can tie this AP object to the post it is creating, BEFORE the acts that relay it run
          ap_object: ap_object,
          verbs_to_grant: if(!is_public?, do: Config.get([:verbs_to_grant, :message])),
          # Mastodon's "unlisted" (Public only in `cc`): readable by anyone and reaching followers, but kept out of the instance-wide feeds, as its author asked
          # TODO: more support for it, eg. offering it in our composer, and the open questions on the `unlisted` boundary preset
          skip_global_feeds:
            is_public? and
              maybe_apply(
                Bonfire.Federate.ActivityPub.AdapterUtils,
                :public_in_cc_only?,
                [ap_activity, ap_object],
                fallback_return: false,
                no_argument_rescue: true
              ),
          post_id: id,
          schema: opts[:schema]
        )
        |> debug("opts for incoming post epic")
      )
      |> maybe_cache_remote_media(
        if(is_public?, do: :public, else: :non_public),
        attrs[:uploaded_media],
        local_recipient_id(direct_recipients),
        post_data["id"]
      )
    end
  end

  # once the message is stored, its attachments (links to their origin so far) get a job each that stores their files here, so that the recipients are not served from the origin. The message is returned as it was
  # the jobs name one local recipient (the first by id, when several), so they show on that user's own status page
  # `scope`: `:direct` for a message, else `:public` or `:non_public`; the presets say, per attachment, whether to store it here, or have a media provider store it (which is told the post's `ap_id`)
  defp maybe_cache_remote_media({:ok, _message} = result, scope, uploaded_media, user_id, ap_id) do
    maybe_apply(
      Bonfire.Files.RemoteMedia,
      :queue,
      [uploaded_media, [scope: scope, user_id: user_id, ap_id: ap_id]],
      fallback_return: nil
    )

    result
  end

  defp maybe_cache_remote_media(result, _scope, _uploaded_media, _user_id, _ap_id), do: result

  # the ids of the recipients that are local (by their ActivityPub id, so no query), the first in id order
  defp local_recipient_id(direct_recipients) do
    for {ap_id, character} <- direct_recipients || [],
        maybe_apply(Bonfire.Federate.ActivityPub.AdapterUtils, :local_subject?, [ap_id],
          fallback_return: false
        ),
        id = id(character),
        is_binary(id) do
      id
    end
    |> Enum.min(fn -> nil end)
  end

  # What an incoming object replies to, as we hold it, when the AP lib's row of it was pruned (`ActivityPub.Pruner`): found through the `Peered` canonical URI, with its `post_content` loaded when it is a post, for comparing titles. Limitations: nil for a parent we don't hold or only have a placeholder for, and for one with no `Peered` (a local post, whose AP row is never pruned).
  defp held_reply_to(activity_data, post_data) do
    with ap_id when is_binary(ap_id) <- Threads.reply_to_ap_id(activity_data, post_data),
         nil <-
           maybe_apply(Bonfire.Federate.ActivityPub.AdapterUtils, :placeholder_id, [ap_id],
             fallback_return: nil
           ),
         id when is_binary(id) <-
           maybe_apply(
             Bonfire.Federate.ActivityPub.AdapterUtils,
             :pointer_id_from_ap_object,
             [ap_id],
             fallback_return: nil
           ),
         {:ok, parent} <- Bonfire.Common.Needles.get(id, skip_boundary_check: true) do
      if Bonfire.Common.Types.object_type(parent) == Bonfire.Data.Social.Post,
        do: repo().maybe_preload(parent, :post_content),
        else: parent
    else
      other ->
        debug(other, "found no held parent")
        nil
    end
  end

  # A post that says nothing about being sensitive (Lemmy and PieFed comments never do), arriving in a group or topic marked sensitive, is stored sensitive, as those peers mark every post in a NSFW community. One that says `sensitive: false` keeps it (Mastodon and Bonfire send it on every post), so an author's choice holds
  defp maybe_sensitive_from_group(attrs, %{"sensitive" => _}, _publish_in), do: attrs

  defp maybe_sensitive_from_group(attrs, _post_data, publish_in) do
    if Bonfire.Social.Objects.any_sensitive?(publish_in),
      do: Map.put(attrs, :sensitive, true),
      else: attrs
  end

  defp get_pointer_to_update(ap_object) do
    post_data = e(ap_object, :data, %{})

    adapter_utils = maybe_module(Bonfire.Federate.ActivityPub.AdapterUtils)

    with {:ok, %{pointer_id: pointer_id} = original_object} <-
           ActivityPub.Object.get_cached(ap_id: post_data),
         original_pointer = e(original_object, :pointer, nil),
         pointer_id =
           pointer_id || Enums.id(original_pointer) ||
             (adapter_utils && adapter_utils.pointer_id_from_ap_object(ap_object)) do
      {:ok, original_pointer, pointer_id}
    else
      {:error, :not_found} ->
        if pointer_id = adapter_utils && adapter_utils.pointer_id_from_ap_object(ap_object) do
          {:ok, nil, pointer_id}
        else
          error(ap_object, "Could not find the object being updated.")
          {:error, :not_found}
        end

      e ->
        error(e, "Error while looking for the object being updated.")
    end
  end

  @doc """
  Formats a post for search indexing.

  ## Parameters

  - `post`: The post to format.
  - `opts`: Formatting options.

  ## Returns

  A map with formatted post data for indexing.

  ## Examples

      iex> Bonfire.Posts.indexing_object_format(post)
      %{id: "post_123", index_type: "Bonfire.Data.Social.Post", post_content: %{}, created: %{}, tags: []}
  """
  def indexing_object_format(object) do
    content = e(object, :post_content, nil) |> debug()
    activity = e(object, :activity, nil) |> debug()

    sensitive =
      Map.get(
        if(is_map(activity), do: activity, else: %{}),
        :sensitive,
        Map.get(if(is_map(object), do: object, else: %{}), :sensitive, nil)
      )

    replied =
      e(object, :replied, nil) || e(activity, :replied, nil) ||
        repo().maybe_preload(object, :replied) |> e(:replied, nil)

    %{
      "id" => id(object),
      "index_type" => Types.module_to_str(Bonfire.Data.Social.Post),
      "post_content" => Bonfire.Social.PostContents.indexing_object_format(content),
      # TODO: put the the following fields somewhere reusable across object types, maybe attach as Activity?
      "replied" => %{
        # TODO: can we assume the type and ID for mixins? to avoid storing extra data in the index
        # "id" => id, # no need as can be inferred later by `Enums.maybe_to_structs/1`
        # "index_type" => Types.module_to_str(Replied),
        "thread_id" => e(replied, :thread_id, nil),
        "reply_to_id" => e(replied, :reply_to_id, nil)
      },
      "sensitive" => e(sensitive, :is_sensitive, nil),
      "created" =>
        maybe_apply(Bonfire.Me.Integration, :indexing_format_created, [object],
          fallback_return: nil
        )
      # "tags" => maybe_apply(Tags, :indexing_format_tags, activity || object, fallback_return: []) # NOTE: no need to index tags separately as they are in the body
    }
    |> debug()

    # "url" => path(post),
  end

  def count_total(), do: repo().one(select(Post, [u], count(u.id)))

  defp query_for_creator(user_ids) do
    from(c in Bonfire.Data.Social.Created,
      join: p in Bonfire.Data.Social.Post,
      on: c.id == p.id,
      where: c.creator_id in ^List.wrap(user_ids),
      group_by: c.creator_id
    )
  end

  @doc "Posts per user and the id of each user's newest post, in one grouped query: `%{user_id => %{count: n, newest_id: id}}`. Ids are ULIDs, so the newest id carries the date (masto-live-fixes decision 12)."
  def stats_for_users(users) when is_list(users) do
    case users |> Types.uids() |> Enum.uniq() do
      [] ->
        %{}

      user_ids ->
        user_ids
        |> query_for_creator()
        # max(id) on Bonfire ids, as in Bonfire.Social.Threads' latest activity
        |> select([c], {c.creator_id, %{count: count(c.id), newest_id: type(max(c.id), c.id)}})
        |> repo().all()
        |> Map.new()
    end
  end

  def stats_for_users(_), do: %{}

  def count_for_users(users),
    do: users |> stats_for_users() |> Map.new(fn {id, %{count: count}} -> {id, count} end)

  @doc """
  Count posts created by a single user.

  Returns the number of posts as an integer, or nil if the user has no posts.

  ## Examples

      iex> count_for_user(user_id)
      42

      iex> count_for_user(nonexistent_user)
      nil
  """
  def count_for_user(user) do
    if user_id = Types.uid(user) do
      user_id
      |> query_for_creator()
      |> select([c], count(c.id))
      |> repo().one()
    end
  end

  @doc """
  Whether a user has posted at all.

  For callers that only want the yes or no, such as offering somebody a nudge to write their first post: Postgres stops at the first row it finds, where counting walks every post they ever wrote to answer the same question.

      iex> any_by?(user_id)
      true
  """
  def any_by?(user) do
    if user_id = Types.uid(user) do
      user_id
      |> query_for_creator()
      |> repo().exists?()
    else
      false
    end
  end

  # Helper function to update post metadata during Update activities
  # TODO: move somewhere reusable by other extensions
  defp update_post_assocs(creator, %{id: _pointer_id} = post, attrs) do
    post =
      post
      |> repo().maybe_preload([:sensitive, :tags, :media])
      |> debug("post with old assocs preloaded")

    files = maybe_module(Bonfire.Files)

    # only when the attrs say something about it, as `set_sensitivity/2` reads a missing value as "not sensitive"
    with {:ok, post} <-
           (Map.has_key?(attrs, :sensitive) && Objects.set_sensitivity(post, attrs[:sensitive])) ||
             {:ok, post},
         {:ok, post} <- Bonfire.Tag.maybe_update_tags(creator, post, attrs),
         post = repo().preload(post, :files),
         {:ok, post} <-
           (files && files.maybe_update_media_assoc(creator, post, update_changeset(post), attrs)) ||
             {:ok, post} do
      {:ok,
       post
       |> repo().maybe_preload([:sensitive, :tags, :media], force: true)}
    end
  end

  def update_changeset(%{} = post, attrs \\ %{}) do
    Post.changeset(post, attrs)
  end

  def update(post, attrs \\ %{})

  def update(%Ecto.Changeset{} = changeset, _) do
    changeset
    |> repo().update()
  end

  def update(post, attrs) do
    update_changeset(post, attrs)
    |> update()
  end
end
