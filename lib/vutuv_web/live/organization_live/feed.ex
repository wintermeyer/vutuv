defmodule VutuvWeb.OrganizationLive.Feed do
  @moduledoc """
  The feed a page reads (`/organizations/:slug/feed`, issue #1336) — what the
  members and pages it follows have published. This is the direction #1334 and
  #1335 deliberately left out: a page that can publish but not read is
  one-directional, and a feed is derived from follows, so it could not exist
  before a page could follow.

  **Publishers only**, unlike the activity list beside it, and the difference is
  the point: activity is news *about* the page, which the whole team may read,
  while this is the page's own reading — part of speaking for it.

  **The action bar under each card belongs to the acting member, not to the
  page.** A page has no likes or bookmarks of its own yet, so a bar bound to it
  would have no owner; a like here is the person's, from their own account. What
  the viewer never does is widen the feed: its contents come from the page's
  follow graph alone, so two publishers reading it see the same posts.

  **Two card shapes, because the feed has two kinds of entry.** Three of its
  four sources carry a vutuv post; the fourth (accounts the page follows on
  other networks) carries a cached remote post and a `nil` post, so a page that
  followed one address out there 500ed this whole view until the branch below
  existed (issue #1482) — the same split `VutuvWeb.PostLive.Feed` and the tag
  timeline make.

  **A row is a conversation, and it is drawn as one** (issue #1880). Several
  posts of one thread reaching the same page arrive as a single entry with the
  rest on `:ancestors`; this view drew the carrier alone, so a post a followed
  member had answered simply left the feed — the cursor had already walked past
  its own row, so no later page brought it back. It renders the same
  `<.post_thread_entry>` the member feed does, which was the way out the note
  above `Posts.collapse_threads/1` named. What it still does not pay for is
  `threads: true`: no thread root is fetched and no reply from another network
  is woven in, so a row whose parent never reached this page keeps its plain
  "Replying to" banner.

  Embedded via `live_render` from `VutuvWeb.OrganizationController`, which gates
  it before this ever mounts.
  """

  use VutuvWeb, :live_view

  import VutuvWeb.OrganizationComponents, only: [manage_header: 1]
  import VutuvWeb.PostComponents, only: [post_thread_entry: 1, remote_post_card: 1]

  alias Vutuv.Organizations
  alias Vutuv.Posts
  alias VutuvWeb.Live.InitAssigns
  alias VutuvWeb.Live.RemoteImages
  alias VutuvWeb.Live.RemotePostActions
  alias VutuvWeb.OrganizationLive.ManageGate

  # A picture on a card from another network appears the moment the AI gate
  # releases it (issue #1801). This page holds its entries in a plain assign,
  # so the redraw below is a re-assign rather than a stream write.
  on_mount(VutuvWeb.Live.RemoteImages)

  @impl true
  def mount(_params, session, socket) do
    socket = InitAssigns.assign_embedded(socket, session)

    # The role is re-asked here, not left to the controller that embedded
    # this page — see `VutuvWeb.OrganizationLive.ManageGate`.
    case ManageGate.allow(socket, session, &Organizations.publisher?/2) do
      {:ok, organization, socket} ->
        {:ok,
         socket
         |> assign(:organization, organization)
         |> assign(:page_title, gettext("Feed – %{name}", name: organization.name))
         |> load_feed(nil)}

      {:refused, socket} ->
        {:ok, socket}
    end
  end

  defp load_feed(socket, cursor) do
    page =
      Posts.organization_feed_page(socket.assigns.organization,
        cursor: cursor,
        viewer: socket.assigns.current_user
      )

    existing = if cursor, do: socket.assigns.entries, else: []
    seen = if cursor, do: socket.assigns.engagement, else: %{}

    socket
    |> assign(:entries, existing ++ page.entries)
    |> assign(
      :engagement,
      Map.merge(seen, engagement_map(page.entries, socket.assigns.current_user))
    )
    |> assign(:more?, page.more?)
    |> assign(:cursor, page.next_cursor)
  end

  # One engagement read for the whole page instead of one per card: without a
  # handed-in map every card's action bar falls back to its own
  # `Posts.post_engagement/2`, which is twenty extra round trips at the default
  # feed limit.
  #
  # Read through `Posts.thread_posts/1`, which answers the carrier **and** the
  # posts folded under it — every one of those draws a card with its own bar, so
  # a list of carriers alone left each nested card to load its own. It answers
  # `[]` for a row from another network, which carries no vutuv post at all.
  defp engagement_map(entries, viewer) do
    entries
    |> Enum.flat_map(&Posts.thread_posts/1)
    |> Enum.map(& &1.id)
    |> Posts.post_engagement_map(viewer)
  end

  @impl true
  def handle_event("load-more", _params, socket),
    do: {:noreply, load_feed(socket, socket.assigns.cursor)}

  # Reporting a cached post from another network is the reader's own act, like
  # the like and the bookmark under the card: it deletes our copy for everybody
  # here, so the row leaves in the same round trip rather than sitting there
  # until the next load.
  def handle_event("report-remote-post", %{"id" => id}, socket) do
    RemotePostActions.report(socket, id, &drop_remote_entry(&1, id))
  end

  # Muting is no longer gated on following the author, so the
  # card's menu offers it wherever it is rendered and this page owes both
  # events — an unhandled `phx-click` takes the LiveView down. The rows go the
  # way a reported one does.
  def handle_event("mute-remote-account", %{"id" => account_id}, socket) do
    RemotePostActions.mute(socket, account_id, &drop_account_entries(&1, account_id))
  end

  def handle_event("mute-remote-reposts", %{"id" => account_id}, socket) do
    RemotePostActions.mute_reposts(socket, account_id, &drop_boosted_entries(&1, account_id))
  end

  def handle_event("mute-remote-reposts-of", %{"id" => account_id}, socket) do
    RemotePostActions.mute_reposts_of(socket, account_id, &drop_carried_entries(&1, account_id))
  end

  defp drop_remote_entry(socket, remote_post_id) do
    update(socket, :entries, fn entries ->
      Enum.reject(entries, &(&1[:remote_post] && &1.remote_post.id == remote_post_id))
    end)
  end

  defp drop_account_entries(socket, account_id) do
    update(socket, :entries, fn entries ->
      Enum.reject(entries, &(&1[:remote_post] && &1.remote_post.remote_account_id == account_id))
    end)
  end

  defp drop_boosted_entries(socket, account_id) do
    update(socket, :entries, fn entries ->
      Enum.reject(entries, &(&1[:boosted_by] && &1.boosted_by.id == account_id))
    end)
  end

  # The mirror image: rows where this account is the **author** and somebody
  # else did the carrying — a boost or a member's reshare alike, since the query
  # drops both on the next load. Its own rows stay, which is the whole
  # difference to muting it outright.
  defp drop_carried_entries(socket, account_id) do
    update(socket, :entries, fn entries ->
      Enum.reject(entries, fn entry ->
        (entry[:boosted_by] || entry[:reposted_by]) && entry[:remote_post] &&
          entry.remote_post.remote_account_id == account_id
      end)
    end)
  end

  @impl true
  def handle_info({:remote_images_changed, %{remote_post_id: id}}, socket) do
    {:noreply, restate_remote_images(socket, id)}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  # Every open page hears every picture that moves anywhere, so the cheap "is it
  # even on this page" question comes before the read.
  defp restate_remote_images(socket, remote_post_id) do
    if Enum.any?(socket.assigns.entries, &RemoteImages.draws?(&1, remote_post_id)) do
      pictures = RemoteImages.pictures(remote_post_id)

      update(socket, :entries, fn entries ->
        Enum.map(entries, &RemoteImages.restate_entry(&1, remote_post_id, pictures))
      end)
    else
      socket
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="mx-auto max-w-2xl py-6">
      <.manage_header
        organization={@organization}
        active={:feed}
        viewer={@current_user}
      />

      <h1 class="text-2xl font-bold text-slate-900 dark:text-slate-100">{gettext("Feed")}</h1>
      <p class="mt-1 text-sm text-slate-600 dark:text-slate-400">
        {gettext("What the members and organizations this page follows have published. Liking or saving something here is done from your own account, not the page's.")}
      </p>

      <p :if={@entries == []} class="mt-6 text-sm text-slate-600 dark:text-slate-400">
        {gettext("Nothing here yet. This page does not follow anyone, or nobody it follows has published.")}
      </p>

      <div :if={@entries != []} class="mt-6 space-y-4">
        <%= for entry <- @entries do %>
          <%= if Posts.remote_feed_entry?(entry) do %>
            <%!-- A post by an account the page follows out there — the fourth
            source, and one that carries no vutuv post at all (`entry.post` is
            nil). It wears the same remote card every other surface draws,
            inside the card shell `<.post_card surface={:card}>` renders for
            the local half beside it. No Mute: that lever belongs to the
            reader's OWN follow, and this feed is built from the page's follow
            graph alone — muting here would leave the card exactly where it is.
            The page's subscriptions are taken back on the Follows tab. --%>
            <.card>
              <.remote_post_card
                live?
                remote_post={entry.remote_post}
                images={entry[:images] || []}
                marks={entry[:marks]}
                viewer={@current_user}
                following?={false}
              />
            </.card>
          <% else %>
            <%!-- A row is a **conversation**, not a post (issue #1880).
            `Posts.collapse_threads/1` folds every post of one thread that
            reached this page into a single entry and hangs the rest off
            `:ancestors`; the flat `<.post_card>` here drew only the carrier, so
            a post a followed member had answered left this feed for good — the
            cursor had already walked past its own row. The same component the
            member feed uses stacks them, so a page reads a thread the way its
            publishers read theirs. --%>
            <.post_thread_entry
              entry_id={entry.id}
              post={entry.post}
              ancestors={entry[:ancestors]}
              engagement={@engagement[entry.post.id]}
              ancestor_engagement={@engagement}
              viewer={@current_user}
              conn_or_socket={@socket}
              surface={:card}
            />
          <% end %>
        <% end %>
      </div>

      <div :if={@more?} class="mt-6 text-center">
        <.button variant="secondary" phx-click="load-more" id="load-more-feed">
          {gettext("Load more")}
        </.button>
      </div>
    </div>
    """
  end
end
