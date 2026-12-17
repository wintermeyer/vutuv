defmodule Vutuv.Reports.DailyReport do
  @moduledoc """
  A single day's tally for the operator: confirmed-by-PIN new registrations,
  how many posts, reposts, likes and bookmarks were created, how many new
  Fediverse followers were gained and how many were dropped again because the
  remote account is gone, the day's email-deliverability events (hard bounces,
  address deactivations, account freezes and thaws), the accounts an admin
  removed as spam from a moderation case and the new accounts a check froze by
  itself (`Vutuv.Moderation.LinkSpam`), on one German calendar day
  (`Vutuv.BerlinTime`).

  Every metric also carries a capped `details` sample (`detail_limit/0` rows,
  oldest first) so the report can name *who* and *what*, not just how many:
  the new members, the created posts, the reposters/likers/bookmarkers, the
  new and the pruned Fediverse followers, the bounced/deactivated/frozen/thawed
  addresses and the removed spam accounts. `Vutuv.Reports.daily/1` fills the sample;
  `VutuvWeb.ReportDetails.sections/1` turns it into linked lines for the email
  and the admin page.

  Built by `Vutuv.Reports.daily/1`, rendered on the admin reports page
  (`VutuvWeb.Admin.ReportController`) and mailed each night by
  `Vutuv.Reports.DailyReporter`.
  """

  alias VutuvWeb.UI

  # How many sample rows each metric carries in `details`. The email lists up
  # to this many entries per metric and notes "… und N weitere" beyond it, so
  # a busy day stays a readable overview rather than a wall of every like.
  @detail_limit 25

  @enforce_keys [:date]
  defstruct [
    :date,
    registrations: 0,
    posts: 0,
    reposts: 0,
    likes: 0,
    bookmarks: 0,
    fediverse_followers: 0,
    fediverse_prunes: 0,
    bounces: 0,
    deactivations: 0,
    freezes: 0,
    thaws: 0,
    spam_removals: 0,
    link_spam_freezes: 0,
    # The top bar's people total. Not a figure of `date` but of the moment the
    # mail is built, so only `Vutuv.Reports.deliver_daily_email/1` fills it and
    # the admin page for a past day never shows it.
    people_total: nil,
    # Per-metric sample lists keyed by the metric atom (see the moduledoc); the
    # element shape varies by metric and is normalized in `VutuvWeb.ReportDetails`.
    details: %{}
  ]

  @type t :: %__MODULE__{
          date: Date.t(),
          registrations: non_neg_integer(),
          posts: non_neg_integer(),
          reposts: non_neg_integer(),
          likes: non_neg_integer(),
          bookmarks: non_neg_integer(),
          fediverse_followers: non_neg_integer(),
          fediverse_prunes: non_neg_integer(),
          bounces: non_neg_integer(),
          deactivations: non_neg_integer(),
          freezes: non_neg_integer(),
          thaws: non_neg_integer(),
          spam_removals: non_neg_integer(),
          link_spam_freezes: non_neg_integer(),
          people_total: non_neg_integer() | nil,
          details: %{optional(atom()) => list()}
        }

  @doc "How many sample rows each metric's `details` list holds at most."
  def detail_limit, do: @detail_limit

  # Each metric with its German singular/plural label, in report order. The
  # report email is German-only, so the labels live here rather than in gettext.
  # This list also drives total/1 and all_zero?/1, so a new metric is added in
  # exactly one place.
  @metrics [
    {:registrations, "Registrierung", "Registrierungen"},
    {:posts, "Beitrag", "Beiträge"},
    {:reposts, "Repost", "Reposts"},
    {:likes, "Like", "Likes"},
    {:bookmarks, "Lesezeichen", "Lesezeichen"},
    {:fediverse_followers, "neuer Fediverse-Follower", "neue Fediverse-Follower"},
    {:fediverse_prunes, "entfernter Fediverse-Follower", "entfernte Fediverse-Follower"},
    {:bounces, "Bounce", "Bounces"},
    {:deactivations, "deaktivierte Adresse", "deaktivierte Adressen"},
    {:freezes, "eingefrorenes Konto", "eingefrorene Konten"},
    {:thaws, "aufgetautes Konto", "aufgetaute Konten"},
    {:spam_removals, "als Spam entferntes Konto", "als Spam entfernte Konten"},
    {:link_spam_freezes, "automatisch eingefrorenes Konto", "automatisch eingefrorene Konten"}
  ]

  @doc "Every tallied metric, summed."
  def total(%__MODULE__{} = report) do
    @metrics |> Enum.map(fn {key, _, _} -> Map.fetch!(report, key) end) |> Enum.sum()
  end

  @doc """
  True when every metric is zero, a quiet day. The overnight email is skipped
  on such days (`Vutuv.Reports.deliver_daily_email/1`) so a dead-quiet night
  never mails an all-zeros report.
  """
  def all_zero?(%__MODULE__{} = report), do: total(report) == 0

  @doc """
  The German email subject, read in the iPhone's inbox list without opening the
  mail. That list cuts a subject after some 35 characters, so the three figures
  the operator wants lead it and stand there even at zero, in a fixed order:
  new accounts, the people total from the top bar, posts. The date and the name
  of the thing come last, where being cut off costs nothing.

  The total is left out while it is unknown (`people_total` is nil, or 0 because
  `Vutuv.PeopleCounter` has not been seeded yet).
  """
  def email_subject(%__MODULE__{} = report) do
    [
      "#{number(report.registrations)} neu",
      people_total?(report) && "#{number(report.people_total)} gesamt",
      "#{number(report.posts)} #{if report.posts == 1, do: "Post", else: "Posts"}",
      "vutuv #{german_date(report)}"
    ]
    |> Enum.filter(& &1)
    |> Enum.join(" · ")
  end

  @doc """
  The inbox preview line under the subject: every other non-zero metric, so the
  two lines together are the whole day. Names the report when there is nothing
  to add.
  """
  def email_preheader(%__MODULE__{} = report) do
    case summary_parts(report) do
      [] -> "Tagesbericht für den #{german_date(report)}"
      parts -> Enum.join(parts, ", ")
    end
  end

  @doc "Whether the report knows the people total."
  def people_total?(%__MODULE__{people_total: total}), do: is_integer(total) and total > 0

  defp summary_parts(report) do
    for {key, singular, plural} <- @metrics,
        key not in [:registrations, :posts],
        count = Map.fetch!(report, key),
        count > 0,
        do: "#{number(count)} #{if count == 1, do: singular, else: plural}"
  end

  defp german_date(report), do: Calendar.strftime(report.date, "%d.%m.%Y")

  # The mail is German whatever locale the sending process runs in.
  defp number(count),
    do: Gettext.with_locale(VutuvWeb.Gettext, "de", fn -> UI.delimited_count(count) end)
end
