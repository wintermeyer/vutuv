defmodule VutuvWeb.EmailComponents do
  @moduledoc """
  The shared HTML-email framework: one `email_layout/1` chrome plus a small set
  of inline-styled building blocks (`email_p`, `email_pin`, `email_button`,
  `email_panel`/`email_row`, `email_markdown`, `email_quote`, `email_list`,
  `email_table`, `email_divider`, `email_muted`, `email_signature`). Every HTML email body
  (`lib/vutuv_web/templates/email_body/`) composes these, so the look and feel
  is defined in exactly one place.

  HTML email cannot use the web design system (Tailwind / `components.css`):
  clients want table-based layout and **inline** styles, with a `<style>` head
  only for the dark-mode media query and a mobile tweak (the one thing that
  cannot be inlined). So this module is deliberately self-contained and only
  borrows the brand hexes from `assets/css/app.css` for visual continuity.

  `render_to_string/2` is the entry point the chokepoint (`Vutuv.Notifications.Emailer`)
  calls; it renders a body template to a binary for `Swoosh.Email.html_body/2`.

  Note: inside `~H` a bare `@x` means `assigns.x`, so the shared palette lives in
  the `*_style/0` helpers below (plain functions, where module attributes work)
  and the templates call those, e.g. `style={p_style()}`.
  """
  use VutuvWeb, :html

  import VutuvWeb.UserHelpers

  alias Phoenix.HTML.Safe
  alias VutuvWeb.EmailMarkdown

  # Brand/slate palette, mirrored from assets/css/app.css @theme so HTML mail
  # looks like the product. Dark-mode counterparts live in the <style> block.
  @font "-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,Helvetica,Arial,sans-serif"
  @mono "'SFMono-Regular',Menlo,Consolas,'Liberation Mono',monospace"

  @doc """
  Renders a body template (e.g. "login_email_en.html") to an HTML string.

  Mirrors `VutuvWeb.EmailText.render/2`. The `:html` macro already defines a
  private `render/2`, so this is named `render_to_string/2`. It dispatches to
  the `embed_templates`-generated function for the body and converts the
  rendered HEEx to a binary.
  """
  def render_to_string(template, assigns) do
    func = template |> String.trim_trailing(".html") |> String.to_existing_atom()

    __MODULE__
    |> apply(func, [Map.new(assigns)])
    |> Safe.to_iodata()
    |> IO.iodata_to_binary()
  end

  @doc """
  The email chrome shared by every message: document head (with the dark-mode
  and responsive `<style>`), a hidden preheader (inbox preview text), the
  brand-blue **vutuv** text wordmark, a white card holding the body
  (`:inner_block`), and the muted footer. Takes `locale` so the body can localize
  its own copy and signature; the footer is shared (matches `_footer.text.eex`).
  """
  attr(:preheader, :string, default: "vutuv")
  attr(:locale, :string, default: "en")
  slot(:inner_block, required: true)

  def email_layout(assigns) do
    ~H"""
    <!DOCTYPE html>
    <html lang={@locale} xmlns="http://www.w3.org/1999/xhtml">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <meta http-equiv="x-ua-compatible" content="ie=edge" />
        <meta name="color-scheme" content="light dark" />
        <meta name="supported-color-schemes" content="light dark" />
        <title>vutuv</title>
        <style>
          body, .email-page { margin: 0 !important; padding: 0 !important; }
          table { border-collapse: collapse; }
          img { border: 0; outline: none; text-decoration: none; }
          a { color: #1d4ed8; }
          .preheader { display: none !important; }

          /* Rendered-Markdown message body (the invitation's personal note). Trim
             the first/last block margins so the panel padding stays even, cap
             heading size, and keep links blue. */
          .email-msg > :first-child { margin-top: 0 !important; }
          .email-msg > :last-child { margin-bottom: 0 !important; }
          .email-msg p { margin: 0 0 12px; }
          .email-msg h1, .email-msg h2, .email-msg h3, .email-msg h4 { margin: 16px 0 8px; font-size: 17px; line-height: 1.35; font-weight: 700; }
          .email-msg ul, .email-msg ol { margin: 0 0 12px; padding-left: 22px; }
          .email-msg blockquote { margin: 0 0 12px; padding: 0 0 0 12px; border-left: 3px solid #cbd5e1; color: #475569; }
          .email-msg pre { overflow-x: auto; }
          .email-msg a { color: #1d4ed8; }

          @media only screen and (max-width: 620px) {
            .email-container { width: 100% !important; max-width: 100% !important; }
            .email-card { padding: 24px !important; border-radius: 12px !important; }
          }

          @media (prefers-color-scheme: dark) {
            body, .email-page, .email-page > tbody > tr > td { background: #020617 !important; }
            .email-card { background: #0f172a !important; border-color: #1e293b !important; }
            .email-wordmark { color: #bfdbfe !important; }
            .email-h1 { color: #f1f5f9 !important; }
            .email-text, .email-text * { color: #cbd5e1 !important; }
            .email-muted, .email-muted * { color: #94a3b8 !important; }
            .email-a { color: #93c5fd !important; }
            .email-pin { background: #172554 !important; border-color: #1e3a8a !important; color: #dbeafe !important; }
            .email-panel { background: #0b1220 !important; border-color: #1e293b !important; }
            .email-msg a { color: #93c5fd !important; }
            .email-msg blockquote { border-color: #334155 !important; color: #94a3b8 !important; }
            .email-divider td { border-color: #1e293b !important; }
            .email-table td { border-color: #1e293b !important; }
            .email-footer, .email-footer a { color: #94a3b8 !important; }
          }
        </style>
      </head>
      <body class="email-page" style="margin:0;padding:0;width:100%;background:#f1f5f9;">
        <span class="preheader" style="display:none;max-height:0;overflow:hidden;mso-hide:all;font-size:1px;line-height:1px;color:#f1f5f9;opacity:0;">
          {@preheader}
        </span>
        <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" class="email-page" style="background:#f1f5f9;">
          <tr>
            <td align="center" style="padding:24px 12px;">
              <table role="presentation" width="600" cellpadding="0" cellspacing="0" border="0" class="email-container" style="width:600px;max-width:600px;">
                <tr>
                  <td align="center" style="padding:8px 8px 20px;">
                    <span class="email-wordmark" style={wordmark_style()}>vutuv</span>
                  </td>
                </tr>
                <tr>
                  <td class="email-card" style="background:#ffffff;border:1px solid #e2e8f0;border-radius:16px;padding:32px;">
                    {render_slot(@inner_block)}
                  </td>
                </tr>
                <tr>
                  <td class="email-footer" style={footer_style()}>
                    <p style="margin:0 0 2px;">{operator_line()}
                      <a href={operator_url()} style="color:#475569;">{operator_url_label()}</a>
                    </p>
                    <p style="margin:0 0 2px;">{operator_address()}</p>
                  </td>
                </tr>
              </table>
            </td>
          </tr>
        </table>
      </body>
    </html>
    """
  end

  @doc "A body paragraph."
  slot(:inner_block, required: true)

  def email_p(assigns) do
    ~H"""
    <p class="email-text" style={p_style()}>{render_slot(@inner_block)}</p>
    """
  end

  @doc "A prominent heading at the top of a card."
  slot(:inner_block, required: true)

  def email_heading(assigns) do
    ~H"""
    <h1 class="email-h1" style={h1_style()}>{render_slot(@inner_block)}</h1>
    """
  end

  @doc "The big monospace PIN / one-time-code box."
  attr(:pin, :string, required: true)

  def email_pin(assigns) do
    ~H"""
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="margin:0 0 16px;">
      <tr>
        <td align="center" class="email-pin" style={pin_style()}>{@pin}</td>
      </tr>
    </table>
    """
  end

  @doc "A primary call-to-action button (a styled link)."
  attr(:href, :string, required: true)
  slot(:inner_block, required: true)

  def email_button(assigns) do
    ~H"""
    <table role="presentation" cellpadding="0" cellspacing="0" border="0" style="margin:4px 0 20px;">
      <tr>
        <td align="center" style="border-radius:8px;background:#1d4ed8;">
          <a href={@href} style={button_link_style()}>{render_slot(@inner_block)}</a>
        </td>
      </tr>
    </table>
    """
  end

  @doc "An inline link inside a paragraph or muted note."
  attr(:href, :string, required: true)
  slot(:inner_block, required: true)

  def email_link(assigns) do
    ~H"""
    <a href={@href} class="email-a" style="color:#1d4ed8;text-decoration:underline;">{render_slot(@inner_block)}</a>
    """
  end

  @doc "A boxed key/value panel; rows are `email_row/1`."
  slot(:inner_block, required: true)

  def email_panel(assigns) do
    ~H"""
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" class="email-panel" style="margin:0 0 16px;background:#f8fafc;border:1px solid #e2e8f0;border-radius:12px;">
      <tr>
        <td style="padding:6px 16px;">
          <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0">
            {render_slot(@inner_block)}
          </table>
        </td>
      </tr>
    </table>
    """
  end

  @doc """
  A quoted **Markdown** message body in a brand left-rule panel: the personal
  note a member writes in an invitation (`Vutuv.Invitations`) and the DM that
  triggered an unread-notification email. Rendered to HTML by
  `VutuvWeb.EmailMarkdown`, so links are clickable and the formatting the writer
  applied shows.

  Every member-written body we quote is Markdown, so there is no literal
  (pre-wrapped, unrendered) variant: quoting the source printed the markers
  themselves in the DM notice. The `text/plain` half of the same mail gets
  `VutuvWeb.EmailMarkdown.to_text/1`.
  """
  attr(:body, :string, required: true)

  def email_markdown(assigns) do
    assigns = assign(assigns, :html, EmailMarkdown.render(assigns.body))

    ~H"""
    <.quote_box rule="#1d4ed8">
      <div class="email-msg">{@html}</div>
    </.quote_box>
    """
  end

  @doc """
  A stranger's plain text, quoted behind a left rule.

  Unlike `email_markdown/1` this renders the characters as they were typed: no
  Markdown, no links. The one text quoted this way is a moderation report's
  note (issue #2010) — written by somebody the reader has never met and shown
  to them at the worst possible moment, so a clickable link out of it would be
  a phishing seat. HEEx escapes the text and the rule marks where the
  stranger's words start and stop; the `text/plain` half of the same mail gets
  `VutuvWeb.UserHelpers.email_quoted_text/1`. Both halves ask
  `UserHelpers.split_lines/1` where a line ends, so a break the reader's client
  honours is one this markup drew rather than one it let through.
  """
  attr(:text, :string, required: true)

  def email_quote(assigns) do
    assigns = assign(assigns, :lines, split_lines(assigns.text))

    ~H"""
    <.quote_box rule="#94a3b8">
      <%!-- A <br> per line rather than `white-space: pre-wrap`, which Outlook's
            Word engine ignores — the one place a member reads an accusation is
            the wrong place to lose the writer's line breaks. --%>
      <span :for={line <- @lines}>{line}<br /></span>
    </.quote_box>
    """
  end

  # The panel both quote blocks sit in: same chrome, different left rule. One
  # copy, so the two never disagree inside a single mail.
  attr(:rule, :string, required: true)
  slot(:inner_block, required: true)

  defp quote_box(assigns) do
    ~H"""
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" class="email-panel" style={"margin:0 0 20px;background:#f8fafc;border:1px solid #e2e8f0;border-left:4px solid #{@rule};border-radius:8px;"}>
      <tr>
        <td class="email-text" style={markdown_quote_style()}>{render_slot(@inner_block)}</td>
      </tr>
    </table>
    """
  end

  @doc "A label/value row inside an `email_panel/1`."
  attr(:label, :string, required: true)
  slot(:inner_block, required: true)

  def email_row(assigns) do
    ~H"""
    <tr>
      <td class="email-muted" style={row_label_style()}>{@label}</td>
      <td class="email-text" style={row_value_style()}>{render_slot(@inner_block)}</td>
    </tr>
    """
  end

  @doc """
  The facts an ad invoice is written from, as one panel: the period, when it
  was booked, where the invoice goes, and the money. German and unlocalised
  like the rest of the operator notices - nobody but this installation's
  operator ever receives them.

  One component rather than a copy per notice, because all three (booking,
  cancellation, withdrawal) answer the same question about money, and a
  discount row that appeared in one of them and not the others is an invoice
  written for the wrong amount. The `inner_block` is the one row each notice
  differs in: who booked, who cancelled, who withdrew.
  """
  attr(:invoice, :map, required: true)
  slot(:inner_block, required: true)

  def email_invoice_facts(assigns) do
    ~H"""
    <.email_panel>
      <.email_row label="Zeitraum">
        {@invoice.period}<span :if={@invoice.days > 1}> ({@invoice.days} Tage)</span>
      </.email_row>
      <.email_row :if={@invoice.booked_at} label="Gebucht am">{@invoice.booked_at}</.email_row>
      <.email_row label="Rechnung an">{@invoice.recipient}</.email_row>
      {render_slot(@inner_block)}
      <.email_row :if={@invoice.discount} label="Listenpreis">{@invoice.price} EUR</.email_row>
      <.email_row :if={@invoice.discount} label="Rabatt">
        −{@invoice.discount.amount} EUR (Code {@invoice.discount.code})
      </.email_row>
      <.email_row label="Netto">
        <strong>{@invoice.net} EUR</strong>
      </.email_row>
      <.email_row :if={@invoice.vat_percent > 0} label={"MwSt. (#{@invoice.vat_percent} %)"}>
        {@invoice.vat} EUR
      </.email_row>
      <.email_row :if={@invoice.vat_percent > 0} label="Brutto">{@invoice.gross} EUR</.email_row>
    </.email_panel>
    """
  end

  @doc "A bulleted list, e.g. the security-alert reasons."
  attr(:items, :list, required: true)

  def email_list(assigns) do
    # Nils are dropped here rather than by each caller: a list whose entries are
    # conditional (the moderation notice's options) is otherwise wrapped in an
    # `Enum.reject` in every locale file that renders it.
    assigns = assign(assigns, :items, Enum.reject(assigns.items, &is_nil/1))

    ~H"""
    <ul class="email-text" style={list_style()}>
      <li :for={item <- @items} style="margin:0 0 6px;">{item}</li>
    </ul>
    """
  end

  @doc """
  A titled list of linked lines — the daily report's detail sections. Each item
  is `%{text, href, muted}`: `text` is the line (linked when `href` is set, else
  plain), with `muted` appended as a dimmed suffix when present. `more` appends a
  "… und N weitere" note when the day had more rows than are listed. Generic on
  purpose: the caller resolves each entry's internal path into an absolute
  `href` before passing it here.
  """
  attr(:title, :string, required: true)
  attr(:more, :integer, default: 0)
  attr(:items, :list, required: true)

  def email_link_list(assigns) do
    ~H"""
    <.email_p><strong>{@title}</strong></.email_p>
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" class="email-panel" style="margin:0 0 16px;background:#f8fafc;border:1px solid #e2e8f0;border-radius:12px;">
      <tr>
        <td style="padding:6px 16px;">
          <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0">
            <tr :for={item <- @items}>
              <td class="email-text" style={row_value_style()}>
                <a
                  :if={item.href}
                  href={item.href}
                  class="email-a"
                  style="color:#1d4ed8;text-decoration:underline;"
                >{item.text}</a><span :if={!item.href}>{item.text}</span><span
                  :if={item.muted}
                  class="email-muted"
                  style="color:#64748b;"
                >{" " <> item.muted}</span>
              </td>
            </tr>
            <tr :if={@more > 0}>
              <td class="email-muted" style={row_label_style()}>… und {VutuvWeb.UI.delimited_count(@more)} weitere</td>
            </tr>
          </table>
        </td>
      </tr>
    </table>
    """
  end

  @doc """
  A data table with a header row, for a notice that lists records (the
  sign-up trap's weekly report is the first). Each row is `%{cells, note}`:
  one cell per column, in order, and an optional `note` printed beneath them
  across the full width in small type, for values too long to share a column
  (a user agent, the rest of a form).
  """
  attr(:columns, :list, required: true)
  attr(:rows, :list, required: true)

  def email_table(assigns) do
    ~H"""
    <table width="100%" cellpadding="0" cellspacing="0" border="0" class="email-panel email-table" style="margin:0 0 16px;background:#f8fafc;border:1px solid #e2e8f0;border-radius:12px;">
      <tr>
        <th :for={column <- @columns} align="left" class="email-muted" style={table_head_style()}>
          {column}
        </th>
      </tr>
      <%= for row <- @rows do %>
        <tr>
          <td :for={cell <- row.cells} class="email-text" style={table_cell_style()}>{cell}</td>
        </tr>
        <tr :if={row.note}>
          <td colspan={length(@columns)} class="email-muted" style={table_note_style()}>
            {row.note}
          </td>
        </tr>
      <% end %>
    </table>
    """
  end

  @doc "A hairline divider."
  def email_divider(assigns) do
    ~H"""
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" class="email-divider" style="margin:8px 0 20px;">
      <tr>
        <td style="border-top:1px solid #e2e8f0;font-size:0;line-height:0;height:1px;">&nbsp;</td>
      </tr>
    </table>
    """
  end

  @doc "Small print (the PS / unsubscribe lines)."
  slot(:inner_block, required: true)

  def email_muted(assigns) do
    ~H"""
    <p class="email-muted" style={muted_style()}>{render_slot(@inner_block)}</p>
    """
  end

  @doc "The localized closing signature (mirrors `_signature_<locale>.text.eex`)."
  attr(:locale, :string, default: "en")

  def email_signature(assigns) do
    ~H"""
    <p class="email-text" style={signature_style()}>
      {signature_line1(@locale)}<br />{signature_line2(@locale)}
    </p>
    """
  end

  defp signature_line1("de"), do: "Viele Grüße"
  defp signature_line1("fr"), do: "Cordialement"
  defp signature_line1("it"), do: "Cordiali saluti"
  defp signature_line1(_), do: "Regards"
  defp signature_line2("de"), do: "Ihr vutuv Team"
  defp signature_line2("fr"), do: "L'équipe vutuv"
  defp signature_line2("it"), do: "Il team di vutuv"
  defp signature_line2(_), do: "The vutuv team"

  @doc """
  The localized "switch these notification emails off here" footnote shared by
  every opt-out notification body (new follower, endorsement, unread messages).
  Wraps the tokenized one-click `unsubscribe_url` in an `email_muted`/`email_link`.
  """
  attr(:locale, :string, default: "en")
  attr(:unsubscribe_url, :string, required: true)

  def email_unsubscribe_note(%{locale: "de"} = assigns) do
    ~H"""
    <.email_muted>
      Diese Benachrichtigungs-E-Mails können Sie
      <.email_link href={@unsubscribe_url}>hier abschalten</.email_link>.
    </.email_muted>
    """
  end

  def email_unsubscribe_note(%{locale: "fr"} = assigns) do
    ~H"""
    <.email_muted>
      Vous pouvez désactiver ces e-mails de notification
      <.email_link href={@unsubscribe_url}>ici</.email_link>.
    </.email_muted>
    """
  end

  def email_unsubscribe_note(%{locale: "it"} = assigns) do
    ~H"""
    <.email_muted>
      Queste e-mail di notifica puoi
      <.email_link href={@unsubscribe_url}>disattivarle qui</.email_link>.
    </.email_muted>
    """
  end

  def email_unsubscribe_note(assigns) do
    ~H"""
    <.email_muted>
      You can switch these notification emails off
      <.email_link href={@unsubscribe_url}>here</.email_link>.
    </.email_muted>
    """
  end

  @doc """
  The footer's "who runs this" sentence, shared with `_footer.text.eex`. It is
  translated in the process locale, which the emailer sets to the recipient's
  while it renders both bodies.
  """
  def operator_line,
    do: gettext("vutuv is a service provided by %{operator}.", operator: operator_name())

  # The operator credit in the footer follows the per-installation config
  # (see the "Operator identity" block in config/config.exs).
  defp operator_name, do: Application.fetch_env!(:vutuv, :operator_name)
  defp operator_url, do: Application.fetch_env!(:vutuv, :operator_url)
  defp operator_address, do: Application.fetch_env!(:vutuv, :operator_address)

  # The visible link text: the URL without its scheme ("wintermeyer-consulting.de").
  defp operator_url_label, do: String.replace(operator_url(), ~r{^https?://}, "")

  # Style strings, built here (where the @font/@mono module attributes work) and
  # called from the templates as `style={p_style()}` etc.
  defp wordmark_style,
    do: "font-family:#{@font};font-size:26px;font-weight:800;letter-spacing:-0.5px;color:#1d4ed8;"

  defp footer_style,
    do: "padding:20px 16px 4px;font-family:#{@font};font-size:12px;line-height:1.6;color:#475569;"

  defp p_style,
    do: "margin:0 0 16px;font-family:#{@font};font-size:16px;line-height:1.6;color:#334155;"

  defp h1_style,
    do:
      "margin:0 0 16px;font-family:#{@font};font-size:20px;line-height:1.4;font-weight:700;color:#0f172a;"

  defp pin_style,
    do:
      "padding:18px;background:#eff6ff;border:1px solid #dbeafe;border-radius:12px;font-family:#{@mono};font-size:30px;font-weight:700;letter-spacing:8px;color:#1e3a8a;"

  defp button_link_style,
    do:
      "display:inline-block;padding:12px 26px;font-family:#{@font};font-size:15px;font-weight:600;color:#ffffff;text-decoration:none;border-radius:8px;"

  defp row_label_style,
    do:
      "padding:6px 14px 6px 0;font-family:#{@font};font-size:14px;color:#64748b;vertical-align:top;"

  defp row_value_style,
    do: "padding:6px 0;font-family:#{@font};font-size:14px;color:#334155;word-break:break-word;"

  defp table_head_style,
    do: "padding:10px 8px 6px;font-family:#{@font};font-size:12px;font-weight:600;color:#64748b;"

  defp table_cell_style,
    do:
      "padding:8px 8px 2px;border-top:1px solid #e2e8f0;font-family:#{@font};font-size:13px;color:#334155;vertical-align:top;word-break:break-word;"

  defp table_note_style,
    do:
      "padding:0 8px 8px;font-family:#{@font};font-size:12px;line-height:1.5;color:#64748b;word-break:break-word;"

  # No `white-space: pre-wrap` — the rendered Markdown is block HTML that
  # manages its own line breaks and spacing.
  defp markdown_quote_style,
    do:
      "padding:14px 18px;font-family:#{@font};font-size:15px;line-height:1.6;color:#334155;word-break:break-word;"

  defp list_style,
    do:
      "margin:0 0 16px;padding-left:20px;font-family:#{@font};font-size:16px;line-height:1.6;color:#334155;"

  defp muted_style,
    do: "margin:0 0 16px;font-family:#{@font};font-size:13px;line-height:1.5;color:#64748b;"

  defp signature_style,
    do: "margin:24px 0 0;font-family:#{@font};font-size:16px;line-height:1.6;color:#334155;"

  embed_templates("../templates/email_body/*.html")
end
