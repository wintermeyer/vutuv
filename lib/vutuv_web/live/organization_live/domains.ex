defmodule VutuvWeb.OrganizationLive.Domains do
  @moduledoc """
  The owner-only multi-domain management page (`/organizations/:slug/domains`, issue
  #930). List the verified domains with method + last-checked time, add a domain
  (re-running the #929 verification wizard for exactly that host), remove one,
  and pick the primary — the domain shown in the page's "Verifiziert über …"
  badge. Every active organization keeps ≥ 1 verified domain; removing the primary
  auto-promotes another. Embedded via `live_render` from the controller, gated
  on an owner.
  """

  use VutuvWeb, :live_view

  import VutuvWeb.OrganizationComponents, only: [manage_header: 1, check_reassurance: 1]
  import VutuvWeb.VerificationComponents, only: [check_report: 1]

  alias Vutuv.Organizations
  alias VutuvWeb.Live.InitAssigns
  alias VutuvWeb.OrganizationLive.ManageGate
  alias VutuvWeb.RateLimit
  alias VutuvWeb.VerificationComponents

  @impl true
  def mount(_params, session, socket) do
    socket = InitAssigns.assign_embedded(socket, session)

    # The role is re-asked here, not left to the controller that embedded
    # this page — see `VutuvWeb.OrganizationLive.ManageGate`.
    case ManageGate.allow(socket, session, &Organizations.can_manage_domains?/2) do
      {:ok, organization, socket} ->
        {:ok,
         socket
         |> assign(:organization, organization)
         |> assign(:page_title, gettext("Domains – %{name}", name: organization.name))
         |> assign(:new_domain, "")
         |> assign(:new_method, "dns")
         # What the last check saw, per domain (issue #1466). Keyed by domain id
         # because this page can have several claims running at once.
         |> assign(:check_reports, %{})
         |> assign(:verification_enabled?, Organizations.verification_enabled?())
         |> load_domains()}

      {:refused, socket} ->
        {:ok, socket}
    end
  end

  defp verify_domain(socket, organization, id) do
    case Organizations.get_domain(organization, id) do
      nil ->
        {:noreply, socket}

      domain ->
        case Organizations.check_domain(organization, domain) do
          {:ok, _organization} ->
            {:noreply,
             socket
             |> forget_report(id)
             |> load_domains()
             |> put_flash(:info, gettext("Domain verified."))}

          {:error, report} ->
            {:noreply, put_report(socket, id, report)}
        end
    end
  end

  defp load_domains(socket) do
    domains = Organizations.list_domains(socket.assigns.organization)

    socket
    |> assign(:domains, domains)
    |> assign(:verified_count, Enum.count(domains, & &1.verified_at))
  end

  @impl true
  def handle_event("update_new", params, socket) do
    {:noreply,
     socket
     |> assign(:new_domain, params["domain"] || socket.assigns.new_domain)
     |> assign(:new_method, params["method"] || socket.assigns.new_method)}
  end

  def handle_event("add_domain", %{"domain" => domain} = params, socket) do
    method = params["method"] || "dns"
    organization = socket.assigns.organization

    case Organizations.add_domain(organization, domain, method) do
      {:ok, _domain} ->
        {:noreply,
         socket
         |> assign(:new_domain, "")
         |> load_domains()
         |> put_flash(:info, gettext("Domain added. Publish the record or file, then verify it."))}

      {:error, :domain_taken} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("That domain already belongs to an organization page.")
         )}

      {:error, _changeset} ->
        {:noreply, put_flash(socket, :error, gettext("That is not a valid domain."))}
    end
  end

  def handle_event("set_method", %{"id" => id, "method" => method}, socket)
      when method in ~w(dns well_known) do
    with domain when not is_nil(domain) <-
           Organizations.get_domain(socket.assigns.organization, id),
         true <- is_nil(domain.verified_at) do
      {:ok, _} = Organizations.set_domain_method(domain, method)
      # The stored report was about the other method, so it would now be
      # answering a question nobody asked.
      {:noreply, socket |> forget_report(id) |> load_domains()}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("verify", %{"id" => id}, socket) do
    organization = socket.assigns.organization

    # Each press makes this server fetch or query a host somebody typed, and the
    # domain can be swapped between presses for nothing — the same shape the
    # link-verification budget exists for, reached from a socket instead.
    if RateLimit.check_link_verify(socket.assigns.current_user) == :rate_limited do
      {:noreply, put_flash(socket, :error, gettext("Too many attempts. Please try again later."))}
    else
      verify_domain(socket, organization, id)
    end
  end

  def handle_event("set_primary", %{"id" => id}, socket) do
    with domain when not is_nil(domain) <-
           Organizations.get_domain(socket.assigns.organization, id),
         {:ok, _} <- Organizations.set_primary_domain(socket.assigns.organization, domain) do
      {:noreply, socket |> load_domains() |> put_flash(:info, gettext("Primary domain updated."))}
    else
      {:error, :not_verified} ->
        {:noreply,
         put_flash(socket, :error, gettext("Only a verified domain can be the primary one."))}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("remove", %{"id" => id}, socket) do
    case Organizations.get_domain(socket.assigns.organization, id) do
      nil ->
        {:noreply, socket}

      domain ->
        case Organizations.remove_domain(socket.assigns.organization, domain) do
          {:ok, _} ->
            {:noreply, socket |> load_domains() |> put_flash(:info, gettext("Domain removed."))}

          {:error, :last_domain} ->
            {:noreply,
             put_flash(
               socket,
               :error,
               gettext(
                 "An organization keeps at least one verified domain, so this one cannot be removed."
               )
             )}
        end
    end
  end

  @impl true
  def handle_info(_message, socket), do: {:noreply, socket}

  # The moment the check ran, kept beside its result so each panel can say when
  # it last looked.
  defp put_report(socket, domain_id, report) do
    stamped = VerificationComponents.stamp(report)
    assign(socket, :check_reports, Map.put(socket.assigns.check_reports, domain_id, stamped))
  end

  defp forget_report(socket, domain_id) do
    assign(socket, :check_reports, Map.delete(socket.assigns.check_reports, domain_id))
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="mx-auto max-w-2xl py-6">
      <.manage_header
        organization={@organization}
        active={:domains}
        viewer={@current_user}
      />

      <h1 class="text-2xl font-bold text-slate-900 dark:text-slate-100">{gettext("Domains")}</h1>
      <p class="mt-1 text-sm text-slate-600 dark:text-slate-400">
        {gettext("An organization can prove several domains. The primary one shows in the “Verified via …” badge.")}
      </p>

      <div :if={!@verification_enabled?} class="mt-4 rounded-lg bg-amber-50 px-4 py-3 text-sm text-amber-800 dark:bg-amber-900/30 dark:text-amber-200">
        {gettext("Domain verification is disabled on this installation.")}
      </div>

      <ul class="mt-6 space-y-4">
        <li :for={domain <- @domains} id={"domain-#{domain.id}"} class="rounded-2xl bg-white p-5 shadow-sm ring-1 ring-slate-200 dark:bg-slate-900 dark:ring-slate-800">
          <div class="flex flex-wrap items-center gap-2">
            <span class="font-mono text-sm font-semibold text-slate-900 dark:text-slate-100">{domain.domain}</span>
            <span :if={domain.primary?} class="rounded-full bg-brand-50 px-2 py-0.5 text-xs font-semibold text-brand-700 dark:bg-brand-800/60 dark:text-brand-100">
              {gettext("Primary")}
            </span>
            <span :if={domain.verified_at && !domain.grace_deadline_at} class="rounded-full bg-emerald-50 px-2 py-0.5 text-xs font-semibold text-emerald-700 dark:bg-emerald-900/30 dark:text-emerald-200">
              {gettext("Verified")}
            </span>
            <span :if={domain.grace_deadline_at} class="rounded-full bg-amber-100 px-2 py-0.5 text-xs font-semibold text-amber-800 dark:bg-amber-900/40 dark:text-amber-200">
              {gettext("Proof missing")}
            </span>
            <span :if={!domain.verified_at && !domain.grace_deadline_at} class="rounded-full bg-slate-100 px-2 py-0.5 text-xs font-semibold text-slate-600 dark:bg-slate-800 dark:text-slate-300">
              {gettext("Pending")}
            </span>
          </div>

          <p :if={domain.last_checked_at} class="mt-1 text-xs text-slate-600 dark:text-slate-400">
            {gettext("Method")}: {domain.method} &middot; {gettext("Last checked")}:
            <.local_time at={domain.last_checked_at} id={"domain-checked-#{domain.id}"} />
          </p>

          <%!-- The landing page of the grace-window warning email: it has to
                explain the same thing the mail did, or the green pill above
                would read as "nothing is wrong here". --%>
          <p
            :if={domain.grace_deadline_at}
            id={"domain-grace-#{domain.id}"}
            class="mt-3 rounded-lg bg-amber-50 px-4 py-3 text-sm text-amber-800 dark:bg-amber-900/30 dark:text-amber-200"
          >
            {gettext("We could not read this domain's proof on the last check. Restore it and check again, or the domain loses its verification.")}
            {gettext("Deadline")}:
            <.local_time
              at={domain.grace_deadline_at}
              id={"domain-grace-time-#{domain.id}"}
              style={:date}
            />
          </p>

          {verify_block(assigns, domain)}

          <div class="mt-4 flex flex-wrap items-center gap-4 border-t border-slate-100 pt-3 dark:border-slate-800">
            <.button
              :if={domain.verified_at && !domain.primary?}
              variant="ghost"
              phx-click="set_primary"
              phx-value-id={domain.id}
            >
              {gettext("Make primary")}
            </.button>
            <.button
              variant="danger-ghost"
              class="ml-auto"
              phx-click="remove"
              phx-value-id={domain.id}
              data-confirm={gettext("Remove this domain?")}
            >
              {gettext("Remove")}
            </.button>
          </div>
        </li>
      </ul>

      <.card :if={@verification_enabled?} class="mt-6">
        <.section_title>{gettext("Add a domain")}</.section_title>
        <.form for={%{}} id="add-domain-form" phx-submit="add_domain" phx-change="update_new" class="mt-3 space-y-3">
          <input
            type="text"
            name="domain"
            value={@new_domain}
            autocomplete="off"
            placeholder="example.com"
            class={input_class()}
          />
          <div class="flex flex-wrap items-center gap-3">
            <select name="method" class={narrow_input_class()}>
              <option value="dns" selected={@new_method == "dns"}>{gettext("DNS TXT record")}</option>
              <option value="well_known" selected={@new_method == "well_known"}>{gettext("Website file")}</option>
            </select>
            <.button type="submit">{gettext("Add")}</.button>
          </div>
        </.form>
      </.card>
    </div>
    """
  end

  # The verification instructions shown inline under a still-pending domain: the
  # method toggle, the record/file to publish, and the "Verify now" button.
  defp verify_block(assigns, domain) do
    assigns =
      assign(assigns, :domain, domain)
      |> assign(:dns_value, Organizations.dns_txt_value(domain))
      |> assign(:dns_challenge_name, Organizations.dns_challenge_name(domain))
      |> assign(:well_known_url, Organizations.well_known_url(domain))
      |> assign(:well_known_content, Organizations.well_known_content(domain))

    ~H"""
    <%!-- Shown for a domain that was never verified AND for one whose proof
          vanished (grace window running): the second case needs the record and
          the "Verify now" button just as much, to fix it before the deadline. --%>
    <div :if={(is_nil(@domain.verified_at) or not is_nil(@domain.grace_deadline_at)) and @verification_enabled?} class="mt-3 rounded-lg bg-slate-50 p-4 text-sm dark:bg-slate-800/60">
      <div class="flex gap-4">
        <label class="flex items-center gap-1.5 text-xs font-medium">
          <input
            type="radio"
            checked={@domain.method == "dns"}
            phx-click="set_method"
            phx-value-id={@domain.id}
            phx-value-method="dns"
            class={checkbox_class()}
          /> {gettext("DNS TXT record")}
        </label>
        <label class="flex items-center gap-1.5 text-xs font-medium">
          <input
            type="radio"
            checked={@domain.method == "well_known"}
            phx-click="set_method"
            phx-value-id={@domain.id}
            phx-value-method="well_known"
            class={checkbox_class()}
          /> {gettext("Website file")}
        </label>
      </div>

      <%= if @domain.method == "dns" do %>
        <p class="mt-3 text-slate-700 dark:text-slate-300">{gettext("In your DNS settings, create a TXT record on the name %{domain} with this value:", domain: @domain.domain)}</p>
        <code phx-no-curly-interpolation class="mt-1 block overflow-x-auto rounded bg-white px-3 py-2 font-mono text-xs text-slate-900 ring-1 ring-slate-200 dark:bg-slate-900 dark:text-slate-100 dark:ring-slate-700"><%= @dns_value %></code>
        <p class="mt-2 text-xs text-slate-600 dark:text-slate-400">{gettext("If %{domain} is a CNAME / alias (a TXT record cannot share a name with a CNAME), put the record on %{name} instead, with the same value.", domain: @domain.domain, name: @dns_challenge_name)}</p>
      <% else %>
        <p class="mt-3 text-slate-700 dark:text-slate-300">{gettext("Serve this file at:")}</p>
        <code phx-no-curly-interpolation class="mt-1 block overflow-x-auto rounded bg-white px-3 py-2 font-mono text-xs text-slate-900 ring-1 ring-slate-200 dark:bg-slate-900 dark:text-slate-100 dark:ring-slate-700"><%= @well_known_url %></code>
        <p class="mt-2 text-slate-700 dark:text-slate-300">{gettext("with this exact content:")}</p>
        <code phx-no-curly-interpolation class="mt-1 block overflow-x-auto rounded bg-white px-3 py-2 font-mono text-xs text-slate-900 ring-1 ring-slate-200 dark:bg-slate-900 dark:text-slate-100 dark:ring-slate-700"><%= @well_known_content %></code>
      <% end %>

      <%!-- `phx-disable-with` is the whole feedback while the check runs, and it
      is a DNS or HTTP round trip that can take seconds (issue #1466). --%>
      <.button
        id={"verify-#{@domain.id}"}
        class="mt-3"
        phx-click="verify"
        phx-value-id={@domain.id}
        phx-disable-with={gettext("Checking …")}
      >
        {gettext("Verify now")}
      </.button>

      <.check_report
        id={"verify-report-#{@domain.id}"}
        report={@check_reports[@domain.id]}
        disabled_text={gettext("Domain verification is disabled on this installation.")}
      />
      <%!-- Only a domain that was never verified is picked up by the two-minute
      background pass. One in its grace window is on the weekly re-check, so
      promising it a mail "as soon as it works" would be untrue. --%>
      <.check_reassurance :if={is_nil(@domain.verified_at)} domain={@domain.domain} />
    </div>
    """
  end
end
