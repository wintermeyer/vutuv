defmodule Vutuv.ReportsTest do
  @moduledoc """
  The basic daily activity report: confirmed-by-PIN new registrations and the
  posts, reposts, likes and bookmarks created on one German calendar day, plus
  the overnight email that skips all-zero days.
  """
  use Vutuv.DataCase, async: false

  import Swoosh.TestAssertions

  alias Vutuv.Reports
  alias Vutuv.Reports.DailyReport

  # A winter day, so the Berlin offset is a flat +1h and the UTC bounds are
  # easy to reason about: [2026-01-14 23:00, 2026-01-15 23:00).
  @date ~D[2026-01-15]
  @on_day ~N[2026-01-15 12:00:00]
  @other_day ~N[2026-01-20 12:00:00]

  defp at(naive), do: [inserted_at: naive, updated_at: naive]

  defp like(post, user, naive) do
    Repo.insert!(struct(Vutuv.Posts.PostLike, [post_id: post.id, user_id: user.id] ++ at(naive)))
  end

  defp bookmark(post, user, naive) do
    Repo.insert!(
      struct(Vutuv.Posts.PostBookmark, [post_id: post.id, user_id: user.id] ++ at(naive))
    )
  end

  defp repost(post, user, naive) do
    Repo.insert!(
      struct(Vutuv.Posts.PostRepost, [post_id: post.id, user_id: user.id] ++ at(naive))
    )
  end

  # The top bar's figure lives in a global atomic cell; borrow it for one test.
  defp put_people_total(total) do
    key = {Vutuv.PeopleCounter, :ref}
    previous = :persistent_term.get(key, nil)
    ref = :atomics.new(2, signed: false)
    :atomics.put(ref, 1, total)
    :persistent_term.put(key, ref)

    on_exit(fn ->
      if previous, do: :persistent_term.put(key, previous), else: :persistent_term.erase(key)
    end)
  end

  defp preheader(email) do
    email.html_body
    |> LazyHTML.from_document()
    |> LazyHTML.query("span.preheader")
    |> LazyHTML.text()
    |> String.trim()
  end

  describe "daily/1" do
    test "tallies each metric for the Berlin day, ignoring other days and unconfirmed sign-ups" do
      # Registrations: two PIN-confirmed on the day count; the unconfirmed
      # sign-up and the confirmed one a different day do not.
      insert(:activated_user, at(@on_day))
      insert(:activated_user, at(@on_day))
      insert(:user, [email_confirmed?: false] ++ at(@on_day))
      insert(:activated_user, at(@other_day))

      author = insert(:user)
      post = insert(:post, [user: author] ++ at(@on_day))
      insert(:post, [user: author] ++ at(@on_day))
      insert(:post, [user: author] ++ at(@other_day))

      reposter = insert(:user)
      repost(post, reposter, @on_day)
      repost(post, insert(:user), @other_day)

      like(post, insert(:user), @on_day)
      bookmark(post, insert(:user), @on_day)

      report = Reports.daily(@date)

      assert %DailyReport{
               date: @date,
               registrations: 2,
               posts: 2,
               reposts: 1,
               likes: 1,
               bookmarks: 1
             } = report

      # Every counted metric also carries a sample of the same rows, so the
      # report can name who/what, not just how many.
      assert length(report.details.registrations) == 2
      assert length(report.details.posts) == 2
      assert length(report.details.reposts) == 1
      assert length(report.details.likes) == 1
      assert length(report.details.bookmarks) == 1
    end

    test "the detail sample is capped at detail_limit/0, and the count stays exact" do
      author = insert(:user)
      over = DailyReport.detail_limit() + 3
      for _ <- 1..over, do: insert(:post, [user: author] ++ at(@on_day))

      report = Reports.daily(@date)

      assert report.posts == over
      assert length(report.details.posts) == DailyReport.detail_limit()
    end

    test "counts new Fediverse followers gained that Berlin day" do
      user = insert(:user)

      for naive <- [@on_day, @on_day, @other_day] do
        Repo.insert!(
          struct(
            Vutuv.Fediverse.Follower,
            [
              user_id: user.id,
              actor_uri: "https://social.example/users/#{System.unique_integer([:positive])}",
              inbox_uri: "https://social.example/inbox"
            ] ++ at(naive)
          )
        )
      end

      assert Reports.daily(@date).fediverse_followers == 2
    end

    test "counts the remote followers pruned that Berlin day" do
      user = insert(:user)

      for naive <- [@on_day, @on_day, @other_day] do
        Repo.insert!(
          struct(
            Vutuv.Fediverse.FollowerPrune,
            [user_id: user.id, host: "social.example", status: 410] ++ at(naive)
          )
        )
      end

      report = Reports.daily(@date)

      assert report.fediverse_prunes == 2
      assert [%{host: "social.example"} | _] = report.details.fediverse_prunes
    end

    test "the day range is half-open: the start instant counts, the end instant does not" do
      author = insert(:user)
      # day_start = 2026-01-14 23:00 UTC (inclusive), day_end = 2026-01-15 23:00 (exclusive).
      insert(:post, [user: author] ++ at(~N[2026-01-14 23:00:00]))
      insert(:post, [user: author] ++ at(~N[2026-01-15 23:00:00]))

      assert Reports.daily(@date).posts == 1
    end

    test "an empty day is all zeros" do
      report = Reports.daily(@date)
      assert DailyReport.all_zero?(report)
      assert DailyReport.total(report) == 0
    end
  end

  describe "deliver_daily_email/1" do
    test "mails the operator a German report when the day had activity" do
      insert(:post, at(@on_day))
      put_people_total(60_023)

      assert {:ok, report} = Reports.deliver_daily_email(@date)
      assert report.posts == 1

      assert_email_sent(fn email ->
        assert {"Stefan Wintermeyer", "sw@wintermeyer-consulting.de"} = hd(email.to)
        assert email.subject == "0 neu · 60.023 gesamt · 1 Post · vutuv 15.01.2026"
        assert email.text_body =~ ~r/Personen insgesamt: +60\.023\nNeue Beiträge: +1\n/
        assert email.html_body =~ "60.023"
        assert email.text_body =~ "Neue Beiträge"
        assert email.text_body =~ "Fediverse-Follower"
        assert email.text_body =~ "Zustellbarkeit"
        assert email.text_body =~ "admin/reports?date=2026-01-15"
      end)
    end

    test "lists the new members and posts with names, handles and links" do
      alice =
        insert(
          :activated_user,
          [username: "alice", first_name: "Alice", last_name: "Adams"] ++ at(@on_day)
        )

      post = insert(:post, [user: alice, body: "Hello world\nsecond line"] ++ at(@on_day))

      assert {:ok, _report} = Reports.deliver_daily_email(@date)

      assert_email_sent(fn email ->
        # Registration detail: name, @handle and the profile link.
        assert email.text_body =~ "Alice Adams"
        assert email.text_body =~ "@alice"
        assert email.text_body =~ "/alice"
        assert email.html_body =~ "Alice Adams"

        # Post detail: only the first line, plus the permalink.
        assert email.text_body =~ "Hello world"
        refute email.text_body =~ "second line"
        assert email.text_body =~ "posts/#{post.id}"
        assert email.html_body =~ post.id
      end)
    end

    test "skips an all-zero day, sending nothing" do
      assert Reports.deliver_daily_email(@date) == :skipped
      assert_no_email_sent()
    end

    # The whole mail, both bodies, for the day a page and a topic each gained a
    # Fediverse follower — the case that used to raise while building the detail
    # lines, so no mail went out at all and the loss was silent (the crash
    # happened inside the `DailyReporter` timer callback and the restart simply
    # rescheduled for the next midnight).
    test "renders both bodies when a page and a topic gained a Fediverse follower" do
      organization = insert(:organization)
      tag = insert(:tag)

      for {key, id} <- [organization_id: organization.id, tag_id: tag.id] do
        Repo.insert!(
          struct(
            Vutuv.Fediverse.Follower,
            [
              {key, id},
              {:actor_uri, "https://remote.example/users/#{id}"},
              {:inbox_uri, "https://remote.example/users/#{id}/inbox"},
              {:handle, "@follower_#{id}@remote.example"}
            ] ++ at(@on_day)
          )
        )
      end

      assert {:ok, report} = Reports.deliver_daily_email(@date)
      assert report.fediverse_followers == 2

      assert_email_sent(fn email ->
        # Not one of the subject's three figures, so the preview line has it.
        assert preheader(email) == "2 neue Fediverse-Follower"
        assert email.text_body =~ organization.name
        assert email.text_body =~ "##{tag.name}"
        assert email.text_body =~ "/tags/#{tag.slug}"
        assert email.html_body =~ organization.name
      end)
    end
  end

  describe "deliverability metrics" do
    test "daily/1 tallies bounces and deactivation/freeze/thaw events for the Berlin day" do
      insert(:email_bounce, inserted_at: @on_day)
      insert(:email_bounce, inserted_at: @on_day)
      insert(:email_bounce, inserted_at: @other_day)
      insert(:deliverability_event, action: "address_deactivated", inserted_at: @on_day)
      insert(:deliverability_event, action: "account_frozen", inserted_at: @on_day)
      insert(:deliverability_event, action: "account_thawed", inserted_at: @on_day)
      insert(:deliverability_event, action: "account_frozen", inserted_at: @other_day)

      report = Reports.daily(@date)
      assert report.bounces == 2
      assert report.deactivations == 1
      assert report.freezes == 1
      assert report.thaws == 1
    end

    test "a day with only deliverability events still counts as activity (gets mailed)" do
      insert(:deliverability_event, action: "account_frozen", inserted_at: @on_day)
      refute DailyReport.all_zero?(Reports.daily(@date))
    end
  end

  describe "moderation removals" do
    test "counts accounts removed as spam that Berlin day, ignoring other days" do
      owner = insert(:user)

      case_record =
        Repo.insert!(%Vutuv.Moderation.Case{
          content_type: "user",
          content_id: owner.id,
          owner_id: owner.id,
          status: "upheld"
        })

      for naive <- [@on_day, @other_day] do
        Repo.insert!(
          struct(Vutuv.Moderation.Event,
            case_id: case_record.id,
            action: "owner_removed",
            detail: %{"action" => "deactivate", "reason" => "spam"},
            inserted_at: naive
          )
        )
      end

      report = Reports.daily(@date)
      assert report.spam_removals == 1
      refute DailyReport.all_zero?(report)
    end
  end

  describe "email_subject/1" do
    test "leads with new accounts, people total and posts, grouped the German way" do
      report = %DailyReport{date: @date, registrations: 12, posts: 1_034, people_total: 60_023}

      assert DailyReport.email_subject(report) ==
               "12 neu · 60.023 gesamt · 1.034 Posts · vutuv 15.01.2026"
    end

    test "keeps the zeros but leaves out a total it does not know" do
      for total <- [nil, 0] do
        report = %DailyReport{date: @date, bounces: 2, people_total: total}
        assert DailyReport.email_subject(report) == "0 neu · 0 Posts · vutuv 15.01.2026"
      end
    end
  end

  describe "email_preheader/1" do
    test "lists the other non-zero metrics, with singular/plural German labels" do
      report = %DailyReport{date: @date, registrations: 1, posts: 3, likes: 1_200, freezes: 1}
      assert DailyReport.email_preheader(report) == "1.200 Likes, 1 eingefrorenes Konto"
    end

    test "names the report when the subject already said everything" do
      report = %DailyReport{date: @date, posts: 3}
      assert DailyReport.email_preheader(report) == "Tagesbericht für den 15.01.2026"
    end
  end
end
