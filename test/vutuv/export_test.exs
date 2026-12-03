defmodule Vutuv.ExportTest do
  @moduledoc """
  The personal data export (`Vutuv.Export.build/1`). The follow/connect
  simplification means a "connection" is no longer a stored row but a *mutual
  follow*, and the connection-request email opt-in is gone, so the export must
  reflect that model rather than the dropped `connections` table.
  """
  # Sync, like every module that books ad days: `ads.day` carries a unique
  # index, and two async files booking the same day deadlocked (40P01).
  use Vutuv.DataCase, async: false
  alias Vutuv.Export

  test "a conversation with another network names the account on both sides" do
    user = insert(:activated_user, fediverse_followers?: true)

    account =
      Repo.insert!(%Vutuv.Fediverse.RemoteAccount{
        actor_uri: "https://social.example/users/alice",
        inbox_uri: "https://social.example/users/alice/inbox",
        host: "social.example",
        handle: "alice",
        name: "Alice Anders"
      })

    {:ok, conversation} = Vutuv.Chat.fediverse_conversation(user, account, :remote)

    {:ok, _} =
      Vutuv.Chat.record_fediverse_message(conversation, %{
        direction: :in,
        body: "Hallo!",
        remote_object_uri: "https://social.example/statuses/1"
      })

    data = Export.build(user)

    # Nobody over there has a participant row, so both the counterpart and the
    # author have to be read off the conversation and the message instead — or
    # a member asking what vutuv holds about them gets an exchange with nobody
    # in it and a message from nobody.
    assert [%{with: ["alice@social.example"], messages: [message]}] = data.conversations
    assert message.from == "alice@social.example"
    assert message.body == "Hallo!"
  end

  test "connections are derived from mutual follows, one-way follows excluded" do
    user = insert(:activated_user)
    mutual = insert(:activated_user)
    one_way = insert(:activated_user)

    # A mutual follow is vernetzt (a connection); a one-way follow is not.
    follow!(user, mutual)
    follow!(mutual, user)
    follow!(user, one_way)

    data = Export.build(user)

    assert [%{with: with_username, since: since}] = data.connections
    assert with_username == mutual.username
    assert %NaiveDateTime{} = since
    refute Enum.any?(data.connections, &(&1.with == one_way.username))
  end

  test "a member's blocks and private saves are included in the export (schema v3)" do
    user = insert(:activated_user)
    blocked = insert(:activated_user)
    saved_member = insert(:activated_user)

    Vutuv.Social.block_user(user, blocked)
    Vutuv.Social.bookmark_user(user, saved_member)

    {:ok, _} =
      Vutuv.ContentFilters.create_filter(user, %{"kind" => "keyword", "pattern" => "crypto"})

    {:ok, _} =
      Vutuv.PostRewrites.create_rule(user, "@golemde@flipboard.com", %{
        "pattern" => "^Gepostet .*$"
      })

    data = Export.build(user)

    # The exact number moves with every new section; what this case is really
    # about is the v3 content below it.
    assert data.schema_version >= 8
    assert Enum.any?(data.blocked_members, &(&1.member == blocked.username))
    # The private content filters (issue #940) are owner-only, so they ride
    # along in the member's own GDPR export.
    assert Enum.any?(data.content_filters, &(&1.pattern == "crypto"))
    # So do the per-author search-and-replace rules, for the same reason.
    assert Enum.any?(data.post_rewrites, &(&1.account == "@golemde@flipboard.com"))
    assert Enum.any?(data.saved_members.bookmarked, &(&1.member == saved_member.username))
    # The keys exist even when empty, so the export shape stays stable.
    assert Map.has_key?(data.saved_organizations, :liked)
    assert Map.has_key?(data.saved_jobs, :bookmarked)
  end

  test "a started but never sent post is in the export (schema v6)" do
    user = insert(:activated_user)
    :ok = Vutuv.Posts.save_draft(user, nil, %{"body" => "half a thought", "tags" => "elixir"})

    data = Export.build(user)

    # The composer stores drafts on the server so a reload cannot eat them
    # (issue #1148), which makes them the member's own content sitting here —
    # Art. 20 covers them like any published post.
    assert [draft] = data.drafts
    assert draft.body == "half a thought"
    assert draft.tags == "elixir"
    assert draft.replying_to_post_id == nil
    assert draft.image_count == 0
  end

  test "the ads a member saw are in the export, with when and how often (schema v13)" do
    user = insert(:activated_user)

    ad =
      insert(:ad,
        day: ~D[2026-04-14],
        title: "Acme sucht Leute",
        body: "Elixir in Mainz.",
        url: "https://acme.example/jobs"
      )

    insert(:ad_sighting,
      user: user,
      ad: ad,
      first_seen_at: ~U[2026-09-10 08:02:00Z],
      last_seen_at: ~U[2026-09-10 10:31:00Z],
      times_seen: 3
    )

    data = Export.build(user)

    assert data.schema_version >= 13

    assert data.seen_ads == [
             %{
               day: ~D[2026-04-14],
               title: "Acme sucht Leute",
               body: "Elixir in Mainz.",
               url: "https://acme.example/jobs",
               first_seen_at: ~U[2026-09-10 08:02:00Z],
               last_seen_at: ~U[2026-09-10 10:31:00Z],
               times_seen: 3
             }
           ]
  end

  test "a member's ad bookings say where they stand (schema v13)" do
    user = insert(:activated_user)

    insert(:ad,
      user: user,
      day: ~D[2026-04-15],
      approved_at: nil,
      rejected_at: ~U[2026-04-10 09:00:00Z],
      rejection_reason: "Zu laut.",
      price_cents: 99_000
    )

    assert [booking] = Export.build(user).ad_bookings

    assert %{
             status: :rejected,
             rejection_reason: "Zu laut.",
             price_cents: 99_000,
             day: ~D[2026-04-15]
           } =
             booking

    refute Map.has_key?(booking, :approved)
  end

  test "a member's account deletion takes their drafts with it" do
    user = insert(:activated_user)
    :ok = Vutuv.Posts.save_draft(user, nil, %{"body" => "half a thought"})

    {:ok, _} = Vutuv.Accounts.delete_user(user)

    assert Repo.aggregate(Vutuv.Posts.PostDraft, :count) == 0
  end

  test "the profile keeps the live email opt-ins but not the dropped connection-request one" do
    profile = Export.build(insert(:activated_user)).profile

    assert Map.has_key?(profile, :email_on_endorsement)
    assert Map.has_key?(profile, :email_on_follower)
    refute Map.has_key?(profile, :email_on_connection_request)
  end

  test "education entries are included in the export, with their CV category (issue #849)" do
    user = insert(:activated_user)
    insert(:education, user: user, school: "Acme University", degree: "BSc", kind: "school")

    data = Export.build(user)

    assert [%{school: "Acme University", degree: "BSc", kind: "school"}] = data.educations
  end

  test "work experiences carry their CV category (issue #840)" do
    user = insert(:activated_user)
    insert(:work_experience, user: user, title: "Chair", kind: "volunteer")

    data = Export.build(user)

    assert [%{title: "Chair", kind: "volunteer", qualification: nil}] = data.work_experiences
  end

  test "a work experience names the credential it cites (issue #858, schema v4)" do
    user = insert(:activated_user)
    qualification = insert(:qualification, user: user, name: "Gesellenbrief Metallbauer")
    insert(:work_experience, user: user, qualification: qualification)

    data = Export.build(user)

    assert [%{qualification: "Gesellenbrief Metallbauer"}] = data.work_experiences
  end
end
