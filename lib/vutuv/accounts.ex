defmodule Vutuv.Accounts do
  @moduledoc """
  The Accounts context. Handles user registration, authentication,
  email management, and slugs.
  """

  import Ecto.Query
  import Vutuv.Moderation.Query, only: [account_confirmed_row: 1, account_hidden_row: 1]

  import Vutuv.SearchText,
    only: [
      contains: 1,
      equals: 1,
      name_ilike: 3,
      normalize_search: 1,
      person_ilike: 4,
      starts_with: 1
    ]

  require Logger

  # Enables the bare `gettext/1` macro for the PIN / status strings below.
  use Gettext, backend: VutuvWeb.Gettext

  alias Plug.Conn
  alias Vutuv.AccountEvents
  alias Vutuv.Accounts.Email
  alias Vutuv.Accounts.HandleChangeNotification
  alias Vutuv.Accounts.LoginPin
  alias Vutuv.Accounts.ReservedSlugs
  alias Vutuv.Accounts.SearchTerm
  alias Vutuv.Accounts.User
  alias Vutuv.Accounts.UsernameChange
  alias Vutuv.Accounts.ViewerExclusion
  alias Vutuv.Activity
  alias Vutuv.Deliverability
  alias Vutuv.Handles
  alias Vutuv.Identity
  alias Vutuv.Images
  alias Vutuv.LoginCodes
  alias Vutuv.Mentions
  alias Vutuv.Moderation
  alias Vutuv.Moderation.ImageScans
  alias Vutuv.Notifications.Bounces
  alias Vutuv.Notifications.Emailer
  alias Vutuv.Ordering
  alias Vutuv.Pages
  alias Vutuv.PeopleCounter
  alias Vutuv.Profiles.Address
  alias Vutuv.Profiles.Education
  alias Vutuv.Profiles.WorkExperience
  alias Vutuv.Repo
  alias Vutuv.SignupTrap
  alias Vutuv.Social.Block
  alias Vutuv.Uploads.Crop

  # ── Registration ──

  def register_user(conn, user_params, assocs \\ []) do
    changeset =
      user_params
      |> registration_username()
      |> user_changeset(conn, user_params, assocs)

    # A scripted sign-up (`Vutuv.SignupTrap`) is recorded and answered as
    # `{:trapped, email}` before anything is written; the caller shows it the
    # PIN screen through `pretend_registration/2`.
    with :ok <- SignupTrap.trap(conn, changeset, user_params) do
      insert_registration(changeset, user_params)
    end
  end

  defp insert_registration(changeset, user_params) do
    # The member's registry row (issue #941) is written in the same transaction
    # as the insert, so the shared handle namespace stays airtight: an
    # auto-generated handle already avoids every taken handle
    # (registration_username/1 checks the `handles` registry), and this insert is
    # the DB backstop for the rare race.
    Ecto.Multi.new()
    |> Ecto.Multi.insert(:user, changeset)
    |> Ecto.Multi.run(:handle, fn repo, %{user: user} -> Handles.put_user_handle(repo, user) end)
    |> Repo.transaction()
    |> case do
      {:ok, %{user: user}} ->
        # The sign-up form's "Your tags" field (the virtual `tag_list`): turn
        # it into real user tags now that the user row exists. The field is
        # split on commas only (`parse_tag_names/1`), so a member who types
        # "Ruby on Rails, Go" gets those two tags and not four;
        # `canonical_tag_names/1` then resolves each name to the tag it really
        # names — an alternative name becomes its topic (issue #1338) — and
        # drops the repeats ("Go, go", "ROR, Ruby on Rails") before they can
        # trip the unique constraint, so no per-tag insert error is silently
        # swallowed here. The insert above only succeeds when this same
        # parse+resolve yields at least three tags
        # (User.registration_changeset/2's minimum), so a fresh account always
        # lands with tags attached.
        user_params["tag_list"]
        |> Vutuv.Tags.parse_tag_names()
        |> Vutuv.Tags.canonical_tag_names()
        |> Enum.each(&Vutuv.Tags.add_user_tag(user, &1))

        user = Repo.preload(user, user_tags: [:tag])
        # Registration deliberately talks to nobody outside this server. It used
        # to fetch a gravatar.com picture here in a background task, which told
        # a US service that this email address had just signed up — see
        # import_gravatar_avatar/1, which is now the member's own button.
        # The landing-page counter is bumped on confirmation, not here (issue
        # #781) — see activate_user/1. A sign-up that never confirms is swept by
        # delete_unconfirmed_registrations/1 and must not inflate the total.
        {:ok, user}

      # The insert failed on the user changeset (invalid input, email taken):
      # return it unchanged so taken_email/1 can still classify it.
      {:error, :user, changeset, _} ->
        {:error, changeset}

      # The registry insert lost a race for the auto-generated handle (all but
      # impossible): surface it as a username error rather than a raw exception.
      {:error, :handle, _handle_changeset, _} ->
        {:error,
         changeset
         |> Ecto.Changeset.add_error(:username, "has already been taken")
         |> Map.put(:action, :insert)}
    end
  end

  @doc """
  The address a failed `register_user/3` collided on, or `nil` when it failed
  for any other reason — i.e. the emails unique constraint fired. The sign-up
  controller masks exactly this case so the form can't leak whether an address
  has an account; classifying it here keeps that security-relevant rule next to
  the constraint that defines it rather than in the web layer.

  `unique_constraint` only fires after the INSERT, which Ecto attempts only on
  an otherwise-valid changeset, so a genuine input error (bad format, missing
  name) never coincides with it.

  It returns the **address** rather than a boolean because the caller's next act
  is mailing that address a "somebody tried to register you" notice, and it used
  to read the address back out of the params instead. Those two answers were not
  the same answer: the params extraction matched `emails[0]` alone, while
  `several_emails?/1` counts entries rather than keys, so a single address
  posted as `emails[1]` was cast, collided, and then handed the notifier a nil
  — `String.downcase/2` four frames down, on an unauthenticated endpoint, for
  anyone who knew one member's address. One owner, and the notice now goes to
  the address that really collided.
  """
  def taken_email(%Ecto.Changeset{} = changeset) do
    changeset
    |> Ecto.Changeset.get_change(:emails, [])
    |> Enum.find_value(fn email_changeset ->
      collided? =
        Enum.any?(email_changeset.errors, fn
          {:value, {_message, opts}} -> Keyword.get(opts, :constraint) == :unique
          _ -> false
        end)

      collided? && Ecto.Changeset.get_field(email_changeset, :value)
    end)
  end

  # The initial handle, generated from the name (underscore style, unique,
  # never reserved). nil when no name was given - user_changeset/4 turns that
  # into a changeset error so registration fails cleanly.
  defp registration_username(user_params) do
    if user_params["first_name"] != nil or user_params["last_name"] != nil do
      struct = %User{first_name: user_params["first_name"], last_name: user_params["last_name"]}

      # Collision-avoidance stays scoped to existing member handles (unchanged).
      # The shared `handles` registry insert in register_user/3 is the DB backstop
      # for the rare case an auto-handle equals an organization handle (issue #941).
      Vutuv.SlugHelpers.gen_handle_unique(struct, User, :username, ReservedSlugs.list())
    end
  end

  defp user_changeset(slug_value, conn, user_params, assocs) do
    search_terms = SearchTerm.create_search_terms(user_params)

    changeset =
      %User{}
      # Both viewer-clock fields are set below from sources the visitor did not
      # type into a labelled field, so neither may come out of the form params.
      |> User.registration_changeset(Map.drop(user_params, ~w(date_region time_zone)))
      |> Ecto.Changeset.put_assoc(:search_terms, search_terms)
      |> put_registration_username(slug_value)
      |> Ecto.Changeset.put_change(:locale, conn.assigns[:locale])
      |> put_viewer_clock(conn, user_params)

    Enum.reduce([changeset | assocs], fn {type, params}, changeset ->
      Ecto.Changeset.put_assoc(changeset, type, [params])
    end)
  end

  # A new account starts on its own clock (issue #1502): the date shape comes
  # from the browser's `Accept-Language` (`VutuvWeb.Plug.Locale` already guessed
  # it for this request) and the time zone from a hidden field the sign-up form
  # fills with `Intl.DateTimeFormat().resolvedOptions().timeZone`. Neither is a
  # question anybody is asked — a form that opens by asking where you are is a
  # worse first impression than a stamp the member can correct later on
  # /settings/preferences.
  #
  # Both are dropped rather than refused when they don't check out. A hidden
  # field and a request header are not something a member can see or retype, so a
  # browser reporting a zone this installation's tzdata does not carry (an ICU
  # build ahead of ours) must not fail the sign-up with an error pointing at a
  # field that is not on the screen. `nil` there means "inherit the installation
  # default", which is exactly the right answer.
  defp put_viewer_clock(changeset, conn, user_params) do
    zone = user_params["time_zone"]

    changeset
    |> Ecto.Changeset.put_change(:date_region, conn.assigns[:browser_date_region])
    |> Ecto.Changeset.put_change(:time_zone, if(Vutuv.TimeZones.known?(zone), do: zone))
  end

  defp put_registration_username(changeset, nil),
    do: Ecto.Changeset.add_error(changeset, :username, "can't be generated without a name")

  defp put_registration_username(changeset, slug_value) do
    changeset
    |> Ecto.Changeset.put_change(:username, slug_value)
    # The generator already dodged collisions; this catches the race where two
    # registrations generate the same handle at once.
    |> Ecto.Changeset.unique_constraint(:username)
  end

  @doc """
  Whether this installation offers the gravatar.com avatar import at all
  (`:fetch_gravatar`, off on an air-gapped intranet install).

  The settings page asks this before rendering the button, so an installation
  that cannot reach the internet offers nothing it can never deliver.
  """
  def gravatar_import_available?, do: Application.get_env(:vutuv, :fetch_gravatar, true)

  @doc """
  Fetches the member's gravatar.com picture and stores it as their avatar.

  **Only ever called because the member asked for it** — the button on
  /settings/profile. Registration used to do this by itself, in a background
  task, for every sign-up: an MD5 of the address went to gravatar.com (a US
  service) before the member had heard of the feature, which handed a third
  party the fact that this address had just joined vutuv, and made a liar of
  the "no data goes to third parties" promise on the privacy page for the sake
  of a convenience nobody had asked for. Nothing reaches gravatar.com now
  unless somebody presses the button; that press is the consent, and it is the
  only thing that makes the transfer honest.

  Returns:

    * `{:ok, user}` — a picture came back and is now the avatar
    * `{:error, :not_found}` — gravatar.com has nothing for this address
      (its own answer to the `d=404` parameter, and the common case)
    * `{:error, :unavailable}` — gravatar.com could not be reached, or
      answered with something we could not use
    * `{:error, changeset}` — the picture arrived but would not store

  The caller says which of those the member reads; each one is a different
  sentence, because "we found nothing" and "we could not ask" are different
  news and a single "didn't work" would leave them guessing.
  """
  def import_gravatar_avatar(%User{} = user) do
    user = Repo.preload(user, :emails)

    case user.emails do
      [%{md5sum: md5} | _] when is_binary(md5) -> do_import_gravatar(user, md5)
      _no_address -> {:error, :not_found}
    end
  end

  defp do_import_gravatar(user, md5) do
    url = "https://www.gravatar.com/avatar/#{md5}?s=130&d=404"

    options =
      Keyword.merge(
        # A member is sitting in front of this waiting for an answer, so it
        # stays on the request path with the short timeouts the background
        # task used — and `retry: false`, because Req's default ladder would
        # hold the page for several seconds before saying "not reachable".
        [url: url, receive_timeout: 2000, connect_options: [timeout: 2000], retry: false],
        Application.get_env(:vutuv, :gravatar_req_options, [])
      )

    case Req.get(options) do
      {:ok, %Req.Response{status: 404}} ->
        {:error, :not_found}

      {:ok, %Req.Response{status: 200, body: body, headers: headers}} when is_binary(body) ->
        store_gravatar_body(user, body, find_content_type(headers))

      _other ->
        {:error, :unavailable}
    end
  rescue
    error ->
      Logger.warning("gravatar import failed for user ##{user.id}: #{inspect(error)}")
      {:error, :unavailable}
  end

  defp store_gravatar_body(user, body, content_type) do
    # Path.join, not `tmp_dir <> "/" <> name`: the leading slash used to live in
    # `filename` itself, so the users row ended up holding "/handle.jpg" where
    # an ordinary upload stores "handle.jpg".
    filename = "#{user.username}.#{gravatar_extension(content_type)}"
    path = Path.join(System.tmp_dir(), filename)

    upload = %Plug.Upload{content_type: content_type, filename: filename, path: path}

    with :ok <- File.write(path, body),
         # Through update_user/2 so the avatar file is written only after the
         # row commits (issue #776), the same as the edit-profile path.
         {:ok, imported} <- update_user(user, %{avatar: upload}) do
      {:ok, imported}
    else
      {:error, %Ecto.Changeset{} = changeset} -> {:error, changeset}
      _write_failed -> {:error, :unavailable}
    end
  end

  defp find_content_type(headers) do
    case Map.get(headers, "content-type") do
      [value | _] -> value
      _ -> "image/jpeg"
    end
  end

  # A whitelisted file extension from the response content type — dropping any
  # `; charset=...` parameter so the filename isn't e.g. `png; charset=binary`
  # (which fails the avatar extension whitelist and silently drops the import).
  defp gravatar_extension(content_type) do
    case content_type |> String.split(";", parts: 2) |> hd() |> String.trim() do
      "image/png" -> "png"
      _ -> "jpg"
    end
  end

  # ── Authentication ──

  @doc """
  Signs `user` in on `conn`. `factor` names what proved it was them (`"pin"`,
  `"authenticator"`, `"list_code"`, `"passkey"`) and is recorded with the
  sign-in in the account-activity log, so the member can later tell an ordinary
  login of their own from one they never made.
  """
  def login(conn, user, factor \\ nil) do
    user = activate_user(user)

    # Mint a server-side session row so this device can be listed and revoked
    # remotely (issue #794) and a noteworthy login can be emailed about (issue
    # #786). The raw token rides in the cookie; only its hash is stored.
    {token, session} = Vutuv.Sessions.start_session(user, conn)

    # The durable half of "was that me?" (issue #1087): the security email fires
    # only for a NOTEWORTHY login, this records every one of them.
    AccountEvents.record(user, "signed_in", conn: conn, factor: factor)

    conn
    |> Conn.assign(:current_user, user)
    |> Conn.put_session(:user_id, user.id)
    |> Conn.put_session(:session_token, token)
    # Each session gets its OWN live-socket topic (not the shared per-user one),
    # so revoking a single device disconnects only its sockets. The LiveView
    # socket subscribes to this topic on connect; logout, remote revocation and
    # the stale-session sweep broadcast "disconnect" on it so live views never
    # outlive the session that mounted them.
    |> Conn.put_session(:live_socket_id, Vutuv.Sessions.socket_id(session))
    |> Conn.configure_session(renew: true)
  end

  @doc """
  Step 1 of the PIN login: stash the pending identity in the signed cookie
  and advance to the PIN-entry screen. Always returns `{:ok, conn}` — the
  response must **not** reveal whether an account exists for `email`, or it
  becomes an enumeration oracle. A PIN is mailed only when the address
  belongs to an account; an attacker who guesses an unknown address gets
  the identical PIN screen but never receives a PIN.
  """
  def login_by_email(conn, email, flow)
      when is_binary(email) and flow in [:login, :registration] do
    advance_to_pin_screen(conn, email, &send_login_pin/2, flow)
  end

  @doc """
  Step 1 of registration when the address is **already taken**.

  Two kinds of "taken" hide behind that, and they need opposite answers. An
  established member gets the notice below. An **abandoned sign-up** — an
  account created minutes ago whose PIN was never entered — gets a fresh login
  PIN instead, because the person filling in the form is that same person having
  another go, and the alternative is what they used to get: a PIN screen and no
  PIN, with the way out mentioned only inside an email. That covers a deliberate
  cancel-and-retry, but far more often a double-submitted form, a back button or
  a lost tab. `pin_allowed?` is the caller's rate-limit verdict: a PIN carries a
  credential, so it must not be mailable without a budget, and a spent budget
  falls back to the notice.

  The account is **not** rewritten from the second attempt's fields. It is the
  same address either way, the profile is editable the moment they are in, and
  a write path here could be aimed at a stranger's half-finished sign-up.

  The sign-up form must not betray that an account exists, so this returns the
  exact same `{:ok, conn}` — same pin cookie, same PIN-entry screen — as a fresh
  sign-up:
  the response is byte-identical, which closes the enumeration oracle the
  inline "has already been taken" error used to be. The truth reaches only the
  address owner's inbox, where `Emailer.registration_attempt_email/2` tells
  them someone tried to register and links them to the login page. No PIN is
  sent, so the notice carries nothing a non-owner could act on.
  """
  def notify_registration_attempt(conn, email, pin_allowed?)
      when is_binary(email) and is_boolean(pin_allowed?) do
    notify = fn user, address ->
      if pin_allowed? and incomplete_registration?(user) do
        send_login_pin(user, address)
      else
        send_registration_attempt_notice(user, address)
      end
    end

    advance_to_pin_screen(conn, email, notify, :registration)
  end

  @doc """
  Step 1 of a registration `Vutuv.SignupTrap` caught: the same PIN screen and
  pin cookie a real sign-up gets, and no mail, not even the "somebody tried to
  register" notice to a member whose address the form named. No account was
  created, so a new address has nothing behind it that "send the PIN again"
  could mail either.
  """
  def pretend_registration(conn, email) when is_binary(email) do
    {:ok, put_pin_cookie(reset_login_session(conn), String.downcase(email), :registration)}
  end

  # The shared, enumeration-safe step 1 behind the flows above: look the
  # address up, hand a found account to `notify` (a login PIN, or the
  # registration-attempt notice), and advance to the PIN screen the same way
  # whether or not it was found — the response never depends on existence.
  #
  # Both doors above guard `is_binary(email)` rather than letting a nil reach
  # the `String.downcase/1` below. It is the one argument here that is a
  # credential destination, and a caller that does not know where the PIN goes
  # has a bug: a nil used to raise four frames down, which read as a crash in
  # `String`, and a nil made into a silent no-op would be worse still — the
  # member would sit on a PIN screen waiting for a mail nobody ever sent.
  defp advance_to_pin_screen(conn, email, notify, flow) do
    email = String.downcase(email)

    if user = user_by_email(email), do: notify.(user, email)

    {:ok, put_pin_cookie(reset_login_session(conn), email, flow)}
  end

  # The account owning `email` (case-insensitive), or nil. The one email->user
  # lookup, shared by the login/registration step-1 flow, the alternate-code
  # redemption and `get_user_by_handle_or_email/1`; it downcases once here so
  # callers need not.
  defp user_by_email(email) do
    email = String.downcase(email)

    User
    |> join(:inner, [u], e in assoc(u, :emails))
    |> where([u, e], e.value == ^email)
    |> Repo.one()
  end

  # Reset the session at the start of a login attempt **without dropping it**.
  # We renew (rotate the session id, clearing any previously logged-in user)
  # rather than drop, because the PIN-entry form rendered next carries a CSRF
  # token that is anchored in the session. `logout/1` drops the session, which
  # would discard that token, so the PIN POST would fail `protect_from_forgery`
  # with a 403 ("You are not allowed to view this page"). See issue #759.
  defp reset_login_session(conn) do
    conn
    |> Conn.configure_session(renew: true)
    |> Conn.delete_session(:user_id)
  end

  defp send_login_pin(user, email) do
    user
    |> gen_pin_for("login")
    |> Emailer.login_email(email, user)
    |> deliver_off_request_path(email)
  end

  defp send_registration_attempt_notice(user, email) do
    user
    |> Emailer.registration_attempt_email(email)
    |> deliver_off_request_path(email)
  end

  # Mail off the request path in production: a synchronous SMTP send would make
  # the step-1 response measurably slower for a known address than an unknown
  # one. That timing gap is itself an enumeration oracle, so the send is
  # detached. Tests deliver inline (`config :vutuv, :async_email, false`) so the
  # Swoosh test adapter's message reaches the calling process.
  defp deliver_off_request_path(mail, address) do
    Emailer.deliver_async(fn -> deliver_and_log(mail, address) end)
  end

  # Deliver an off-request-path email and never let a failure pass silently:
  # the user is shown "check your email", so a dropped mail must at least be
  # logged (any PIN is already persisted, so we do not roll back).
  defp deliver_and_log(mail, address) do
    case Emailer.deliver(mail) do
      {:ok, _} = ok ->
        ok

      {:error, reason} = error ->
        Logger.error("Failed to deliver email to #{address}: #{inspect(reason)}")
        error
    end
  end

  def logout(conn) do
    AccountEvents.record(conn.assigns[:current_user], "signed_out", conn: conn)

    # Revoke this device's server-side session row so it drops out of the
    # owner's signed-in-devices list (issue #794); revoke/1 also kills its live
    # sockets (the embedded shell, /messages, /notifications), so the client
    # reloads, re-mounts through the dropped session and renders the anonymous
    # chrome. Fall back to the raw live_socket_id for a legacy cookie that has
    # no session token yet.
    case Conn.get_session(conn, :session_token) do
      token when is_binary(token) ->
        case Vutuv.Sessions.active_session(token) do
          %Vutuv.Sessions.UserSession{} = session -> Vutuv.Sessions.revoke(session)
          nil -> disconnect_legacy(conn)
        end

      _ ->
        disconnect_legacy(conn)
    end

    conn
    |> Conn.configure_session(drop: true)
    |> Conn.delete_session(:user_id)
  end

  defp disconnect_legacy(conn) do
    if live_socket_id = Conn.get_session(conn, :live_socket_id) do
      Vutuv.Sessions.disconnect(live_socket_id)
    end
  end

  # A genuine first confirmation (email_confirmed? false -> true) is when a sign-up
  # becomes a real member, so the live counter ticks up here, not at
  # registration (issue #781). A legacy `nil`-activated account (already in the
  # count) or an already-activated returning login falls through the second
  # clause and is never re-counted; the cast is a no-op for an already-true row.
  defp activate_user(%User{email_confirmed?: false} = user) do
    # Stamped in the same write: it dates the "your username is @handle"
    # welcome note (Vutuv.Activity), the one thing a fresh member is told
    # in-app right after their PIN — vutuv generated that handle for them, so
    # nothing before this moment ever named it.
    activated =
      do_activate(user,
        welcome_notified_at: NaiveDateTime.truncate(NaiveDateTime.utc_now(), :second)
      )

    PeopleCounter.increment()

    # The sign-up form's Fediverse box is the second way a member can be opted
    # in, and unlike /settings/fediverse it cannot mint the actor keypair
    # itself: at sign-up the address is unconfirmed, so nothing may federate
    # yet, and a keypair per unconfirmed registration would be work done for
    # `delete_unconfirmed_registrations/1` to throw away. Confirmation is the
    # moment `Fediverse.federated?/1` turns true, so it is the moment the
    # signing key has to exist — the delivery worker deletes every activity of
    # a member it finds no key for (the first remote Follow they send, say)
    # without a word to anyone.
    if Vutuv.Fediverse.federated?(activated), do: Vutuv.Fediverse.ensure_actor(activated)

    activated
  end

  defp activate_user(user), do: do_activate(user)

  defp do_activate(user, extra \\ []) do
    user
    |> Ecto.Changeset.cast(%{email_confirmed?: true}, [:email_confirmed?])
    |> Ecto.Changeset.change(extra)
    |> Repo.update!()
  end

  # How long a login PIN stays valid (also used further down by check_pin/3).
  @pin_expire_time 1800

  @doc """
  How long a freshly minted login PIN stays valid, in minutes.

  The PIN screens say this out loud and count it down, so the number has to come
  from the same constant `pin_expired?/1` judges by rather than being retyped
  into a translation and left to drift.
  """
  def pin_validity_minutes, do: div(@pin_expire_time, 60)

  # Name of the signed cookie that carries the pending login identity (the typed
  # email) between the email-entry step and the PIN-entry step. Short-lived: it
  # is only valid while a PIN is, so it shares the PIN's expiry window — bumping
  # one without the other would break step 2 of the login flow mid-window.
  @pin_cookie "_vutuv_login_pin"
  @pin_cookie_max_age @pin_expire_time

  # Sign/verify against the endpoint rather than the conn so the token does not
  # depend on the conn having been through the endpoint plug (it has not yet, at
  # the email step). Both resolve to the same `secret_key_base`.
  @token_context VutuvWeb.Endpoint

  # The payload carries the flow beside the address, so a visitor who opens "/"
  # while a PIN is in flight gets the screen belonging to the flow they are in
  # rather than always the login one. It must be signed rather than derived at
  # read time: deciding it from "does this address have an unconfirmed account"
  # would answer that question to anyone who types someone else's address, which
  # is the enumeration oracle the whole flow is built to avoid. Both registration
  # branches (fresh address and already-taken address) pass :registration, so the
  # cookie stays byte-indistinguishable between them.
  #
  # It carries the PIN's **deadline** as the third element, because the screen
  # counts the PIN down and the deadline is the one fact a re-render must not
  # invent: computing it as "now + 30 minutes" at render time would restart the
  # countdown on every reload of "/", which is exactly the page a member comes
  # back to. It is a wall-clock stamp rather than a remaining duration so that
  # every later read shrinks. This is minted in the same request as the PIN
  # itself (`advance_to_pin_screen/4` mails it a line earlier), so the two
  # windows agree; and it is computed from our clock, never from the account, so
  # it stays identical for an address that has no account at all.
  defp put_pin_cookie(conn, email, flow) do
    expires_at = System.system_time(:second) + @pin_expire_time
    payload = Phoenix.Token.sign(@token_context, pin_cookie_salt(), {email, flow, expires_at})

    conn
    |> Conn.delete_resp_cookie(@pin_cookie, pin_cookie_opts())
    |> Conn.put_resp_cookie(@pin_cookie, payload, pin_cookie_opts())
  end

  # Cookie attributes for the login-identity cookie. `Secure` is gated on the
  # endpoint's public scheme exactly like the session cookie (only over https,
  # so a plain-HTTP intranet install and dev/test can still set and read it), and
  # `SameSite=Lax` is set on every scheme. `put_resp_cookie/4` already defaults
  # `http_only: true`, which we keep. The signed payload holds the pending login
  # identity, so an on-path attacker must never be able to lift it over http.
  defp pin_cookie_opts do
    [
      max_age: @pin_cookie_max_age,
      same_site: "Lax",
      secure: VutuvWeb.Endpoint.secure_cookies?()
    ]
  end

  @doc """
  Reads and verifies the signed login-identity cookie, returning the email it
  carries or `nil` when the cookie is absent, tampered with, or expired.
  """
  def read_pin_cookie(conn) do
    case pending_pin_identity(conn) do
      {email, _flow} -> email
      nil -> nil
    end
  end

  @doc """
  Everything the signed cookie says about the PIN in flight, as
  `%{email:, flow:, expires_at:}`, or `nil` when there is none.

  One verification for all three, and the only way to get them: a caller that
  needs the flow almost always needs the address too, and reading them through
  separate verifies would let it pair a flow from one read with an address from
  another — or, now, count down a deadline belonging to a different address.

  `flow` is `:registration` or `:login`; `expires_at` is a `DateTime` (UTC) or
  `nil`. Both fall back for a cookie minted before they were recorded — the
  shapes this must keep accepting for as long as one of those can still be in a
  browser (`@pin_cookie_max_age`, 30 minutes): `:login` for a missing flow, and
  a `nil` deadline, which the screens render as the plain "valid for 30 minutes"
  sentence with no countdown. Those legacy clauses cover a new release meeting
  an old cookie. They cannot cover the mirror case, an old release meeting a new
  cookie, where the old code binds the whole tuple as the address: that needs no
  shim during a normal blue/green switch, which moves traffic one way, but it is
  what a **rollback** would hit for anyone holding a pending PIN. Delete the
  clauses, and this paragraph, once no such cookie can exist.
  """
  def pending_pin(%{cookies: %{@pin_cookie => payload}}) do
    case Phoenix.Token.verify(@token_context, pin_cookie_salt(), payload,
           max_age: @pin_cookie_max_age
         ) do
      {:ok, {email, flow, expires_at}}
      when is_binary(email) and flow in [:login, :registration] and is_integer(expires_at) ->
        %{email: email, flow: flow, expires_at: DateTime.from_unix!(expires_at)}

      {:ok, {email, flow}} when is_binary(email) and flow in [:login, :registration] ->
        %{email: email, flow: flow, expires_at: nil}

      {:ok, email} when is_binary(email) ->
        %{email: email, flow: :login, expires_at: nil}

      _ ->
        nil
    end
  end

  def pending_pin(_conn), do: nil

  @doc """
  The pending identity as `{email, flow}`, or `nil` when there is none — the
  pair half of `pending_pin/1`, for the callers that do not care when the PIN
  runs out.
  """
  def pending_pin_identity(conn) do
    case pending_pin(conn) do
      %{email: email, flow: flow} -> {email, flow}
      nil -> nil
    end
  end

  @doc "Drops the login-identity cookie (after a successful login or lockout)."
  def delete_pin_cookie(conn) do
    Conn.delete_resp_cookie(conn, @pin_cookie, pin_cookie_opts())
  end

  defp pin_cookie_salt do
    secret_key_base()
  end

  # ── Login PINs ──
  # (@pin_expire_time is defined next to the PIN cookie above — they share
  # one validity window.)

  @max_attempts 3

  @doc """
  Mints (or refreshes) the single one-time PIN for a `(user, type)` pair and
  returns the **plaintext** PIN so it can be emailed. Only the peppered, salted
  hash is persisted. `payload` carries flow-specific data (e.g. the new address
  for an email change).
  """
  def gen_pin_for(user, type, payload \\ nil) do
    pin = gen_pin()
    salt = :crypto.strong_rand_bytes(16)

    # A single upsert: a select-then-insert would race with itself (two
    # concurrent first mints for the same (user, type) both see "no row" and
    # the loser's INSERT blows up on the unique index).
    %LoginPin{user_id: user.id}
    |> LoginPin.changeset(%{
      type: type,
      payload: payload,
      minted_at: NaiveDateTime.utc_now(:second),
      consumed_at: nil,
      pin_hash: hash_pin(pin, salt),
      pin_salt: salt,
      pin_login_attempts: 0
    })
    |> Repo.insert!(
      on_conflict:
        {:replace,
         [
           :payload,
           :minted_at,
           :consumed_at,
           :pin_hash,
           :pin_salt,
           :pin_login_attempts,
           :updated_at
         ]},
      conflict_target: [:user_id, :type]
    )

    pin
  end

  # A 6-digit PIN drawn from cryptographically strong randomness. `:rand` is a
  # non-cryptographic PRNG, so it must not be used here (issue #759 C.1).
  defp gen_pin do
    strong_uniform(1_000_000)
    |> Integer.to_string()
    |> String.pad_leading(6, "0")
  end

  # Uniform integer in `0..bound-1` from `:crypto.strong_rand_bytes`, rejection
  # sampled so the modulo reduction adds no bias.
  defp strong_uniform(bound) do
    span = 0x1_0000_0000
    limit = span - rem(span, bound)
    n = :crypto.strong_rand_bytes(4) |> :binary.decode_unsigned()

    if n < limit, do: rem(n, bound), else: strong_uniform(bound)
  end

  # A 6-digit PIN has only ~20 bits of entropy, so a fast hash (even salted) is
  # crackable offline against a leaked table in well under a second. The pepper
  # (a 256-bit server-side secret held outside the DB) puts that brute force out
  # of reach; the per-PIN salt kills precomputation and cross-row equality even
  # if the pepper also leaks. See issue #759 C.2.
  defp hash_pin(pin, salt) do
    :crypto.mac(:hmac, :sha256, pepper(), salt <> pin)
    |> Base.encode16(case: :lower)
  end

  # Dedicated pepper derived from `secret_key_base` with domain separation, so it
  # never equals the raw secret and lives outside the database.
  defp pepper do
    :crypto.hash(:sha256, "vutuv/login_pin/pepper/v1" <> secret_key_base())
  end

  defp secret_key_base do
    Application.fetch_env!(:vutuv, VutuvWeb.Endpoint)[:secret_key_base]
  end

  defp expire_pin(login_pin) do
    login_pin
    |> LoginPin.changeset(%{minted_at: nil})
    |> Repo.update!()
  end

  # A one-time PIN is spent the moment it verifies. We stamp *when* rather than
  # only nulling `minted_at` (which also marks a timeout or a lockout), so a
  # re-submission can be reported as "already used" instead of the misleading
  # "PIN expired" a member saw right after a successful login (issue #839).
  defp mark_consumed(login_pin) do
    login_pin
    |> LoginPin.changeset(%{consumed_at: NaiveDateTime.utc_now(:second)})
    |> Repo.update!()
  end

  defp consumed?(%{consumed_at: nil}), do: false
  defp consumed?(%{consumed_at: _}), do: true

  defp pin_expired?(%{minted_at: nil}), do: true

  defp pin_expired?(%{minted_at: date_time}) do
    NaiveDateTime.diff(NaiveDateTime.utc_now(), date_time, :second) > @pin_expire_time
  end

  # Prod runs at Logger level :error, so these surface only in dev/staging — but
  # they record *why* a PIN was turned away (never the PIN or the address) so a
  # future report like issue #839 is diagnosable without guessing.
  defp log_pin_rejected(%LoginPin{} = login_pin, reason) do
    Logger.info(
      "login_pin rejected: reason=#{reason} type=#{login_pin.type} user_id=#{login_pin.user_id}"
    )
  end

  # A registration mints the account and its first "login" PIN in the same
  # request, so their `inserted_at` land within seconds of each other. A plain
  # login by an existing (e.g. legacy) member also mints a "login" PIN, but
  # against an account created long before — so requiring the PIN to have been
  # created *alongside* the account is what tells an abandoned registration
  # apart from an established member who merely failed to log in. We must never
  # delete the latter. The window is generous against request latency yet still
  # astronomically smaller than the years-apart gap of any legacy account.
  @registration_pin_window_seconds 300

  @doc """
  Whether `user` is a sign-up that was started and never confirmed, as opposed
  to an established member.

  The same test `delete_unconfirmed_registrations/1` reaps by, asked about one
  account instead of a batch: unconfirmed, **and** carrying a "login" PIN minted
  alongside the account itself (`@registration_pin_window_seconds`). That second
  half is what tells an abandoned sign-up apart from a legacy member who merely
  never confirmed, and it is the reason this can be trusted to decide who gets a
  fresh PIN rather than a "somebody tried to register" notice.
  """
  def incomplete_registration?(%User{email_confirmed?: true}), do: false

  def incomplete_registration?(%User{id: id, inserted_at: created_at}) do
    window = @registration_pin_window_seconds

    Repo.exists?(
      from(p in LoginPin,
        where:
          p.user_id == ^id and p.type == "login" and
            p.inserted_at >= datetime_add(^created_at, ^(-window), "second") and
            p.inserted_at <= datetime_add(^created_at, ^window, "second")
      )
    )
  end

  @doc """
  Deletes `user` and everything that belongs to them — a clean, complete
  teardown, the single entry point both the confirmed account-deletion flow
  and the unconfirmed-registration sweep go through.

  Most rows are removed by the database `ON DELETE` cascade (or `SET NULL` for
  the records that deliberately outlive their author: sent messages and
  replies to a now-deleted post). The one thing the cascade cannot do is
  handled here: **on-disk files.** Post-image files and the avatar / cover
  trees live on disk, not in a table, so the cascade never touches them. Their
  tokens and paths are collected *before* the delete and removed *after* it
  commits, so a rolled-back delete never strands the account without its files.

  Returns `{:ok, user}`.
  """
  def delete_user(%User{} = user) do
    image_tokens =
      Repo.all(from(i in Vutuv.Posts.PostImage, where: i.user_id == ^user.id, select: i.token))

    # The user's clips (issue #1906): rows cascade, the renditions, stills and
    # originals on disk do not.
    video_tokens =
      Repo.all(from(v in Vutuv.Posts.PostVideo, where: v.user_id == ^user.id, select: v.token))

    # The user's files, on posts, in messages and still in the composer
    # (issue #2111): the rows and their preview-page rows cascade, the two
    # copies on disk and any takedown hold do not.
    attachment_files =
      Repo.all(
        from(a in Vutuv.Attachments.Attachment,
          where: a.user_id == ^user.id,
          select: {a.id, a.token}
        )
      )

    # The user's job-posting images (issue #932): the rows cascade with the
    # postings/account, but their on-disk files would be orphaned otherwise.
    job_image_tokens = Vutuv.Jobs.image_tokens_for_user(user.id)

    # The user's own press kit (issue #2083): the rows cascade on
    # `images.user_id`, the files do not. Only the ones they *own* — a press
    # picture they uploaded for a page belongs to the page and stays, which is
    # why `images.uploader_user_id` nilifies instead of cascading.
    press_kit_tokens = Vutuv.PressKit.tokens(user)

    # The user's link previews: the urls rows cascade with the account, but
    # their screenshot files (keyed by url id) would be orphaned otherwise.
    # Only the id is needed — Screenshot.delete/1 keys its dirs off it.
    url_ids =
      Repo.all(from(u in Vutuv.Profiles.Url, where: u.user_id == ^user.id, select: %{id: u.id}))

    # The user's post link-screenshots: the post_screenshots rows cascade with
    # the posts, but their stored files (keyed by the screenshot id) would be
    # orphaned. Only the id is needed — Screenshot.delete/1 keys its dirs off it.
    screenshot_ids =
      Repo.all(
        from(ps in Vutuv.Posts.PostScreenshot,
          join: p in Vutuv.Posts.Post,
          on: p.id == ps.post_id,
          where: p.user_id == ^user.id,
          select: %{id: ps.id}
        )
      )

    # The user's review covers (book/film review sidecars): the post_reviews
    # rows cascade with the posts, but their fetched cover files (keyed by the
    # review id) would be orphaned otherwise.
    review_ids =
      Repo.all(
        from(r in Vutuv.Posts.PostReview,
          join: p in Vutuv.Posts.Post,
          on: p.id == r.post_id,
          where: p.user_id == ^user.id,
          select: %{id: r.id}
        )
      )

    # Captured before the delete: once the account is gone so are its follow
    # edges, so the recipients of the "post gone" broadcasts can't be looked up
    # afterwards. See Vutuv.Posts.deletion_targets_for_user/1.
    post_targets = Vutuv.Posts.deletion_targets_for_user(user.id)

    # The qualification proof documents: the rows cascade with the account,
    # but their on-disk files (keyed by qualification id) would be orphaned.
    qualification_document_ids =
      Repo.all(
        from(q in Vutuv.Profiles.Qualification,
          where: q.user_id == ^user.id and not is_nil(q.document),
          select: q.id
        )
      )

    # The uploaded Arbeitszeugnisse, same reasoning — and with more at stake:
    # the file is a former employer's graded judgement of this person, so a
    # leftover on disk after they deleted their account is the worst kind of
    # orphan to leave behind.
    job_reference_document_ids =
      Repo.all(
        from(r in Vutuv.References.JobReference,
          where: r.user_id == ^user.id and not is_nil(r.document),
          select: r.id
        )
      )

    # The moderation cases cascade with the account; their on-disk evidence
    # screenshots would be orphaned otherwise.
    evidence_case_ids =
      Repo.all(
        from(c in Moderation.Case,
          where: c.owner_id == ^user.id and not is_nil(c.evidence_screenshot),
          select: c.id
        )
      )

    # The actor Delete broadcast (issue #985): a federating member's Fediverse
    # followers must be told their actor is gone, but the follower rows *are*
    # the delivery targets and the actor row holds the signing key, and both
    # cascade away the instant the delete commits. So capture the signed payload
    # now, while they still exist, and POST it after the account is gone (nil for
    # a member who never federated — nothing to send).
    actor_delete = Vutuv.Fediverse.prepare_actor_delete(user)

    # The per-post delivery records (issue #1102) carry no foreign key into
    # `posts` on purpose — a revocation has to outlive the post row — so the
    # cascade below cannot clear them and this deletion says so explicitly. The
    # copies themselves are covered by the actor `Delete`, which asks remote
    # servers to purge the actor *and* its posts.
    Vutuv.Fediverse.drop_post_deliveries(user)

    # Kill every device's live sockets before the cascade removes the session
    # rows (after which their per-session topics are unknowable), so open tabs
    # drop the logged-in chrome at once instead of on their next reload.
    Vutuv.Sessions.disconnect_user(user.id)

    # Every foreign key into `posts` cascades or nilifies, so the account's
    # posts (and everything hanging off them) go with this one delete. The
    # posts used to be cleared first, to keep a stale group denial's RESTRICT
    # FK from blocking the cascade; that column is gone (drop_audience_groups).
    {:ok, _} = Repo.delete(user)

    # The member half of the top bar's live people total counts confirmed
    # accounts, so a deletion takes one back out the moment it commits rather
    # than waiting for the counter's five-minute reconcile. Only
    # for an account that was ever counted, though: the abandoned-sign-up sweep
    # deletes unconfirmed registrations through this same function, and those
    # were never in the total.
    if counted_member?(user), do: PeopleCounter.decrement()

    Enum.each(image_tokens, &Vutuv.PostImageStore.delete/1)
    Enum.each(video_tokens, &Vutuv.PostVideoStore.delete/1)

    Enum.each(attachment_files, fn {id, token} ->
      Vutuv.AttachmentStore.delete(token)
      Vutuv.AttachmentStore.purge_hold(id)
    end)

    Enum.each(job_image_tokens, &Vutuv.JobPostingImageStore.delete/1)
    Enum.each(press_kit_tokens, &Vutuv.PressKitStore.delete/1)
    Enum.each(url_ids, &Vutuv.Screenshot.delete/1)
    Enum.each(screenshot_ids, &Vutuv.Screenshot.delete/1)
    Enum.each(review_ids, &Vutuv.ReviewCover.delete_files/1)
    Enum.each(qualification_document_ids, &Vutuv.QualificationDocument.delete/1)
    Enum.each(job_reference_document_ids, &Vutuv.JobReferenceDocument.delete/1)
    Moderation.EvidenceScreenshot.delete_for_cases(evidence_case_ids)
    Vutuv.Avatar.delete(user)
    Vutuv.Cover.delete(user)

    # Tell open feeds and action bars the posts are gone, and tick down the
    # reply counters on any surviving parents the account had replied to.
    Enum.each(
      post_targets.post_ids,
      &Vutuv.Posts.broadcast_post_deleted(&1, post_targets.follower_ids)
    )

    Enum.each(post_targets.reply_parent_ids, &Vutuv.Posts.broadcast_reply_count/1)

    # Best effort, after the account is gone (advisory by protocol): tell the
    # member's Fediverse followers their actor is deleted so remote servers
    # purge it and the copies of its posts. A failure here never blocks or
    # reverses the deletion.
    Vutuv.Fediverse.send_actor_delete(actor_delete)

    {:ok, user}
  end

  # Whether this account was in the live member total, mirroring the SQL gate
  # `count_users/0` counts by (`account_confirmed_row/1`): a legacy
  # `nil`-activated account counts as confirmed, and only an explicit `false` is
  # a sign-up that never confirmed its PIN.
  defp counted_member?(%User{email_confirmed?: false}), do: false
  defp counted_member?(%User{}), do: true

  @doc """
  Admin-initiated deletion of `user`. Snapshots the account's identifying
  details (name, @handle, id, every email address and phone number, post count,
  join date) **before** the cascade removes them, deletes the account and
  everything it owns through `delete_user/1` (which sends the member no email),
  then mails the operator a record of what was deleted and the exact deletion
  timestamp (`Vutuv.Notifications.Emailer.account_deleted_notice/1`).

  This is the entry point the admin "delete account" page uses. The member is
  never notified; only the operator is. Returns `{:ok, user}`.
  """
  def admin_delete_user(%User{} = user) do
    snapshot = deletion_snapshot(user)
    {:ok, user} = delete_user(user)

    snapshot
    |> Map.put(:deleted_at, DateTime.utc_now())
    |> Emailer.account_deleted_notice()
    |> Emailer.deliver()

    {:ok, user}
  end

  @doc """
  Reverses a moderation removal (the counterpart of
  `Vutuv.Moderation.remove_owner/4` and the report auto-freeze): clears
  `deactivated_at`, `frozen_at` and the internal `moderation_reason`, so a
  wrongly-removed member (e.g. a false spam call) becomes visible and can log in
  again. The strike ladder's `suspended_until` is deliberately left untouched —
  that is a separate consequence with its own expiry. Returns `{:ok, user}`.
  """
  def admin_restore_user(%User{} = user) do
    {_count, _} =
      Repo.update_all(
        from(u in User, where: u.id == ^user.id),
        set: [deactivated_at: nil, frozen_at: nil, moderation_reason: nil]
      )

    {:ok, Repo.get!(User, user.id)}
  end

  # The account details the operator email records, read while the account still
  # exists (the cascade in delete_user/1 removes these rows moments later).
  defp deletion_snapshot(%User{} = user) do
    %{
      id: user.id,
      name: Identity.display_name(user),
      username: user.username,
      emails: Repo.all(from(e in Email, where: e.user_id == ^user.id, select: e.value)),
      phone_numbers:
        Repo.all(
          from(p in Vutuv.Profiles.PhoneNumber, where: p.user_id == ^user.id, select: p.value)
        ),
      post_count:
        Repo.aggregate(from(p in Vutuv.Posts.Post, where: p.user_id == ^user.id), :count),
      joined_at: user.inserted_at
    }
  end

  # How long after sign-up an unconfirmed registration is swept.
  @unconfirmed_registration_max_age_minutes 60

  @doc """
  How much longer a half-finished sign-up survives after its PIN has run out, in
  minutes.

  What the expired-PIN screen promises before
  `Vutuv.Accounts.UnconfirmedRegistrationSweeper` reaps the account: derived
  from the two constants that actually decide it — the PIN's own window and the
  sweep threshold above — so the sentence cannot drift away from the job that
  does the deleting. It is a **floor**: the sweeper only wakes every 15 minutes,
  which is why the copy says "about" rather than naming a minute.
  """
  def unconfirmed_registration_grace_minutes do
    @unconfirmed_registration_max_age_minutes - pin_validity_minutes()
  end

  @doc """
  Deletes accounts that registered but never confirmed their PIN (so they are
  still `email_confirmed?: false`) once they are older than `max_age_minutes`.

  Only accounts whose first "login" PIN was minted alongside the account itself
  are touched, so this never reaps a legacy member who only ever failed a login
  (see `@registration_pin_window_seconds`), nor an unconfirmed account that
  never went through the new sign-up form (it would have no such PIN). Each row
  is re-checked as still unconfirmed at delete time and removed with the same
  cascading `Repo.delete!/1` the confirmed account-deletion flow uses. Returns
  the number of accounts deleted.
  """
  def delete_unconfirmed_registrations(
        max_age_minutes \\ @unconfirmed_registration_max_age_minutes
      ) do
    cutoff = NaiveDateTime.add(NaiveDateTime.utc_now(:second), -max_age_minutes * 60)
    window = @registration_pin_window_seconds

    from(u in User,
      join: p in LoginPin,
      on: p.user_id == u.id and p.type == "login",
      where:
        u.email_confirmed? == false and u.inserted_at < ^cutoff and
          p.inserted_at >= datetime_add(u.inserted_at, ^(-window), "second") and
          p.inserted_at <= datetime_add(u.inserted_at, ^window, "second")
    )
    |> Repo.all()
    |> Enum.count(&delete_if_still_unconfirmed/1)
  end

  # Re-load and guard before deleting: a login could have confirmed the account
  # between the sweep's read and now, so only delete while still unactivated.
  defp delete_if_still_unconfirmed(%User{id: id}) do
    case Repo.get(User, id) do
      %User{email_confirmed?: false} = user ->
        delete_user(user)
        true

      _ ->
        false
    end
  end

  # How long an unconfirmed account is left alone by the backlog cleanup. The
  # periodic sweep above already reaps a real abandoned registration within
  # ~75 minutes, so anything this young is either mid-registration or the
  # sweep's business, never the backlog's.
  @legacy_registration_grace_days 7

  # What a bare registration leaves behind, and the only rows a candidate may
  # therefore own. Everything else that references `users` counts as evidence
  # the account was actually *used* and stops the cleanup.
  #
  # It is written this way round on purpose. A list of activity tables to check
  # goes stale the moment somebody adds one, and that is not hypothetical: two
  # tables carrying a member's fediverse boosts and bookmarks landed on main
  # between this cleanup being written and being deployed, and a positive list
  # would have waved both through in silence. The set below is the small, closed
  # one — sign-up writes an account, its email, its handle, the tags typed into
  # the form and a login PIN — while the set of ways to use vutuv only grows.
  #
  # `search_terms` is on the list because it is not behaviour at all: the rows
  # are derived from the name typed into the sign-up form
  # (`SearchTerm.create_search_terms/1`, called from `user_changeset/4`) so that
  # others can find the member, roughly eighteen per account. Leaving it off is
  # what proved the design worth having — it stopped the cleanup on real data
  # before a single row was deleted, rather than letting a wrong assumption run.
  #
  # `follows.followee_id` is here because it is somebody *else's* action: a
  # member following this account says nothing about whether the account itself
  # was ever used.
  @registration_owned [
    {"emails", "user_id"},
    {"handles", "user_id"},
    {"user_tags", "user_id"},
    {"search_terms", "user_id"},
    {"login_pins", "user_id"},
    {"follows", "followee_id"}
  ]

  @doc """
  Deletes the backlog of accounts that registered but never confirmed, and were
  left behind by the periodic sweep.

  `delete_unconfirmed_registrations/1` only reaps an account whose first "login"
  PIN was minted alongside it, which is what tells an abandoned sign-up apart
  from a member who merely failed to log in. That guard cannot see the backlog:
  a PIN expires and is cleared, so an old abandoned registration has none left
  and the sweep passes over it forever. Hence a one-time cleanup with a
  different guard.

  **What is protected.** Only `email_confirmed? == false` matches. A confirmed
  account is out, and so is a legacy member whose flag predates it and is `NULL`
  — SQL three-valued logic gives `NULL = false` no match, which is the same
  reason `count_users/0` counts them as members. That count is taken before and
  after and must come out identical, or the whole thing raises and rolls back.

  **When it refuses.** Sign-up writes an account, an email, a handle, the tags
  typed into the form and a login PIN, and nothing else. So every *other* table
  referencing `users` — read from the live foreign keys, not from a list kept
  here — is checked, and one row on a candidate means the premise is wrong and
  the cleanup stops rather than guessing (see `@registration_owned`). An admin
  among the candidates stops it too. All of this runs before the first delete,
  so a refusal costs nothing.

  Accounts younger than `grace_days` are left to the periodic sweep. Each row is
  re-checked as still unconfirmed at delete time and removed through
  `delete_user/1`, so on-disk avatars go with it. Returns
  `{deleted_count, protected_member_count}`.
  """
  def delete_unconfirmed_legacy_registrations(grace_days \\ @legacy_registration_grace_days) do
    cutoff = NaiveDateTime.add(NaiveDateTime.utc_now(:second), -grace_days * 24 * 60 * 60)

    refuse_on_admin!(cutoff)
    Enum.each(activity_references(), &refuse_on_activity!(&1, cutoff))

    protected_before = count_users()

    deleted =
      from(u in User,
        where: u.email_confirmed? == false and u.inserted_at < ^cutoff,
        select: u.id
      )
      |> Repo.all()
      |> Enum.count(&delete_candidate_if_still_unconfirmed/1)

    protected_after = count_users()

    if protected_after != protected_before do
      raise """
      The protected member count changed from #{protected_before} to \
      #{protected_after} during the cleanup, so it touched an account it must \
      not have. Nothing is committed: this runs inside the migration's \
      transaction and the raise rolls it back.\
      """
    end

    {deleted, protected_after}
  end

  defp refuse_on_admin!(cutoff) do
    count =
      Repo.aggregate(
        from(u in User,
          where: u.email_confirmed? == false and u.inserted_at < ^cutoff and u.admin? == true
        ),
        :count
      )

    if count > 0 do
      raise "#{count} of the unconfirmed accounts is an admin — refusing to run."
    end
  end

  # Every foreign key into `users` except the ones a registration itself writes.
  # Read from the catalog so a table added after this was written is checked
  # without anyone remembering to add it here.
  defp activity_references do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT c.conrelid::regclass::text, a.attname
        FROM pg_constraint c
        JOIN unnest(c.conkey) AS k(attnum) ON true
        JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = k.attnum
        WHERE c.contype = 'f' AND c.confrelid = 'users'::regclass
        """,
        []
      )

    rows
    |> Enum.map(fn [table, column] -> {table, column} end)
    |> Enum.reject(&(&1 in @registration_owned))
    |> Enum.uniq()
  end

  # Table and column names come from the catalog, never from user input.
  # `$1::timestamp` because Postgrex needs the parameter typed for a
  # NaiveDateTime.
  defp refuse_on_activity!({table, column}, cutoff) do
    %{rows: [[count]]} =
      Repo.query!(
        """
        SELECT count(*) FROM #{table} c
        JOIN users u ON u.id = c.#{column}
        WHERE u."email_confirmed?" = false AND u.inserted_at < $1::timestamp
        """,
        [cutoff]
      )

    if count > 0 do
      raise """
      #{count} #{table} row(s) belong to accounts this cleanup would delete. A \
      registration that was never confirmed cannot have written them, so the \
      assumption behind the cleanup does not hold for this data. Nothing has \
      been deleted; work out what those accounts are before running it again.\
      """
    end
  end

  # The same re-check the periodic sweep makes, from an id: a member could have
  # confirmed between the read above and now, and must then be left alone.
  defp delete_candidate_if_still_unconfirmed(id) do
    case Repo.get(User, id) do
      %User{email_confirmed?: false} = user ->
        delete_user(user)
        true

      _ ->
        false
    end
  end

  @doc """
  Verifies a one-time PIN.

  Two ways in: pass a `%User{}` for the authenticated email-change and
  account-deletion flows (identity comes from the session), or pass the typed
  email for `"login"` (identity is carried by the signed cookie).

  Returns `{:ok, user}` for login/delete, `{:ok, payload, user}` for the
  email-change flow (where `payload` is the new address), `{:error, message}` on a
  wrong PIN, `{:expired, message}` once the PIN has timed out, or `:lockout`
  after too many wrong attempts.
  """
  def check_pin(%User{} = user, pin, type) do
    user
    |> login_pin(type)
    |> verify_pin(pin)
  end

  def check_pin(email, pin, "login") when is_binary(email) do
    result =
      Repo.one(
        from(m in LoginPin,
          join: u in assoc(m, :user),
          join: e in assoc(u, :emails),
          where: e.value == ^email and m.type == ^"login"
        )
      )
      |> verify_pin(pin)

    # The PIN arrived by mail and was typed back: delivery to this address
    # provably works, so a bounce-set undeliverable mark is stale. If the
    # account was frozen as unreachable, a working address thaws it.
    with {:ok, user} <- result do
      Bounces.clear(email)
      if user.unreachable_at, do: Deliverability.reassess_user(user)
    end

    result
  end

  # The single outstanding `(user, type)` PIN row, or nil. Shared by check_pin/3
  # (verification) and consume_outstanding_login_pin/1 (alternate-code login),
  # which used to inline the same lookup with the type hardcoded.
  defp login_pin(%User{id: user_id}, type) do
    Repo.one(from(m in LoginPin, where: m.user_id == ^user_id and m.type == ^type))
  end

  @doc """
  Step 2 of the login, the code the visitor typed into the PIN field: first
  checked as the emailed PIN, then (issue #912) as one of the member's
  alternative login codes — a code from their authenticator app or an unused
  code from their one-time code list (`Vutuv.LoginCodes`).

  Alternate codes only ever *add* a success path: on any alternate failure
  this returns exactly what the PIN check returned, so the error messages,
  the attempt counters, the lockout and the enumeration-safety of the PIN
  flow are unchanged (an unknown address still reads as a plain wrong PIN).
  A valid alternate code even after the emailed PIN expired or locked out is
  deliberate, so nobody can lock a member out by typing wrong PINs. A list code
  (~39 bits) is no lucky guess; an authenticator code has six digits like the
  PIN, so `Vutuv.LoginCodes` gives wrong ones a daily budget per account.

  Success is `{:ok, user, factor}`, naming which of the three proved it
  (`"pin"` / `"authenticator"` / `"list_code"`) so the sign-in lands in the
  account-activity log with the factor that confirmed it (issue #1087).
  """
  def check_login_code(email, code) when is_binary(email) do
    case check_pin(email, code, "login") do
      {:ok, user} -> {:ok, user, "pin"}
      fallback -> redeem_alternate_code(email, code, fallback)
    end
  end

  @doc """
  The logged-in twin of `check_login_code/2`: the code a member typed to
  re-confirm a sensitive change they are already signed in for (the username
  rename, issue #1086). Identity comes from the session, so it takes the
  `%User{}` and the PIN `type` rather than an email address.

  Checked first as the emailed PIN for that `(user, type)` pair, then — for
  members who set one up — as an authenticator-app or one-time-list code, so
  one field accepts whatever the member has, exactly like the login PIN field.
  Members who use an alternate code need no PIN mailed at all.

  Returns `{:ok, user, factor}` — naming which of the three proved it, so the
  change lands in the account-activity log with its confirming factor (issue
  #1087) — or the PIN check's own `{:error, message}` /
  `{:already_used, message}` / `{:expired, message}` / `:lockout`. An alternate
  code only ever *adds* a success path: every failure reads exactly as the PIN
  failure did, so the attempt counters and the lockout are unchanged. It
  deliberately drops the PIN's `payload` — the pending change is carried by the
  caller (the session), not by whichever factor proved identity, so all three
  factors converge on one commit path.
  """
  def check_confirmation_code(%User{} = user, code, type) when is_binary(code) do
    case check_pin(user, code, type) do
      {:ok, user} -> {:ok, user, "pin"}
      {:ok, _payload, user} -> {:ok, user, "pin"}
      fallback -> redeem_alternate_confirmation(user, code, type, fallback)
    end
  end

  defp redeem_alternate_confirmation(user, code, type, fallback) do
    case LoginCodes.redeem_login_code(user, code) do
      {:ok, factor} ->
        # The alternate code proved identity, so an emailed PIN for the same
        # change still sitting in the member's inbox must not stay live.
        consume_outstanding_pin(user, type)
        {:ok, user, to_string(factor)}

      :error ->
        fallback
    end
  end

  defp redeem_alternate_code(email, code, fallback) do
    with %User{} = user <- user_by_email(email),
         {:ok, factor} <- LoginCodes.redeem_login_code(user, code) do
      # An alternate-code login ends the outstanding emailed PIN: the member
      # is in, so the PIN still sitting in their inbox must not stay live.
      # (No Bounces.clear/1 here — unlike a typed-back PIN, an alternate code
      # proves nothing about email deliverability.)
      consume_outstanding_login_pin(user)
      {:ok, user, to_string(factor)}
    else
      _ -> fallback
    end
  end

  defp consume_outstanding_login_pin(user), do: consume_outstanding_pin(user, "login")

  defp consume_outstanding_pin(user, type) do
    case login_pin(user, type) do
      %LoginPin{consumed_at: nil} = pin -> mark_consumed(pin)
      _ -> :ok
    end
  end

  @doc """
  Records a failed login-PIN attempt for `email` and reports whether that
  identity is now locked out (`:ok` while under the limit, `:locked` once
  the same `@max_attempts` threshold the per-PIN DB counter uses is hit).

  This exists so an address **without** an account locks out after the same
  number of wrong PINs as a real one. The per-PIN `pin_login_attempts`
  lockout only exists for a real account's `LoginPin` row, so on its own it
  would tell an attacker which addresses are registered (a known address
  eventually answers "too many attempts", an unknown one never does). The
  counter is server-side (an ETS window keyed by the signed-cookie email,
  not a replayable cookie or a per-account row) and shares the PIN's
  lifetime as its window, so it cannot be evaded by dropping a cookie and
  mirrors the DB lockout's reset cadence.
  """
  def record_login_pin_failure(email) when is_binary(email) do
    key = {:login_pin_lockout, String.downcase(email)}

    # `hit/3` reports `:rate_limited` once the count exceeds the limit, so a
    # limit of `@max_attempts - 1` locks on exactly the @max_attempts-th
    # failure — the same attempt the DB counter locks on.
    case Vutuv.RateLimiter.hit(key, @max_attempts - 1, @pin_expire_time * 1000) do
      :ok -> :ok
      {:error, :rate_limited} -> :locked
    end
  end

  # No PIN row for this identity. For the login flow this is also what an
  # unknown email reaches after step 1's identical PIN screen, so it must
  # read exactly like a wrong PIN — never "no such account".
  defp verify_pin(nil, _pin) do
    {:error, gettext("Incorrect PIN")}
  end

  defp verify_pin(%LoginPin{} = login_pin, pin) do
    cond do
      # Checked before expiry and before re-validating: a PIN that was already
      # used successfully must never be replayed, and a duplicate submission of
      # it (a double-tap or back-navigation of the classic PIN form) reads as
      # "already used", not "expired" — the member had in fact just logged in
      # (issue #839).
      consumed?(login_pin) ->
        log_pin_rejected(login_pin, "already_used")
        {:already_used, gettext("This PIN has already been used.")}

      pin_expired?(login_pin) ->
        expire_pin(login_pin)
        log_pin_rejected(login_pin, "expired")
        {:expired, gettext("PIN expired")}

      valid_pin?(login_pin, pin) ->
        mark_consumed(login_pin)
        pin_response(login_pin)

      true ->
        record_failed_attempt(login_pin)
    end
  end

  # Constant-time comparison of the peppered hashes (issue #759 C.2). A plain
  # `==` would leak timing information about the stored hash.
  defp valid_pin?(%LoginPin{pin_hash: stored, pin_salt: salt}, pin)
       when is_binary(stored) and is_binary(salt) and is_binary(pin) do
    Plug.Crypto.secure_compare(stored, hash_pin(pin, salt))
  end

  defp valid_pin?(_login_pin, _pin), do: false

  # Records (increments) a failed PIN attempt and locks out at @max_attempts.
  defp record_failed_attempt(login_pin) do
    attempts = login_pin.pin_login_attempts + 1

    if attempts >= @max_attempts do
      expire_pin(login_pin)
      :lockout
    else
      login_pin
      |> LoginPin.changeset(%{pin_login_attempts: attempts})
      |> Repo.update!()

      {:error, gettext("Incorrect PIN")}
    end
  end

  defp pin_response(%LoginPin{payload: nil, user_id: user_id}) do
    {:ok, Repo.get(User, user_id)}
  end

  defp pin_response(%LoginPin{payload: payload, user_id: user_id}) do
    {:ok, payload, Repo.get(User, user_id)}
  end

  # ── User CRUD ──

  @doc """
  The authoritative "number of members" the landing-page counter reconciles
  against: confirmed members only. Never-confirmed registrations
  (`email_confirmed? == false`) are excluded so the advertised total matches every
  other "real member" gate (followers, tags, endorsements); a legacy
  `nil`-activated account still counts (issue #781).
  """
  def count_users do
    Repo.aggregate(
      from(u in User, where: account_confirmed_row(u)),
      :count
    )
  end

  @doc """
  How many entries the member has in each profile-content section, for the
  settings hub's per-row counts ("Work experience · 7"). One `union_all` round
  trip instead of eight aggregates, in the house style of the profile's totals.
  Returns a map keyed by section:

      %{work_experiences: 7, educations: 0, urls: 3, social_media_accounts: 5,
        emails: 2, phone_numbers: 1, addresses: 1, tags: 9}
  """
  def profile_section_counts(%User{id: user_id}) do
    sections = [
      {Vutuv.Profiles.WorkExperience, "work_experiences"},
      {Vutuv.Profiles.Education, "educations"},
      {Vutuv.Profiles.Qualification, "qualifications"},
      {Vutuv.Profiles.Language, "languages"},
      {Vutuv.Profiles.Publication, "publications"},
      {Vutuv.Profiles.Url, "urls"},
      {Vutuv.Profiles.SocialMediaAccount, "social_media_accounts"},
      {Vutuv.Profiles.Messenger, "messengers"},
      {Email, "emails"},
      {Vutuv.Profiles.PhoneNumber, "phone_numbers"},
      {Vutuv.Profiles.Address, "addresses"},
      {Vutuv.Tags.UserTag, "tags"}
    ]

    query =
      sections
      |> Enum.map(fn {schema, section} -> section_count(schema, section, user_id) end)
      |> Enum.reduce(fn q, acc -> union_all(acc, ^q) end)

    query
    |> Repo.all()
    |> Map.new(fn %{section: section, n: n} -> {String.to_existing_atom(section), n} end)
  end

  defp section_count(schema, section, user_id) do
    from(row in schema,
      where: row.user_id == ^user_id,
      select: %{section: type(^section, :string), n: count(row.id)}
    )
  end

  @doc """
  The user behind a current profile slug, or nil. Only resolves the *active*
  slug (links rendered now), not retired ones — those stay a controller-plug
  concern (`VutuvWeb.Plug.ResolveSlug`).
  """
  def get_user_by_username(slug) when is_binary(slug) do
    Repo.get_by(User, username: slug)
  end

  @doc """
  Grants admin rights to the member behind a username or email address.

  `admin?` is deliberately never castable through any form or the API, so this
  is the one code path that sets it — called from the command line when an
  installation mints its (first) admin: `mix vutuv.admin.promote <handle>` in
  development, `bin/vutuv eval 'Vutuv.Release.promote_admin("<handle>")'` on a
  production release. Idempotent.
  """
  def promote_admin(identifier) when is_binary(identifier) do
    case get_user_by_handle_or_email(identifier) do
      nil -> {:error, :not_found}
      user -> user |> Ecto.Changeset.change(admin?: true) |> Repo.update()
    end
  end

  @doc """
  Resolves a member from a free-typed identifier — a username (with or without a
  leading `@`) or one of their email addresses — or `nil` when nothing matches.
  The one lookup admins type a member into: `promote_admin/1` and the
  honor tag roster (`VutuvWeb.Admin.TagMemberController`) share it, so
  "give @handle the tag" and "make handle an admin" accept the same input.
  """
  def get_user_by_handle_or_email(identifier) when is_binary(identifier) do
    identifier = Handles.normalize(identifier)

    get_user_by_username(identifier) || user_by_email(identifier)
  end

  @doc """
  Resolves many usernames to their members in **one** query, keyed by the
  lowercased username. Powers the `@handle` mention links the Markdown renderer
  writes (`VutuvWeb.Markdown`), so a post or message with several mentions costs
  a single lookup. Only currently-active usernames resolve (like
  `get_user_by_username/1`); unknown handles are simply absent from the map.

  The selected struct carries only the fields a mention needs — the username
  (for the `/:slug` href) and the name parts (for the hover tooltip).
  """
  def get_users_by_usernames(usernames) when is_list(usernames) do
    normalized = usernames |> Enum.map(&String.downcase/1) |> Enum.uniq()

    case normalized do
      [] ->
        %{}

      names ->
        from(u in User,
          where: u.username in ^names,
          select:
            struct(u, [:username, :first_name, :last_name, :honorific_prefix, :honorific_suffix])
        )
        |> Repo.all()
        |> Map.new(&{&1.username, &1})
    end
  end

  @doc """
  One-off backfill that brings every legacy handle into line with the
  Twitter-style rule (`User.username_changeset/2`: `^[a-z0-9_]+$`, max 15
  chars) - chiefly the dotted and over-length imports from the old vutuv.

  For each member whose current `username` fails the charset rule, it
  regenerates a valid handle from the member's name (so `Oliver Gassner` ->
  `oliver_gassner`) and preserves the retired handle in `users.legacy_username`,
  so the old handle is never lost and the old profile URL 301s to the new one
  (`VutuvWeb.Plug.UserResolveSlug`). Returns the number of members renamed.

  **Uniqueness is guaranteed in code, not left to the DB constraint.** Every
  handle already in use (the untouched valid accounts) plus every handle minted
  during this run are held in one set; the plain name-handle is used only when
  it is free, otherwise a 6-char stem plus a random number is re-rolled until it
  lands on a free handle. So two members with the same name (or whose names
  normalize the same) can never collide on the same new handle - the run never
  trips the `users.username` unique index and so never aborts mid-migration.

  Idempotent: a regenerated handle is itself charset-valid, so a second run
  finds nothing left to rename. Referenced by the `NormalizeLegacyUsernames`
  data migration; this is a system correction, not a member action, so it
  deliberately bypasses the username-change quota ledger. (A member whose name
  is a single letter regenerates to a short handle: charset-valid and
  resolvable, possibly shy of the `Vutuv.Handles.min_length/0` editor minimum,
  exactly as registration would mint it today.)
  """
  def normalize_legacy_usernames do
    reserved = MapSet.new(ReservedSlugs.list())

    # Handles we must not collide with: every already-valid handle. The invalid
    # ones are being replaced, and a freshly minted handle (no dots, <=15 chars)
    # can never equal one of them anyway, so they do not constrain us.
    taken =
      from(u in User, where: fragment("? ~ '^[a-z0-9_]+$'", u.username), select: u.username)
      |> Repo.all()
      |> MapSet.new()

    invalid =
      from(u in User,
        where: fragment("? !~ '^[a-z0-9_]+$'", u.username),
        select: %{id: u.id, old: u.username, first: u.first_name, last: u.last_name}
      )
      |> Repo.all()

    {_taken, renamed} =
      Enum.reduce(invalid, {taken, 0}, fn row, {taken, renamed} ->
        new_username = unique_legacy_handle("#{row.first} #{row.last}", taken, reserved)

        {1, _} =
          Repo.update_all(from(u in User, where: u.id == ^row.id),
            set: [username: new_username, legacy_username: row.old]
          )

        {MapSet.put(taken, new_username), renamed + 1}
      end)

    renamed
  end

  # A handle guaranteed free against `taken` and never a reserved word: the
  # name's plain handle when that is free, otherwise a stem plus a random number
  # re-rolled until it lands on a free handle.
  defp unique_legacy_handle(name, taken, reserved) do
    base = Vutuv.SlugHelpers.handleize(name)

    if base != "" and not MapSet.member?(taken, base) and not MapSet.member?(reserved, base) do
      base
    else
      stem = base |> String.slice(0, 6) |> String.trim("_")

      Stream.repeatedly(fn -> random_handle(stem) end)
      |> Enum.find(fn handle ->
        not MapSet.member?(taken, handle) and not MapSet.member?(reserved, handle)
      end)
    end
  end

  # `stem_<random>`, trimmed so an empty stem yields just the number, and within
  # the 15-char limit (stem <= 6, "_", up to 8 random digits). Crypto-strong so
  # the draws do not depend on a process seed.
  defp random_handle(stem) do
    number = :crypto.strong_rand_bytes(4) |> :binary.decode_unsigned() |> rem(100_000_000)
    String.trim_leading("#{stem}_#{number}", "_")
  end

  # The plain profile fields a member may edit about themselves. The API's
  # PATCH /me writes through this list; the username (quota'd,
  # Twitter-validated), email addresses (PIN-verified identities) and
  # account flags (email_confirmed?, notification_emails?) are deliberately not
  # on it.
  @profile_fields ~w(headline first_name last_name middle_name nickname
                     honorific_prefix honorific_suffix name_pronunciation
                     gender birthdate locale noindex? noai?)

  @doc """
  Updates only the plain profile fields (see `@profile_fields`) — the
  contract behind `PATCH /api/2.0/me`. Anything else in `attrs` is ignored,
  so callers can pass request params through untouched.
  """
  def update_profile(%User{} = user, attrs) do
    update_user(user, Map.take(attrs, @profile_fields))
  end

  def update_user(%User{} = user, attrs) do
    changeset =
      user
      |> Repo.preload(:search_terms)
      |> User.changeset(attrs)
      |> maybe_rebuild_search_terms()

    with {:ok, user} <- Repo.update(changeset) do
      {:ok, store_pending_images(user, attrs)}
    end
  end

  @doc """
  Pins `work_experience` as the member's profile job title (issue #833): the
  title/organization the profile header, listing rows, meta description,
  JSON-LD and every agent format lead with, instead of the automatic
  `VutuvWeb.UserHelpers.current_job/1` heuristic.

  `work_experience` must belong to `user` (the caller resolves it owner-scoped);
  a foreign one is rejected rather than pinned. `profile_work_experience_id` is
  set programmatically here, never cast from the profile form.
  """
  def pin_profile_work_experience(%User{id: user_id} = user, %WorkExperience{
        id: we_id,
        user_id: user_id
      }) do
    user
    # The profile headline is EITHER a pinned work experience OR a pinned
    # education (issue #882), never both, so pinning a job clears any pinned
    # education in the same write.
    |> Ecto.Changeset.change(profile_work_experience_id: we_id, profile_education_id: nil)
    # Guards against a race where the experience is deleted between the owner
    # resolution and this write: the FK constraint fails cleanly instead of
    # persisting a dangling pointer.
    |> Ecto.Changeset.foreign_key_constraint(:profile_work_experience_id)
    |> Repo.update()
  end

  def pin_profile_work_experience(%User{}, %WorkExperience{}), do: {:error, :not_owner}

  @doc """
  Clears the member's pinned profile job title, so it falls back to the
  automatic `VutuvWeb.UserHelpers.current_job/1` heuristic again (issue #833).
  """
  def unpin_profile_work_experience(%User{} = user) do
    user
    |> Ecto.Changeset.change(profile_work_experience_id: nil)
    |> Repo.update()
  end

  @doc """
  Pins `education` as the member's profile headline (issue #882): the
  "Degree, School" line the profile header, its title, meta description and
  every agent format lead with, instead of a job title — for a student or
  someone unemployed who would rather feature a degree or school.

  The headline is EITHER a pinned work experience OR a pinned education, never
  both, so this clears any pinned work experience in the same write.
  `education` must belong to `user` (the caller resolves it owner-scoped); a
  foreign one is rejected rather than pinned. `profile_education_id` is set
  programmatically here, never cast from a form.
  """
  def pin_profile_education(%User{id: user_id} = user, %Education{
        id: edu_id,
        user_id: user_id
      }) do
    user
    |> Ecto.Changeset.change(profile_education_id: edu_id, profile_work_experience_id: nil)
    # Same race guard as the job pin: if the education is deleted between the
    # owner resolution and this write, the FK constraint fails cleanly.
    |> Ecto.Changeset.foreign_key_constraint(:profile_education_id)
    |> Repo.update()
  end

  def pin_profile_education(%User{}, %Education{}), do: {:error, :not_owner}

  @doc """
  Clears the member's pinned profile education, so the headline falls back to
  the automatic job resolution again (issue #882).
  """
  def unpin_profile_education(%User{} = user) do
    user
    |> Ecto.Changeset.change(profile_education_id: nil)
    |> Repo.update()
  end

  @doc """
  Permanently hides the owner's profile-completion checklist (its × control on
  the profile). The checklist already auto-hides an hour after sign-up; this
  lets a member dismiss it sooner and for good. Set programmatically, so the
  flag stays out of every user-facing changeset.
  """
  def dismiss_onboarding(%User{} = user) do
    user
    |> Ecto.Changeset.change(onboarding_dismissed?: true)
    |> Repo.update()
  end

  @doc """
  Whether `user` still has the one-time welcome questions ahead of them. The
  single gate: the login that opens them, the plug that renders the modal and
  the `/system/welcome` controller all ask this, so a member meets them exactly
  once — and closing the modal is what answers them.
  """
  def needs_welcome?(%User{welcome_completed_at: nil}), do: true
  def needs_welcome?(%User{}), do: false

  @doc """
  Saves the **location** step of the welcome window (`Vutuv.Welcome`).

  The coarse location (`description` = the Private/Work label, `zip_code`,
  `city`, `country`), cast by the lax `Address.welcome_changeset/2`. A group
  with no location at all (`Address.location_given?/1` false) inserts nothing
  rather than failing: leaving it empty is a legitimate answer, not an error.
  What is filled in becomes an ordinary profile address.

  Saved **on its own**, the moment the member presses Weiter: the window only
  goes forward, so what has been typed is kept whatever becomes of the rest of
  it — a closed laptop after step one leaves the address behind, not nothing.
  """
  def save_welcome_location(%User{} = user, params) do
    changeset =
      user
      # New entries append to the owner's chosen order, like every other
      # address (position is set on the struct, never cast).
      |> Ecto.build_assoc(:addresses, position: Ordering.next_position(Address, user.id))
      |> Address.welcome_changeset(params || %{})

    if Address.location_given?(changeset) do
      with {:ok, _address} <- Repo.insert(changeset), do: {:ok, user}
    else
      {:ok, user}
    end
  end

  @doc """
  Saves the **job-search** step of the welcome window.

  `employment_status`, `desired_salary_min` + currency/period and
  `desired_workplace_types`, cast by the ordinary `User.changeset/2`, so the
  window can never store a value the profile's Basics form would reject.
  """
  def save_welcome_job(%User{} = user, params) do
    user
    |> User.changeset(params || %{})
    |> Repo.update()
  end

  @doc """
  Closes the welcome window for good by stamping `users.welcome_completed_at`.

  Every way out ends here — the last step's Fertig, "Skip for now", the ✕, Esc
  and a click on the backdrop — so the questions are asked exactly once
  whatever the member did with them, and whatever the earlier steps already
  saved stays saved.
  """
  def complete_welcome(%User{} = user) do
    user
    |> Ecto.Changeset.change(
      welcome_completed_at: NaiveDateTime.truncate(NaiveDateTime.utc_now(), :second)
    )
    |> Repo.update()
  end

  # ── Viewer-exclusion list (issue #938) ──

  # The largest exclusion list a member may keep. Big enough for a real "hide
  # from my organization" list (a boss, a handful of colleagues, one or two
  # domains), small enough to bound the gate query and stop abuse.
  @viewer_exclusion_cap 200

  @doc "The per-member exclusion-list cap (issue #938)."
  def viewer_exclusion_cap, do: @viewer_exclusion_cap

  @doc """
  A member's viewer-exclusion list (issue #938), newest first, with each
  excluded member preloaded. Both member and domain rows come back together —
  it is one list the member manages.
  """
  def list_viewer_exclusions(%User{id: owner_id}) do
    Repo.all(
      from(x in ViewerExclusion,
        where: x.user_id == ^owner_id,
        order_by: [desc: x.id],
        preload: [:excluded_user]
      )
    )
  end

  @doc "The number of entries on a member's exclusion list."
  def viewer_exclusion_count(%User{id: owner_id}) do
    Repo.aggregate(from(x in ViewerExclusion, where: x.user_id == ^owner_id), :count, :id)
  end

  @doc """
  Adds a member to `owner`'s exclusion list by their handle (`@name` or `name`).
  Returns `{:ok, exclusion}` or `{:error, reason}` where `reason` is one of
  `:not_found` (no such handle), `:self` (their own handle), `:duplicate`
  (already listed) or `:full` (cap reached) — the editor maps each to one
  clear line.
  """
  def add_excluded_member(%User{} = owner, handle) when is_binary(handle) do
    # Usernames are stored lowercase, so normalize the typed @handle the same
    # way BlockController / get_user_by_handle_or_email do — otherwise "@JohnDoe"
    # would fail to resolve here while resolving everywhere else.
    slug = Handles.normalize(handle)

    cond do
      viewer_exclusion_count(owner) >= @viewer_exclusion_cap ->
        {:error, :full}

      slug == "" ->
        {:error, :not_found}

      true ->
        add_found_member(owner, get_user_by_username(slug))
    end
  end

  defp add_found_member(_owner, nil), do: {:error, :not_found}
  defp add_found_member(%User{id: id}, %User{id: id}), do: {:error, :self}

  defp add_found_member(owner, %User{} = excluded) do
    owner
    |> ViewerExclusion.member_changeset(excluded)
    |> Repo.insert()
    |> case do
      {:ok, _} = ok -> ok
      # Self is caught above, so the only remaining insert failure is the
      # partial unique index: this member is already on the list.
      {:error, _changeset} -> {:error, :duplicate}
    end
  end

  @doc """
  Adds an email domain to `owner`'s exclusion list. Returns `{:ok, exclusion}`
  or `{:error, changeset}` (invalid shape, duplicate, or a full list as a base
  error) so the editor renders the field error inline. The domain is
  normalized and validated in `ViewerExclusion.domain_changeset/2`.
  """
  def add_excluded_domain(%User{} = owner, params) do
    changeset = ViewerExclusion.domain_changeset(owner, params)

    if viewer_exclusion_count(owner) >= @viewer_exclusion_cap do
      {:error,
       changeset
       |> Ecto.Changeset.add_error(:domain, "your exclusion list is full (max %{count})",
         count: @viewer_exclusion_cap
       )
       |> Map.put(:action, :insert)}
    else
      Repo.insert(changeset)
    end
  end

  @doc """
  Removes one entry from `owner`'s exclusion list (scoped to the owner, so a
  member can only ever delete their own rows). Returns `:ok` whether or not the
  row was there, so a double-submit is harmless.
  """
  def remove_viewer_exclusion(%User{id: owner_id}, exclusion_id) do
    {_count, _} =
      Repo.delete_all(
        from(x in ViewerExclusion, where: x.id == ^exclusion_id and x.user_id == ^owner_id)
      )

    :ok
  end

  @doc """
  Whether `owner` excludes `viewer` from their visibility-gated info (issue
  #938) — the general per-subject predicate the visibility gate consults as its
  LAST step (subtracting never adds). True when `viewer` is:

    * the excluded member on `owner`'s list, or
    * a signed-in viewer whose confirmed email is at an excluded domain **or any
      subdomain of it** (`example.com` also matches `eu.example.com`), or
    * **blocked by `owner`** via `Social.block_user` — a full block implies this
      lighter exclusion too, so the owner never maintains two lists.

  Named generally (like the table, schema and CRUD) so a future
  visibility-gated field can consult the same list without a rename; today only
  `job_search_visibility/2` does.

  A `nil` viewer (the anonymous public / crawler / agent-format view) is never
  excluded, so the crawlable formats stay whatever the base visibility says;
  the owner is never excluded from their own view.
  """
  def viewer_excluded?(_owner, nil), do: false
  def viewer_excluded?(%User{id: same}, %User{id: same}), do: false

  def viewer_excluded?(%User{id: owner_id}, %User{id: viewer_id}) do
    blocked_by_owner?(owner_id, viewer_id) or on_exclusion_list?(owner_id, viewer_id)
  end

  @doc """
  `viewer_excluded?/2` for a whole result list: the ids among `owner_ids` whose
  job-search status `viewer` may not see, as a `MapSet`. Two queries however
  long the list, where asking per owner costs one or two each.
  """
  def excluded_owner_ids(_owner_ids, nil), do: MapSet.new()
  def excluded_owner_ids([], _viewer), do: MapSet.new()

  def excluded_owner_ids(owner_ids, %User{id: viewer_id}) do
    blocked =
      Repo.all(
        from(b in Block,
          where: b.blocker_id in ^owner_ids and b.blocked_id == ^viewer_id,
          select: b.blocker_id
        )
      )

    listed =
      viewer_id
      |> exclusion_rows(dynamic([x], x.user_id in ^owner_ids))
      |> select([x], x.user_id)
      |> Repo.all()

    MapSet.new(blocked ++ listed) |> MapSet.delete(viewer_id)
  end

  # A full block (Social.block_user) implies job-search exclusion. One indexed
  # exists? on the (blocker_id, blocked_id) unique index; checked first so a
  # blocked viewer short-circuits the exclusion-list query below.
  defp blocked_by_owner?(owner_id, viewer_id) do
    Repo.exists?(
      from(b in Block, where: b.blocker_id == ^owner_id and b.blocked_id == ^viewer_id)
    )
  end

  # The member OR domain(+subdomain) rows on the owner's list. A signed-in
  # member's emails are all confirmed (later ones are PIN-verified before
  # insert; the registration address by the first login they must have made to
  # be signed in), so every email row's host counts as a confirmed domain. The
  # host-suffix match uses a leading "." (`host LIKE '%.' || domain`) so a
  # listed `example.com` matches `eu.example.com` but never `notexample.com`;
  # validated domains carry no LIKE wildcards, so no escaping is needed.
  defp on_exclusion_list?(owner_id, viewer_id) do
    Repo.exists?(exclusion_rows(viewer_id, dynamic([x], x.user_id == ^owner_id)))
  end

  # The rows that put `viewer_id` on somebody's #938 list — the one spelling of
  # that membership, so the domain(+subdomain) rule lives in a single place.
  # `owner_match` says WHOSE list: a pinned id for the per-pair predicate
  # above, a correlated `parent_as/1` for the listing in `open_to_offers/2`.
  defp exclusion_rows(viewer_id, owner_match) do
    from(x in ViewerExclusion,
      left_join: e in Email,
      on:
        e.user_id == ^viewer_id and
          fragment(
            "(lower(split_part(?, '@', 2)) = ? OR lower(split_part(?, '@', 2)) LIKE '%.' || ?)",
            e.value,
            x.domain,
            e.value,
            x.domain
          ),
      where: ^owner_match,
      where: x.excluded_user_id == ^viewer_id or not is_nil(e.id)
    )
  end

  @doc """
  The two job-search field visibilities for `viewer`, resolved together so the
  one exclusion-list query runs once (issue #928 base gate + issue #938
  exclusion). Returns `%{employment_status: bool, salary: bool}`. Both the
  profile LiveView and `VutuvWeb.AgentDocs.ProfileDoc` read this, so the HTML
  and the agent formats can never disagree.
  """
  def job_search_visibility(%User{} = owner, viewer) do
    status_base = User.employment_status_visible?(owner, viewer)
    salary_base = User.desired_salary_visible?(owner, viewer)

    # Only pay for the exclusion query when a field is visible to begin with.
    # Most members have set neither #928 field, so the pure base predicates
    # short-circuit the DB round-trip on the hot profile-render path.
    hidden? = (status_base or salary_base) and viewer_excluded?(owner, viewer)

    %{
      employment_status: status_base and not hidden?,
      salary: salary_base and not hidden?
    }
  end

  # How many available members `open_to_offers/2` draws unless told otherwise.
  # The empty job board passes its own (`Vutuv.Jobs.board_reach/1`); this is the
  # default for anything else that wants a glance at the set.
  @available_shown 6

  @doc """
  **A random handful** of the members who said they are available. The same
  #928 availability the profile badge carries, read as a **listing**.

  Random rather than ranked or newest-first, and that is the point: a ranking
  would show the same faces to every visitor for as long as nobody's status
  changes, so the members further down the list might as well not have answered
  the question. The draw happens in the query, so the caller decides how long
  one lasts by deciding when to ask again (the job board draws on mount, not on
  render, or the list would reshuffle under a reader). Nothing states how many
  members there are in all: with a random sample the page can only vouch for
  what it drew, so it says that number and no other.

  `viewer` decides who is on it, exactly as on a profile: an anonymous visitor
  (nil) sees only the members open to `everyone`, a signed-in one also the
  `members` ones, nobody sees `hidden`, and the #938 exclusion list is
  subtracted last. Both gates run in SQL rather than over the loaded rows: a
  list asks the exclusion question once per candidate, and the per-pair
  predicate `viewer_excluded?/2` would be two queries each. The gate is pinned
  to `User.employment_status_visible?/2` by
  `test/vutuv/accounts/open_to_offers_test.exs`, so the SQL spelling and the
  struct predicate cannot drift into two different answers.

  Opts: `:limit` (default #{@available_shown}). The rows carry the listing
  fields plus the two the availability line reads, so a card needs no second
  query.
  """
  def open_to_offers(viewer, opts \\ []) do
    fields = User.listing_fields() ++ ~w(employment_status desired_workplace_types)a

    available(viewer)
    |> order_by(fragment("random()"))
    |> limit(^Keyword.get(opts, :limit, @available_shown))
    |> select([candidate: u], struct(u, ^fields))
    |> Repo.all()
  end

  # The listed, confirmed members carrying a status this viewer may see.
  defp available(viewer) do
    from(u in User,
      as: :candidate,
      where: account_confirmed_row(u) and not account_hidden_row(u),
      where: not is_nil(u.employment_status)
    )
    |> availability_visible(viewer)
    |> availability_not_excluded(viewer)
  end

  # The #928 three-way gate as SQL. A legacy NULL falls back to the "members"
  # rule, like `User.employment_status_visible?/2`.
  defp availability_visible(query, nil),
    do: where(query, [candidate: u], u.employment_status_visibility == "everyone")

  defp availability_visible(query, %User{}),
    do:
      where(
        query,
        [candidate: u],
        is_nil(u.employment_status_visibility) or u.employment_status_visibility != "hidden"
      )

  # `viewer_excluded?/2`'s two halves as correlated NOT EXISTS: the block that
  # implies exclusion, and the #938 list itself through `exclusion_rows/2` — the
  # set answer to the question that predicate asks one owner at a time.
  defp availability_not_excluded(query, nil), do: query

  defp availability_not_excluded(query, %User{id: viewer_id}) do
    blocked =
      from(b in Block,
        where: b.blocker_id == parent_as(:candidate).id and b.blocked_id == ^viewer_id
      )

    listed = exclusion_rows(viewer_id, dynamic([x], x.user_id == parent_as(:candidate).id))

    where(query, not exists(subquery(blocked)) and not exists(subquery(listed)))
  end

  # Avatar/cover files are written to disk only AFTER the row commits, so a
  # rolled-back update (a name too long, a constraint, ...) never orphans them
  # (issue #776). User.changeset already validated the uploads in memory; here
  # we store them against the just-committed user (final id + handle, which the
  # served filename embeds) and set the filename, content fingerprint and crop
  # columns in a second write.
  defp store_pending_images(user, attrs) do
    user
    |> store_pending_image(
      :avatar,
      :avatar_crop,
      image_upload(attrs, :avatar),
      crop_param(attrs, "avatar_crop"),
      &Vutuv.Avatar.store/2
    )
    |> store_pending_image(
      :cover_photo,
      :cover_crop,
      image_upload(attrs, :cover_photo),
      crop_param(attrs, "cover_crop"),
      &Vutuv.Cover.store/2
    )
  end

  defp store_pending_image(user, _field, _crop_field, nil, _crop, _store), do: user

  defp store_pending_image(user, field, crop_field, %Plug.Upload{} = upload, crop, store) do
    # The store returns the content fingerprint alongside the filename; the
    # filename, fingerprint and crop are persisted together, putting the row on
    # the fingerprinted scheme (its URL carries the fingerprint in the filename,
    # so no `updated_at`-based `?v=` is needed). The crop is folded into the
    # fingerprint, so re-cropping the same original still yields a fresh, cache-
    # safe URL. The crop column is always reset to the freshly-submitted value:
    # a new upload must not inherit the previous image's crop, and it is persisted
    # so a later re-derive (`Vutuv.Uploads.Regenerator`) re-applies it (see
    # `Vutuv.Uploads.Crop`). A failure of either step (a rare disk/db error after
    # a decode the changeset already proved) keeps the prior image rather than
    # committing columns that point at a file that was never written.
    #
    # The moderation state is set in the same UPDATE: a fresh upload starts in
    # limbo ("pending" — files in quarantine, placeholder for everyone but the
    # owner) until the AI scan releases or deletes it (Vutuv.Moderation.ImageScans).
    #
    # Since issue #2013 the same picture is also a row in the shared `images`
    # table, and since #2014 the two writes are **one transaction**. Apart they
    # could half-commit: the row named the new picture, the member row still
    # named the old file whose bytes the store had just replaced, no scan was
    # ever queued to take the row out of "pending", and the member got a success
    # flash. Since #2027 the row is also what every URL and every display gate
    # reads; the four columns are written for the release one step back, which
    # is still serving from them, and go with the migration that drops them.
    #
    # The moderation state comes back from the store rather than being read a
    # second time here: the store is where `:moderate_images` decided which tree
    # the bytes went into, so the row records the state that actually happened.

    # One read of the row this upload is about to overwrite, answering both
    # questions below: whether a takedown holds the picture, and which bytes a
    # report about it named.
    kind = scan_kind(field)
    current = Images.profile_image(user.id, kind)

    if current && current.frozen_at do
      # A copyright case holds this picture (issue #2012). Replacing it would
      # move the open case onto bytes nobody reported, so the upload is refused
      # here — before `store/2` writes anything — and the form says why
      # (`VutuvWeb.UserController.update/2`). The member's way out is the case
      # page: remove the picture, or dispute the report.
      Logger.warning("#{field} upload refused for user ##{user.id}: the picture is frozen")
      user
    else
      reported = current && current.fingerprint
      store_new_image(user, field, crop_field, upload, crop, store, kind, reported)
    end
  end

  # The upload's own two writes, split off so the frozen guard above reads as
  # one sentence rather than wrapping this whole `with` in an else branch.
  # `reported` is the fingerprint the row carried before this upload, or nil for
  # a first picture.
  defp store_new_image(user, field, crop_field, upload, crop, store, kind, reported) do
    with {:ok, file_name, fingerprint, moderation} <- store.({upload, user}, crop),
         image_attrs = %{
           file: file_name,
           fingerprint: fingerprint,
           crop: crop,
           moderation: moderation
         },
         user_attrs = %{
           field => file_name,
           fingerprint_field(field) => fingerprint,
           crop_field => crop,
           moderation_field(field) => moderation
         },
         {:ok, {saved, image}} <- store_image_pair(user, kind, image_attrs, user_attrs) do
      ImageScans.enqueue(kind, saved.id, saved.id, fingerprint)

      # A picture whose case only flagged it may be replaced (the guard above is
      # about the takedown hold, and a flagged case moved nothing), and such an
      # upload overwrites the very bytes that were reported. So the replacement
      # settles the case: left open, an admin's ruling — which for a picture is
      # the one ruling that *deletes* — would land on whatever the member put
      # there afterwards.
      #
      # It settles as a **revision**, not as a deletion. The row keeps its id
      # (issue #2035), so the reported bytes are gone while a picture the
      # reporter can still see stands in their place; closing it the way the
      # owner's own "remove it" does made their notice contradict itself — the
      # subject said deleted and the body said still visible (issue #2067).
      #
      # But only a replacement. Uploading the same file again overwrites the
      # reported bytes with themselves, and settling on that was a way to make a
      # complaint vanish from the admin queue at no cost to the owner (issue
      # #2035). The fingerprint answers it, crop and all
      # (`Vutuv.Uploads.content_hash/2`).
      if fingerprint != reported, do: Moderation.content_replaced(image)
      saved
    else
      _ ->
        Logger.warning("#{field} store failed for user ##{user.id}")
        user
    end
  end

  # The image row and the member row, or neither. The row goes first so the
  # member row can point at it in the one UPDATE; the transaction is what makes
  # that order safe. Both come back out: the caller settles an open case on the
  # picture row this upload just overwrote, and re-reading it would be a fourth
  # read of one row in the same request.
  defp store_image_pair(user, kind, image_attrs, user_attrs) do
    Repo.transaction(fn ->
      with {:ok, image} <- Images.put_profile_image(user, kind, image_attrs),
           attrs = Map.put(user_attrs, Images.pointer_field(kind), image.id),
           {:ok, saved} <- user |> Ecto.Changeset.change(attrs) |> Repo.update() do
        {saved, image}
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp fingerprint_field(:avatar), do: :avatar_fingerprint
  defp fingerprint_field(:cover_photo), do: :cover_fingerprint

  defp moderation_field(:avatar), do: :avatar_moderation
  defp moderation_field(:cover_photo), do: :cover_moderation

  defp scan_kind(:avatar), do: "avatar"
  defp scan_kind(:cover_photo), do: "cover"

  # The user-chosen crop rectangle for an image, normalised to its canonical
  # `"x,y,w,h"` form (or nil for no/invalid crop). Only the web form sends it
  # (string keys); internal callers (e.g. the gravatar import) pass atom-keyed
  # attrs with no crop, which Map.get reads as nil — i.e. centered.
  defp crop_param(attrs, key) when is_binary(key) do
    attrs |> Map.get(key) |> Crop.normalize()
  end

  defp image_upload(attrs, field) do
    case attrs do
      %{^field => %Plug.Upload{} = upload} -> upload
      %{} -> string_image_upload(attrs, Atom.to_string(field))
    end
  end

  defp string_image_upload(attrs, key) do
    case attrs do
      %{^key => %Plug.Upload{} = upload} -> upload
      _ -> nil
    end
  end

  # Rebuild the denormalized people-search index whenever the name changes, so
  # the API rename path (PATCH /api/2.0/me) keeps search in sync with the
  # profile — the web edit form already does this in its controller. Built from
  # the changeset's final field values (not the raw params), so a partial
  # update that carries only one name key can't wipe the whole index.
  defp maybe_rebuild_search_terms(changeset) do
    if Ecto.Changeset.get_change(changeset, :first_name) ||
         Ecto.Changeset.get_change(changeset, :last_name) do
      first = Ecto.Changeset.get_field(changeset, :first_name) || ""
      last = Ecto.Changeset.get_field(changeset, :last_name) || ""

      Ecto.Changeset.put_assoc(
        changeset,
        :search_terms,
        SearchTerm.create_search_terms(%{"first_name" => first, "last_name" => last})
      )
    else
      changeset
    end
  end

  def get_user(id), do: Repo.get(User, id)

  @doc """
  Switches one notification-email preference on or off. `field` must be one of
  `User.email_pref_fields/0` (the unsubscribe allowlist), so a tokenized
  one-click unsubscribe link can only ever flip a real email preference, never
  an arbitrary column. Returns `{:error, :invalid_field}` for anything else.
  """
  def set_email_pref(%User{} = user, field, enabled?)
      when is_atom(field) and is_boolean(enabled?) do
    if field in User.email_pref_fields() do
      user
      |> Ecto.Changeset.change(%{field => enabled?})
      |> Repo.update()
    else
      {:error, :invalid_field}
    end
  end

  @doc """
  Turns the "Only replies and mentions" switch on /notifications on or off for
  the member. One column, written on its own: the switch is a click, not a form.
  """
  def set_notifications_replies_only(%User{id: id}, on?) when is_boolean(on?) do
    Repo.update_all(from(u in User, where: u.id == ^id),
      set: [notifications_replies_only?: on?]
    )

    :ok
  end

  # ── Usernames ──

  @username_change_limit 4
  @username_change_window_days 90

  @doc """
  Renames the account: validates the new handle (`User.username_changeset/2`,
  which also rejects a handle already used in a post — the anti-hijack rule),
  checks the change quota, records the change in the `username_changes` ledger,
  **rewrites every stored `@old` mention to `@new` across all mention surfaces**
  and files a durable notification for each affected post author, all in one
  transaction. The old handle is then freed (no redirect) — and, having been
  rewritten out of every post, is safely reclaimable.

  On success the affected authors are pushed a live notification and `{:ok,
  user}` is returned. Returns `{:error, changeset}` on failure (invalid, taken,
  reserved, unchanged, used-in-a-post, or quota exhausted).
  """
  def update_username(%User{} = user, attrs) do
    old_handle = user.username
    changeset = username_change_changeset(user, attrs)

    Ecto.Multi.new()
    |> Ecto.Multi.update(:user, changeset)
    # Move the member's registry row to the new handle (issue #941). A handle
    # held by an organization loses on the `handles` unique index here and rolls the
    # whole rename back, so the shared namespace stays airtight both ways.
    |> Ecto.Multi.run(:handle, fn repo, %{user: updated} ->
      Handles.put_user_handle(repo, updated)
    end)
    |> Ecto.Multi.insert(:change, fn %{user: updated} ->
      %UsernameChange{user_id: user.id, value: updated.username}
    end)
    # Rewrite @old -> @new everywhere it is stored (posts, DMs, headlines,
    # descriptions, job postings, ads), in the same transaction so the rename is
    # all-or-nothing. Renames are rate-limited (4 / 90 days), so this stays a
    # rare, bounded write.
    |> Ecto.Multi.run(:rewrite, fn repo, %{user: updated} ->
      {:ok, Mentions.rewrite_everywhere(repo, old_handle, updated.username)}
    end)
    # One durable notification per *other* author whose posts were rewritten.
    |> Ecto.Multi.run(:notifications, fn repo, %{user: updated, rewrite: rewrite} ->
      {:ok,
       create_handle_change_notifications(
         repo,
         user.id,
         old_handle,
         updated.username,
         rewrite.posts
       )}
    end)
    |> Repo.transaction()
    |> case do
      {:ok, %{user: user, notifications: notifications}} ->
        rebuild_images_for_new_username(user)
        # Push the live badge/toast only after the transaction commits.
        Enum.each(notifications, &Activity.notify_handle_change(&1, user))
        {:ok, user}

      {:error, :user, changeset, _} ->
        {:error, changeset}

      {:error, :handle, _handle_changeset, _} ->
        {:error,
         changeset
         |> Ecto.Changeset.add_error(:username, "has already been taken")
         |> Map.put(:action, :update)}
    end
  end

  # Group the rewritten posts by author, drop the renamer's own posts (no
  # self-notification), and file one notification row per remaining author with
  # the ids of *their* affected posts (the feed shows the count + last 5).
  defp create_handle_change_notifications(repo, actor_id, old_handle, new_handle, posts) do
    posts
    |> Enum.reject(&(&1.user_id == actor_id))
    |> Enum.group_by(& &1.user_id, & &1.id)
    |> Enum.map(fn {recipient_id, post_ids} ->
      %HandleChangeNotification{recipient_id: recipient_id, actor_id: actor_id}
      |> HandleChangeNotification.changeset(%{
        old_handle: old_handle,
        new_handle: new_handle,
        post_ids: post_ids
      })
      |> repo.insert!()
    end)
  end

  # A username change moves the handle baked into fingerprinted image filenames
  # (`<handle>-<version>-<fp>.avif`), so re-derive avatar and cover under the new
  # handle — off the private original, so it never depends on the old-handle
  # files — before returning, or the slug-in-the-URL would 404. A no-op for
  # images still on the legacy (name/id-based) scheme. Slug changes are
  # rate-limited (4 per 90 days), so the synchronous re-derive is cheap enough.
  defp rebuild_images_for_new_username(user) do
    Vutuv.Avatar.reslug(user)
    Vutuv.Cover.reslug(user)
    :ok
  end

  @doc """
  Dry-runs a rename: applies every rule `update_username/2` applies (grammar and
  length, reserved words, already used in a post, "that is already your
  username" and the 4-per-90-days quota) plus a pre-flight availability check,
  and writes nothing. Returns `{:ok, handle}` for the normalized handle that
  would be claimed, or `{:error, changeset}` carrying exactly the errors the
  rename form renders today.

  It exists because a rename is now confirmed in a second step (issue #1086):
  the form has to reject a bad handle *before* we mail a PIN or ask for a
  passkey, so nobody hunts down a code only to be told the name was invalid.
  The commit re-runs all of it inside the transaction, and the `handles` unique
  index stays the authority, so a handle that is claimed by someone else in the
  gap between the two steps still cannot slip through.
  """
  def validate_username_change(%User{} = user, attrs) do
    changeset =
      user
      |> username_change_changeset(attrs)
      |> validate_username_available()

    case changeset do
      %Ecto.Changeset{valid?: true} = changeset ->
        {:ok, Ecto.Changeset.get_change(changeset, :username)}

      changeset ->
        {:error, Map.put(changeset, :action, :update)}
    end
  end

  defp username_change_changeset(user, attrs) do
    user
    |> User.username_changeset(attrs)
    |> validate_username_was_changed()
    |> validate_username_quota(user)
  end

  # Availability is a `unique_constraint` on the changeset, so it only speaks at
  # write time — which is fine for the commit but useless for the dry run above.
  # Both indexes the commit could trip are therefore asked up front: the users
  # table, and the shared member+organization `handles` registry (which is also
  # what makes an organization's handle unclaimable). Checking both rather than
  # the registry alone means a row that ever drifts between the two still cannot
  # produce a dry run that says yes and a commit that says no.
  defp validate_username_available(changeset) do
    handle = Ecto.Changeset.get_change(changeset, :username)

    if changeset.valid? and is_binary(handle) and
         (username_taken?(handle) or not Handles.available?(handle)) do
      Ecto.Changeset.add_error(changeset, :username, "has already been taken")
    else
      changeset
    end
  end

  # Re-submitting the current handle would be a no-op rename that still burns
  # quota and a ledger row - reject it instead.
  defp validate_username_was_changed(changeset) do
    if changeset.valid? and Ecto.Changeset.get_change(changeset, :username) == nil do
      Ecto.Changeset.add_error(changeset, :username, "is already your username")
    else
      changeset
    end
  end

  defp validate_username_quota(changeset, user) do
    case username_change_quota(user) do
      %{remaining: 0} ->
        Ecto.Changeset.add_error(
          changeset,
          :username,
          "can only be changed %{limit} times within %{days} days",
          limit: @username_change_limit,
          days: @username_change_window_days
        )

      _ ->
        changeset
    end
  end

  @doc """
  The user's change quota: `4` changes per rolling `90` days, counted from the
  `username_changes` ledger. `next_change_at` is set once the quota is used up -
  the moment the oldest counted change leaves the window.
  """
  def username_change_quota(%User{id: user_id}) do
    window_start =
      NaiveDateTime.add(NaiveDateTime.utc_now(), -@username_change_window_days * 86_400, :second)

    changes =
      Repo.all(
        from(c in UsernameChange,
          where: c.user_id == ^user_id and c.inserted_at > ^window_start,
          order_by: [desc: c.inserted_at],
          select: c.inserted_at
        )
      )

    used = length(changes)
    remaining = max(@username_change_limit - used, 0)

    next_change_at =
      if remaining == 0 do
        # The quota frees up when the oldest of the counted changes (the
        # limit-th most recent) falls out of the rolling window.
        changes
        |> Enum.at(@username_change_limit - 1)
        |> NaiveDateTime.add(@username_change_window_days * 86_400, :second)
      end

    %{
      used: used,
      remaining: remaining,
      limit: @username_change_limit,
      window_days: @username_change_window_days,
      next_change_at: next_change_at
    }
  end

  @doc "Whether a handle is in use by any member right now."
  def username_taken?(value) when is_binary(value) do
    Repo.exists?(from(u in User, where: u.username == ^value))
  end

  # ── Emails ──

  @doc """
  The user's first email address value (public or not) — the address the
  account-level mails (deletion PIN, verification notice) go to. Ordered by the
  owner's display order (`Email.ordered/1`: position nulls last, then id), so a
  member with several addresses gets a deterministic primary recipient rather
  than whichever row Postgres happened to return.
  """
  # A freshly registered account carries its one address already: `cast_assoc`
  # writes the inserted child back onto the parent, so the sign-up path would
  # otherwise spend a round trip asking for a row it is holding. One address
  # needs no ordering, which is why this clause can answer without the query.
  def first_email_value(%User{emails: [%Email{value: value}]}), do: value

  def first_email_value(%User{id: id}) do
    Repo.one(from(e in Email.ordered(), where: e.user_id == ^id, limit: 1, select: e.value))
  end

  @doc """
  Every address the member owns, in their own display order (`first_email_value/1`
  returns the head of this list).

  Every address here was proved by a PIN when it was added, so any of them may
  receive a confirmation PIN — which is what the username-rename confirmation
  lets the member choose between (issue #1086). It is also the allow-list that
  choice is checked against: without it, "which address should we mail?" would
  be an open relay for mailing a valid PIN to an attacker's own address.
  """
  def list_email_values(%User{id: id}) do
    Repo.all(from(e in Email.ordered(), where: e.user_id == ^id, select: e.value))
  end

  @doc """
  The admin "Verify identity" action: marks the member as `identity_verified?`
  and emails them the confirmation. Reloads the user fresh so a partial listing
  struct (handed in by the admin member browser, which selects only a few
  columns) still carries the `locale` the notice renders in. Returns
  `{:ok, user}` or `{:error, changeset}`. Used by both `Admin.UserController`
  (the legacy POST) and `Admin.UserLive` (the inline button).
  """
  def verify_identity(%User{id: id}) do
    User
    |> Repo.get!(id)
    |> Ecto.Changeset.cast(%{identity_verified?: true}, [:identity_verified?])
    |> Repo.update()
    |> case do
      {:ok, user} ->
        user |> Emailer.verification_notice() |> Emailer.deliver()
        {:ok, user}

      error ->
        error
    end
  end

  # ── Admin member browser (/admin/users) ──

  @admin_users_per_page 50

  # The sortable columns of the member browser, by the `?sort=` value a header
  # link sets. "name" is special-cased (last then first name) in the order_by.
  @admin_user_sort_columns %{
    "joined" => :inserted_at,
    "name" => :last_name,
    "username" => :username,
    "updated" => :updated_at
  }

  # The columns a member-browser row needs: the listing fields (the pointer at
  # the avatar's row in the shared `images` table, plus the two columns
  # `Vutuv.Images.member_image/2`'s bridge reads for a member the backfill has
  # not reached, name parts, slug) plus the timestamps and the status flags the
  # table renders.
  @admin_listing_fields ~w(id first_name last_name honorific_prefix honorific_suffix username
    avatar_image_id avatar avatar_fingerprint updated_at inserted_at email_confirmed? admin?
    identity_verified? frozen_at suspended_until deactivated_at unreachable_at
    moderation_reason)a

  @doc "The member-browser page size, shared by the query and the pager."
  def admin_users_per_page, do: @admin_users_per_page

  # The sortable member-browser columns (the `?sort=` values).
  defp admin_user_sort_columns, do: Map.keys(@admin_user_sort_columns)

  @doc """
  Normalizes raw request params into a validated filter map for the member
  browser: `reg` (registration: "pin" PIN-confirmed — the default — / "unconfirmed"
  / "all"), `flag` (account flag: "all" — the default — / "admin" / "verified" /
  "unverified" identity-verification queue / "frozen" / "suspended" / "deactivated"
  / "unreachable" / "spam" moderation-removed), `q` (search term, trimmed), `sort`
  (a known column, default "joined") and `dir` ("asc"/"desc", default "desc", so
  the default landing shows the newest members first). Anything invalid falls
  back to a safe default, so the params can never inject into the query.
  """
  def admin_user_filters(params) when is_map(params) do
    %{
      reg: validated_param(params["reg"], ~w(pin unconfirmed all)) || "pin",
      flag:
        validated_param(
          params["flag"],
          ~w(all admin verified unverified frozen suspended deactivated unreachable spam)
        ) || "all",
      q: normalize_search(params["q"]),
      sort: validated_param(params["sort"], admin_user_sort_columns()) || "joined",
      dir: if(params["dir"] == "asc", do: "asc", else: "desc")
    }
  end

  @doc "How many members match the filters (for the pager)."
  def count_admin_users(filters) do
    filters |> admin_users_base() |> Repo.aggregate(:count)
  end

  @doc """
  One page of the member browser, filtered, searched, sorted and paginated.
  Rows carry only the columns the table renders (`@admin_listing_fields`). `opts`
  may carry `:total` (skip the recount) and `:per_page` (default
  `admin_users_per_page/0`).
  """
  def list_admin_users(filters, params \\ %{}, opts \\ []) do
    per_page = Keyword.get(opts, :per_page, @admin_users_per_page)
    total = Keyword.get(opts, :total) || count_admin_users(filters)

    filters
    |> admin_users_base()
    |> order_admin_users(filters)
    |> select([u], struct(u, ^@admin_listing_fields))
    |> Pages.paginate(params, total, per_page)
    |> Repo.all()
    |> Images.preload_member_images()
  end

  defp admin_users_base(filters) do
    from(u in User)
    |> filter_registration(Map.get(filters, :reg))
    |> filter_flag(Map.get(filters, :flag))
    |> search_members(Map.get(filters, :q))
  end

  defp filter_registration(query, "pin"), do: where(query, [u], u.email_confirmed? == true)

  defp filter_registration(query, "unconfirmed"),
    do: where(query, [u], u.email_confirmed? == false)

  defp filter_registration(query, _all), do: query

  defp filter_flag(query, "admin"), do: where(query, [u], u.admin? == true)
  defp filter_flag(query, "verified"), do: where(query, [u], u.identity_verified? == true)
  defp filter_flag(query, "unverified"), do: where(query, [u], u.identity_verified? != true)
  defp filter_flag(query, "frozen"), do: where(query, [u], not is_nil(u.frozen_at))
  defp filter_flag(query, "suspended"), do: where(query, [u], not is_nil(u.suspended_until))
  defp filter_flag(query, "deactivated"), do: where(query, [u], not is_nil(u.deactivated_at))
  defp filter_flag(query, "unreachable"), do: where(query, [u], not is_nil(u.unreachable_at))
  defp filter_flag(query, "spam"), do: where(query, [u], u.moderation_reason == "spam")
  defp filter_flag(query, _all), do: query

  @doc """
  Person typeahead: activated members matching `term`, `me` excluded, ordered
  by name. Returns `[]` below two characters, so one keystroke never runs a
  `%like%` over the whole table.

  Matches a **first name, a last name, both in either order, or a handle** —
  `SearchText.name_ilike/3` covers "Jan", "Petersen" and "Jan Petersen", and
  the reversed pair is asked for separately because somebody looking for a
  colleague types the name the way they hold it in their head, which in a
  German office is as often "Petersen Jan".

  **Ranked before it is cut**: an exact hit first, then one that starts with
  the term, then one anywhere inside. The alphabet alone decides nothing about
  how well a row matches, so a short term in a crowded name drops the row the
  member was after: "witt" matched 13 members on vutuv.de, and Stephan Witt
  (`witt_s`) — the exact hit on both his last name and his handle — sat at
  position twelve of a list cut at six, behind "Dominico Klawitter".

  Matching and ranking are the same expression (`SearchText.person_ilike/4`)
  so a column added to one cannot go missing from the other.

  It is the one person typeahead: the messages finder and the composer's
  "Hide from…" sheet ask the same question, and finding a member by name is an
  Accounts question wherever it is asked.

  ## Options

    * `:limit` — how many rows at most (default 8).
    * `:include_self` — whether the viewer counts as a candidate (default
      `false`). The two callers really do differ: hiding a post from yourself
      is a no-op by invariant, so the composer's sheet must not offer you,
      while the messages finder shows you and greys the row out — a search for
      your own name that answers "nobody" reads as broken rather than as a
      rule, which is what a member reported.
  """
  def search_people(%User{id: me_id}, term, opts \\ []) when is_binary(term) do
    # A member writes a handle the way it is shown to them, with its @.
    term = Handles.normalize(term)

    if String.length(term) < 2 do
      []
    else
      like = contains(term)
      exact = equals(term)
      prefix = starts_with(term)

      from(u in User,
        where: account_confirmed_row(u) and not account_hidden_row(u),
        where: ^matches(like, reversed_name(term)),
        order_by: [
          asc:
            fragment(
              "case when ? then 0 when ? then 1 else 2 end",
              person_ilike(u.first_name, u.last_name, u.username, ^exact),
              person_ilike(u.first_name, u.last_name, u.username, ^prefix)
            ),
          asc: u.first_name,
          asc: u.last_name
        ],
        limit: ^Keyword.get(opts, :limit, 8)
      )
      |> without_self(me_id, Keyword.get(opts, :include_self, false))
      |> Repo.all()
    end
  end

  defp without_self(query, _me_id, true), do: query
  defp without_self(query, me_id, _include_self), do: where(query, [u], u.id != ^me_id)

  # The match, as one expression rather than two `where`s: `or_where/3` would
  # OR against everything accumulated before it, so a hidden account matching
  # the reversed name would slip past the visibility gate.
  defp matches(like, nil),
    do: dynamic([u], person_ilike(u.first_name, u.last_name, u.username, ^like))

  defp matches(like, reversed) do
    dynamic(
      [u],
      person_ilike(u.first_name, u.last_name, u.username, ^like) or
        name_ilike(u.first_name, u.last_name, ^reversed)
    )
  end

  # "Petersen Jan" as "Jan Petersen", so the pair matches whichever way round
  # it was typed — and `nil` for anything that is not two words, where the
  # reversed pattern IS the plain one. Asking for it anyway is not free once
  # the trigram indexes can serve these arms: it made three of the query's
  # seven bitmap index scans literal duplicates.
  defp reversed_name(term) do
    case String.split(term, ~r/\s+/, trim: true) do
      [first, last] -> contains(last <> " " <> first)
      _not_a_pair -> nil
    end
  end

  defp search_members(query, nil), do: query

  defp search_members(query, term) do
    # A typed "@handle" is just the username; drop the leading @ so it matches.
    like = contains(String.trim_leading(term, "@"))

    # Admins routinely need to find an account by its email address (support,
    # moderation). Matched server-side via a subquery — the address is never
    # shown in the listing, so this finds the account without leaking the email.
    by_email = from(e in Email, where: ilike(e.value, ^like), select: e.user_id)

    where(
      query,
      [u],
      name_ilike(u.first_name, u.last_name, ^like) or ilike(u.username, ^like) or
        u.id in subquery(by_email)
    )
  end

  defp order_admin_users(query, %{sort: "name"} = filters) do
    dir = sort_dir(filters)
    from(u in query, order_by: [{^dir, u.last_name}, {^dir, u.first_name}, {^dir, u.id}])
  end

  defp order_admin_users(query, filters) do
    column = Map.get(@admin_user_sort_columns, Map.get(filters, :sort), :inserted_at)
    dir = sort_dir(filters)
    from(u in query, order_by: [{^dir, field(u, ^column)}, {^dir, u.id}])
  end

  defp sort_dir(%{dir: "asc"}), do: :asc
  defp sort_dir(_filters), do: :desc

  defp validated_param(value, allowed) when is_binary(value),
    do: if(value in allowed, do: value, else: nil)

  defp validated_param(_value, _allowed), do: nil
end
