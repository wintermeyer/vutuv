defmodule Vutuv.ChangesetHelpers do
  @moduledoc false

  import Ecto.Changeset
  use Gettext, backend: VutuvWeb.Gettext

  def validate_url(changeset, field \\ :value) do
    url = get_change(changeset, field)

    if url do
      validate_parsed_url(changeset, field, URI.parse(url))
    else
      changeset
    end
  end

  # An address typed the way people say it out loud ("vutuv.de") is the
  # commonest thing in this field, so the message names the fix rather than
  # the verdict.
  defp validate_parsed_url(changeset, field, %URI{scheme: nil}) do
    add_error(changeset, field, gettext("Please start the address with https:// or http://"))
  end

  # Only http(s) links. A `javascript:`/`data:`/`vbscript:` value would reach a
  # rendered `href` on the public profile and execute on click (stored XSS);
  # the scheme check rejects it before it is ever stored.
  defp validate_parsed_url(changeset, field, %URI{scheme: scheme})
       when scheme not in ["http", "https"] do
    add_error(changeset, field, gettext("Only https:// and http:// addresses work here"))
  end

  # Syntax-only validation: a URI with a scheme and a plausibly-shaped host is
  # accepted. We deliberately do NOT resolve the host here. A DNS lookup inside
  # the changeset would block the request worker for the resolver timeout on an
  # unresolvable or blackholed host, make validation network-dependent and
  # non-deterministic, and act as a DNS-probe vector. Reachability, if wanted,
  # belongs out-of-band (e.g. the post-insert screenshot task setting `broken`).
  defp validate_parsed_url(changeset, field, %URI{host: host}) do
    if plausible_host?(host) do
      changeset
    else
      add_error(changeset, field, gettext("Invalid URL"))
    end
  end

  # A bare single-label host (e.g. "invalid_url") is rejected without touching
  # the network: a real public URL host is dotted (has a TLD), and we still
  # allow the non-dotted IP-literal exceptions. Internal targets are rejected
  # outright — a profile link is screenshotted server-side by headless
  # Chromium, so an internal host would be a readable SSRF (exfiltration via
  # the rendered thumbnail).
  defp plausible_host?(nil), do: false
  defp plausible_host?(""), do: false

  defp plausible_host?(host) do
    cond do
      Vutuv.Ssrf.internal_host?(host) -> false
      String.contains?(host, ".") -> true
      match?({:ok, _}, :inet.parse_address(to_charlist(host))) -> true
      true -> false
    end
  end

  def downcase_value(changeset) do
    update_change(changeset, :value, &String.downcase/1)
  end

  @doc """
  Trims leading/trailing whitespace from each of `fields`, collapsing a value
  left blank to `nil` so a whitespace-only entry counts as absent for
  `validate_required`. Run it right after `cast/3`, before the length
  validations, so they measure the trimmed value.

  The value is also composed to Unicode NFC. Text pasted on a Mac often holds
  decomposed umlauts ("a" plus a combining diaeresis), two codepoints where
  the member sees one character, so without this a tagline the counter shows
  well under its cap is refused by the codepoint count `varchar` enforces.
  """
  def trim_fields(changeset, fields) do
    Enum.reduce(fields, changeset, fn field, acc ->
      update_change(acc, field, &trim_or_nil/1)
    end)
  end

  defp trim_or_nil(value) when is_binary(value) do
    case value |> String.trim() |> String.normalize(:nfc) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp trim_or_nil(value), do: value

  @nul <<0>>

  @doc """
  Takes the NUL bytes out of every `:string` change on the changeset.

  A NUL is valid UTF-8 and Postgres refuses it (`22021
  character_not_in_repertoire`), so one in a value we store is not a display
  glitch — it is a raise on `Repo.insert`, which any server that can hand us a
  string can trigger (issue #1767).

  `Vutuv.RemoteHtml` already scrubs the bodies it reduces to text, but that
  guards one door. The display strings beside a body — an actor's handle and
  name, an attachment's alt text, the URIs — are copied straight out of the
  JSON, truncated and cast, and each new ingest path would have to remember the
  scrub again. So it goes at the write instead, where the byte would reach the
  driver: run it after the last `cast/3` and before the validations, so what is
  measured is what is stored.

  Only `:string` changes are walked. A `:binary` column holds bytes, and a NUL
  in those is data, not a mistake — silently rewriting one would corrupt it.
  """
  def scrub_nul(%Ecto.Changeset{changes: changes, types: types} = changeset) do
    Enum.reduce(changes, changeset, fn {field, value}, acc ->
      if is_binary(value) and Map.get(types, field) == :string and
           String.contains?(value, @nul) do
        put_change(acc, field, String.replace(value, @nul, ""))
      else
        acc
      end
    end)
  end

  @doc """
  Drops any of `fields` whose change is not an ordinary `http(s)` web address.

  The sibling of `scrub_nul/1`, and for the same reason: these columns hold URLs
  copied out of another server's JSON, and they end up in an `href`. A value
  like `javascript:1` does not merely render oddly — `Phoenix.Component.link/1`
  calls `valid_destination!/2`, which **raises** on a scheme it does not know,
  so one hostile URL takes down every render of the page that shows it. The
  member whose feed it is has no way to remove it, and the socket dies on each
  reconnect until the cache entry expires.

  Dropped, not refused. These are optional display fields, and the rule the
  quote-URI cap already states holds here too: one bad optional field must not
  take an otherwise good post out of every feed. What is lost is a link; what a
  refusal would lose is the post.

  Run after the last `cast/3`, like `scrub_nul/1`, so what is validated is what
  would be stored.
  """
  def drop_non_web_urls(%Ecto.Changeset{} = changeset, fields) do
    Enum.reduce(fields, changeset, &drop_unless_web_url/2)
  end

  defp drop_unless_web_url(field, changeset) do
    case fetch_change(changeset, field) do
      {:ok, value} when is_binary(value) -> keep_or_drop(changeset, field, value)
      _ -> changeset
    end
  end

  defp keep_or_drop(changeset, field, value) do
    if web_url?(value), do: changeset, else: put_change(changeset, field, nil)
  end

  @doc """
  Whether `value` is an ordinary web address: `http`/`https` and a real host.

  The one definition of "safe to put in an `href`" for a string that came from
  somewhere else. Everything `Phoenix.Component.link/1` would raise on — and
  everything a browser would treat as a script or a local file — answers false.

  **The host we read has to be the host a browser opens.** `URI.parse/1` is
  lenient where a browser's URL parser is not: it reads
  `https://victim.example\\@evil.example/../@alice` as a login on
  `evil.example`, while a browser takes the backslash for a slash and opens
  `victim.example`. A hand-typed tag source filed exactly that as its own
  member's post, and it was drawn under the victim's profile. So a backslash,
  whitespace or a control character anywhere, a login in front of the host
  (`user@`, `%5C@`), or anything else `URI.new/1` refuses answers false too.
  Measured over the 15,792 addresses a copy of production held in these columns,
  none of them was refused by this and accepted by the lenient reading.
  """
  def web_url?(value) when is_binary(value) do
    with false <- String.contains?(value, "\\"),
         {:ok, %URI{scheme: scheme, host: host, userinfo: nil}}
         when scheme in ["http", "https"] and is_binary(host) <- URI.new(value) do
      host != "" and not String.match?(value, ~r/[\s[:cntrl:]]/u)
    else
      _ -> false
    end
  end

  def web_url?(_value), do: false

  def normalize_name(string) do
    string
    |> String.normalize(:nfd)
    |> String.replace(~r/\W/u, "")
  end

  @doc """
  Validates a profile "period" entry's dates — shared by the work-experience
  and education changesets so the two can't drift: a month requires its year,
  the end must not precede the start, and each year sits in
  `1920..current_year` (matching the form's year <select>).
  """
  def validate_period(changeset) do
    changeset
    |> validate_dates()
    |> validate_inclusion(:start_month, 1..12)
    |> validate_inclusion(:end_month, 1..12)
    |> validate_number(:start_year,
      greater_than_or_equal_to: 1920,
      less_than_or_equal_to: current_year()
    )
    |> validate_number(:end_year,
      greater_than_or_equal_to: 1920,
      less_than_or_equal_to: current_year()
    )
  end

  defp validate_dates(changeset) do
    end_month = get_field(changeset, :end_month)
    end_year = get_field(changeset, :end_year)
    start_month = get_field(changeset, :start_month)
    start_year = get_field(changeset, :start_year)

    changeset =
      if presence_correct?(start_year, start_month),
        do: changeset,
        else: add_error(changeset, :start_year, "If month is present, year must be present.")

    changeset =
      if presence_correct?(end_year, end_month),
        do: changeset,
        else: add_error(changeset, :end_year, "If month is present, year must be present.")

    changeset =
      if date_range_correct?(start_year, end_year),
        do: changeset,
        else: add_error(changeset, :end_month, "End date must be later than start date")

    if start_year && end_year && start_year == end_year do
      if date_range_correct?(start_month, end_month),
        do: changeset,
        else: add_error(changeset, :end_month, "End date must be later than start date")
    else
      changeset
    end
  end

  # A month without a year is the only invalid combination.
  defp presence_correct?(year, month) do
    not is_nil(year) or is_nil(month)
  end

  defp date_range_correct?(start, finish) when is_nil(start) or is_nil(finish), do: true
  defp date_range_correct?(start, finish), do: start <= finish

  # The upper bound on a period year, matching the form's year <select>
  # (@current_year..1920): a period can't start or end in a future year.
  defp current_year, do: Vutuv.BerlinTime.today().year
end
