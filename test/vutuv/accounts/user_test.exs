defmodule Vutuv.Accounts.UserTest do
  use Vutuv.DataCase, async: true
  alias Vutuv.Accounts.User

  @valid_attrs %{"first_name" => "first_name"}
  @invalid_email_attrs %{
    "first_name" => "first_name",
    "emails" => %{"0" => %{"value" => "invalid email"}}
  }

  test "changeset with valid attributes" do
    changeset = User.changeset(%User{}, @valid_attrs)
    assert changeset.valid?
  end

  # A name typed with a stray space ended up in the vCard ("FN:  Setti    Probe")
  # and in every mail's To: header; the prod copy had 268 padded first names.
  test "changeset trims the name fields and the headline" do
    changeset =
      User.changeset(%User{}, %{
        "first_name" => "  Setti  ",
        "last_name" => " Probe",
        "nickname" => "   ",
        "headline" => " Kochen und Laufen "
      })

    assert changeset.valid?
    assert Ecto.Changeset.get_change(changeset, :first_name) == "Setti"
    assert Ecto.Changeset.get_change(changeset, :last_name) == "Probe"
    assert Ecto.Changeset.get_field(changeset, :nickname) == nil
    assert Ecto.Changeset.get_change(changeset, :headline) == "Kochen und Laufen"
  end

  # A tagline pasted on a Mac often arrives with decomposed umlauts ("a" plus a
  # combining diaeresis). validate_length counted graphemes while varchar(255)
  # counts codepoints, so a 252-character tagline passed the check and the
  # update raised 22001: a member saw the error page instead of a field error.
  describe "tagline length against the varchar(255) column" do
    test "a decomposed tagline at the cap is composed and saved" do
      user = insert(:user)
      headline = String.duplicate(String.normalize("Geschäftsführer ", :nfd), 20)
      headline = headline |> String.slice(0, 255) |> String.trim()
      assert length(String.codepoints(headline)) > 255

      assert {:ok, saved} = Repo.update(User.changeset(user, %{"headline" => headline}))
      assert saved.headline == String.normalize(headline, :nfc)
      assert String.length(saved.headline) == String.length(headline)
    end

    test "a tagline of emoji sequences over the cap is refused, not raised" do
      # Each family emoji is one grapheme and five codepoints.
      headline = String.duplicate("👨‍👩‍👧", 60)
      assert String.length(headline) == 60

      changeset = User.changeset(insert(:user), %{"headline" => headline})
      refute changeset.valid?
      assert {"should be at most %{count} character(s)", _} = changeset.errors[:headline]
    end
  end

  test "changeset ignores email params (emails change only via the PIN flow)" do
    changeset = User.changeset(%User{}, @invalid_email_attrs)
    assert changeset.valid?
    refute Ecto.Changeset.get_change(changeset, :emails)
  end

  test "registration_changeset casts and validates the initial email" do
    changeset = User.registration_changeset(%User{}, @invalid_email_attrs)
    refute changeset.valid?
  end

  # Sign-up proves exactly one address, the one the PIN is mailed to. A second
  # entry in the same POST would be stored as an unverified login identity for
  # this account: its real owner could then never register it, and their own
  # login would resolve here. Every further address goes through the
  # PIN-verified /settings/emails flow instead.
  test "registration_changeset refuses a second email address" do
    changeset =
      User.registration_changeset(%User{}, %{
        "first_name" => "first_name",
        "tag_list" => "elixir, phoenix, ecto",
        "emails" => %{
          "0" => %{"value" => "mine@example.com"},
          "1" => %{"value" => "someone.else@example.com"}
        }
      })

    refute changeset.valid?
    assert %{emails: [_]} = errors_on(changeset)
  end

  # The same shape as a list, which is what Ecto hands `cast_assoc/3` once the
  # index-keyed map has been normalized — and what a JSON client would send.
  test "registration_changeset refuses a second email given as a list" do
    changeset =
      User.registration_changeset(%User{}, %{
        "first_name" => "first_name",
        "tag_list" => "elixir, phoenix, ecto",
        "emails" => [%{"value" => "mine@example.com"}, %{"value" => "other@example.com"}]
      })

    refute changeset.valid?
    assert %{emails: [_]} = errors_on(changeset)
  end

  test "rejects a locale longer than its varchar(255) column" do
    changeset =
      User.changeset(%User{}, %{
        "first_name" => "first_name",
        "locale" => String.duplicate("a", 300)
      })

    refute changeset.valid?
    assert %{locale: [_]} = errors_on(changeset)
  end

  describe "post-display preferences" do
    test "post_prefs/1 returns the logged-out defaults for a nil viewer" do
      assert User.post_prefs(nil) == %{
               lines_desktop: 6,
               lines_mobile: 8,
               hyphenate_desktop: false,
               hyphenate_mobile: true
             }
    end

    test "post_prefs/1 resolves a fresh (all-nil) account to the shipped defaults" do
      assert User.post_prefs(%User{}) == User.post_prefs_defaults()
    end

    test "post_prefs/1 keeps an explicit 0 as no-truncation while nil inherits" do
      prefs = User.post_prefs(%User{post_lines_desktop: 0, post_lines_mobile: nil})
      assert prefs.lines_desktop == 0
      assert prefs.lines_mobile == 8
    end

    test "post_prefs/1 reads the stored per-breakpoint values" do
      user = %User{
        post_lines_desktop: 4,
        post_lines_mobile: 0,
        post_hyphenate_desktop: true,
        post_hyphenate_mobile: false
      }

      assert User.post_prefs(user) == %{
               lines_desktop: 4,
               lines_mobile: 0,
               hyphenate_desktop: true,
               hyphenate_mobile: false
             }
    end

    test "changeset accepts a valid line count and the hyphenation switches" do
      changeset =
        User.changeset(%User{}, %{
          "first_name" => "first_name",
          "post_lines_desktop" => "10",
          "post_lines_mobile" => "0",
          "post_hyphenate_desktop" => "true",
          "post_hyphenate_mobile" => "false"
        })

      assert changeset.valid?
    end

    test "changeset rejects a negative line count" do
      changeset =
        User.changeset(%User{}, %{"first_name" => "first_name", "post_lines_desktop" => "-1"})

      refute changeset.valid?
      assert %{post_lines_desktop: [_]} = errors_on(changeset)
    end

    test "changeset rejects a line count above the cap" do
      changeset =
        User.changeset(%User{}, %{
          "first_name" => "first_name",
          "post_lines_mobile" => Integer.to_string(User.post_lines_max() + 1)
        })

      refute changeset.valid?
      assert %{post_lines_mobile: [_]} = errors_on(changeset)
    end

    test "changeset accepts 0 as a valid line count (no truncation)" do
      changeset =
        User.changeset(%User{first_name: "first_name"}, %{"post_lines_desktop" => "0"})

      assert changeset.valid?
      assert Ecto.Changeset.get_field(changeset, :post_lines_desktop) == 0
    end
  end

  describe "birthdate" do
    defp birthdate_changeset(birthdate) do
      User.changeset(%User{}, %{"first_name" => "first_name", "birthdate" => birthdate})
    end

    test "accepts a normal past date" do
      assert birthdate_changeset(~D[1990-05-15]).valid?
    end

    test "accepts no birthdate at all" do
      assert User.changeset(%User{}, %{"first_name" => "first_name"}).valid?
    end

    test "rejects a date in the future" do
      future = Date.add(Vutuv.BerlinTime.today(), 1)
      changeset = birthdate_changeset(future)

      refute changeset.valid?
      assert %{birthdate: [_]} = errors_on(changeset)
    end

    test "rejects an implausibly old date (more than 120 years ago)" do
      changeset = birthdate_changeset(~D[1800-01-01])

      refute changeset.valid?
      assert %{birthdate: [_]} = errors_on(changeset)
    end

    test "still nils out the 1900-01-01 \"unset\" sentinel without erroring" do
      changeset = birthdate_changeset(~D[1900-01-01])

      assert changeset.valid?
      assert Ecto.Changeset.get_field(changeset, :birthdate) == nil
    end
  end

  describe "birthdate_visibility" do
    test "defaults to \"full\" so a new member's birthday stays as public as before" do
      assert %User{}.birthdate_visibility == "full"
    end

    test "the changeset accepts every valid granularity" do
      for value <- User.birthdate_visibilities() do
        changeset =
          User.changeset(%User{}, %{"first_name" => "first_name", "birthdate_visibility" => value})

        assert changeset.valid?, "expected #{inspect(value)} to be a valid birthdate_visibility"
      end
    end

    test "the changeset rejects an unknown granularity" do
      changeset =
        User.changeset(%User{}, %{"first_name" => "first_name", "birthdate_visibility" => "nope"})

      refute changeset.valid?
      assert %{birthdate_visibility: [_]} = errors_on(changeset)
    end

    test "every offered value has a label" do
      for value <- User.birthdate_visibilities() do
        assert User.birthdate_visibility_label(value)
      end
    end
  end

  describe "birthdate_mode/1" do
    test ":none whenever there is no birthday, regardless of the setting" do
      for value <- User.birthdate_visibilities() do
        assert User.birthdate_mode(%User{birthdate: nil, birthdate_visibility: value}) == :none
      end
    end

    test "maps the setting to a display mode when a birthday is set" do
      born = ~D[1990-05-15]
      assert User.birthdate_mode(%User{birthdate: born, birthdate_visibility: "full"}) == :full
      assert User.birthdate_mode(%User{birthdate: born, birthdate_visibility: "age"}) == :age

      assert User.birthdate_mode(%User{birthdate: born, birthdate_visibility: "day_month"}) ==
               :day_month

      assert User.birthdate_mode(%User{birthdate: born, birthdate_visibility: "hidden"}) == :none
    end

    test "a nil/legacy setting falls back to :full (the historical public view)" do
      assert User.birthdate_mode(%User{birthdate: ~D[1990-05-15], birthdate_visibility: nil}) ==
               :full
    end
  end

  describe "identity verification revocation" do
    # A member an admin has already verified (their physical ID was checked
    # against this name and birthday).
    defp verified_user do
      %User{
        identity_verified?: true,
        first_name: "Erika",
        last_name: "Mustermann",
        birthdate: ~D[1980-01-01]
      }
    end

    test "changing the first name revokes the verification" do
      changeset = User.changeset(verified_user(), %{"first_name" => "Imposter"})
      assert Ecto.Changeset.get_change(changeset, :identity_verified?) == false
    end

    test "changing the last name revokes the verification" do
      changeset = User.changeset(verified_user(), %{"last_name" => "Other"})
      assert Ecto.Changeset.get_change(changeset, :identity_verified?) == false
    end

    test "changing the middle name revokes the verification" do
      changeset = User.changeset(verified_user(), %{"middle_name" => "Zweitname"})
      assert Ecto.Changeset.get_change(changeset, :identity_verified?) == false
    end

    test "changing the birthday revokes the verification" do
      changeset = User.changeset(verified_user(), %{"birthdate" => ~D[1990-12-31]})
      assert Ecto.Changeset.get_change(changeset, :identity_verified?) == false
    end

    test "changing the nickname revokes the verification" do
      changeset = User.changeset(verified_user(), %{"nickname" => "Eri"})
      assert Ecto.Changeset.get_change(changeset, :identity_verified?) == false
    end

    test "adding an honorific title revokes the verification" do
      changeset = User.changeset(verified_user(), %{"honorific_prefix" => "Dr."})
      assert Ecto.Changeset.get_change(changeset, :identity_verified?) == false
    end

    test "changing the salutation keeps the verification" do
      # The inverse of what its predecessor asserted, and deliberately so: this
      # used to be a `gender` field on the identity list, so answering "how do
      # you want to be addressed" cost a member their badge. A salutation is a
      # preference, not a claim an ID card could confirm or refute.
      changeset = User.changeset(verified_user(), %{"salutation" => "ms"})
      refute Ecto.Changeset.get_change(changeset, :identity_verified?)
    end

    test "changing the gender keeps the verification" do
      # Same reasoning as the salutation above, and it has to be asserted
      # separately because this field really is called `gender` again — the name
      # is the whole reason someone would put it back on the identity list. An
      # admin's ID check is evidence about who a member is; a voluntary answer
      # kept for the membership statistic is not that claim, and a badge that
      # dropped when a member corrected it would teach them to leave it wrong.
      changeset = User.changeset(verified_user(), %{"gender" => "diverse"})
      refute Ecto.Changeset.get_change(changeset, :identity_verified?)
    end

    test "editing a non-identity field (headline) keeps the verification" do
      changeset = User.changeset(verified_user(), %{"headline" => "Now hiring"})
      refute Ecto.Changeset.get_change(changeset, :identity_verified?)
    end

    test "resubmitting the same name and birthday keeps the verification" do
      changeset =
        User.changeset(verified_user(), %{
          "first_name" => "Erika",
          "last_name" => "Mustermann",
          "birthdate" => ~D[1980-01-01]
        })

      refute Ecto.Changeset.get_change(changeset, :identity_verified?)
    end

    test "an unverified member never gets a spurious verification change" do
      unverified = %User{identity_verified?: false, first_name: "Erika"}
      changeset = User.changeset(unverified, %{"first_name" => "Imposter"})
      refute Ecto.Changeset.get_change(changeset, :identity_verified?)
    end
  end

  describe "employment status (issue #870)" do
    defp employment_changeset(status) do
      User.changeset(%User{}, %{"first_name" => "first_name", "employment_status" => status})
    end

    test "accepts open and looking" do
      assert employment_changeset("open").valid?
      assert Ecto.Changeset.get_field(employment_changeset("open"), :employment_status) == "open"

      assert employment_changeset("looking").valid?
    end

    test "the blank \"not open to work\" choice folds back to nil" do
      changeset = employment_changeset("")

      assert changeset.valid?
      assert Ecto.Changeset.get_field(changeset, :employment_status) == nil
    end

    test "accepts no employment status at all" do
      assert User.changeset(%User{}, %{"first_name" => "first_name"}).valid?
    end

    test "rejects an unknown value" do
      changeset = employment_changeset("freelancing")

      refute changeset.valid?
      assert %{employment_status: [_]} = errors_on(changeset)
    end

    test "clearing a previously set status back to \"not open\" saves nil" do
      user = %User{first_name: "first_name", employment_status: "looking"}
      changeset = User.changeset(user, %{"employment_status" => ""})

      assert changeset.valid?
      assert Ecto.Changeset.get_field(changeset, :employment_status) == nil
    end

    test "employment_status_label/1 translates the known values and nils the rest" do
      assert User.employment_status_label("open") == "Open to offers"
      assert User.employment_status_label("looking") == "Looking for a job"
      assert User.employment_status_label(nil) == nil
      assert User.employment_status_label("bogus") == nil
    end
  end

  describe "employment-status visibility (issue #928)" do
    # Since 2026-09-03. The column is only read once a status is set, and
    # somebody who has just said they are open to offers is not helped by
    # hiding that from everyone who is not signed in.
    test "defaults to everyone" do
      assert %User{}.employment_status_visibility == "everyone"
    end

    test "accepts the three visibility values" do
      for visibility <- ~w(everyone members hidden) do
        changeset =
          User.changeset(%User{}, %{
            "first_name" => "first_name",
            "employment_status_visibility" => visibility
          })

        assert changeset.valid?
      end
    end

    test "rejects an unknown visibility value" do
      changeset =
        User.changeset(%User{}, %{
          "first_name" => "first_name",
          "employment_status_visibility" => "boss_only"
        })

      refute changeset.valid?
      assert %{employment_status_visibility: [_]} = errors_on(changeset)
    end

    test "employment_status_visible?/2 gates on the status being set" do
      refute User.employment_status_visible?(%User{employment_status: nil}, %User{})

      refute User.employment_status_visible?(
               %User{employment_status: nil, employment_status_visibility: "everyone"},
               %User{}
             )
    end

    test "\"everyone\" shows to a logged-out viewer and a member alike" do
      user = %User{employment_status: "looking", employment_status_visibility: "everyone"}

      assert User.employment_status_visible?(user, nil)
      assert User.employment_status_visible?(user, %User{})
    end

    test "\"members\" shows only to a signed-in viewer" do
      user = %User{employment_status: "looking", employment_status_visibility: "members"}

      refute User.employment_status_visible?(user, nil)
      assert User.employment_status_visible?(user, %User{})
    end

    test "\"hidden\" shows to nobody, viewer or not" do
      user = %User{employment_status: "looking", employment_status_visibility: "hidden"}

      refute User.employment_status_visible?(user, nil)
      refute User.employment_status_visible?(user, %User{})
    end

    test "a nil/legacy visibility falls back to the members rule" do
      user = %User{employment_status: "open", employment_status_visibility: nil}

      refute User.employment_status_visible?(user, nil)
      assert User.employment_status_visible?(user, %User{})
    end

    test "visibility_label/1 translates each choice and nils the rest" do
      assert User.visibility_label("everyone") =~ "Everyone"
      assert User.visibility_label("members") =~ "members"
      assert User.visibility_label("hidden") =~ "No one"
      assert User.visibility_label("bogus") == nil
    end
  end

  describe "preferred workplace (issue #928)" do
    # Since 2026-09-03, for the reason the visibility default above gives.
    test "defaults to all three" do
      assert %User{}.desired_workplace_types == ~w(onsite hybrid remote)
    end

    test "registration keeps the default instead of clearing it" do
      changeset = User.registration_changeset(%User{}, @valid_attrs)

      assert Ecto.Changeset.get_field(changeset, :desired_workplace_types) ==
               User.workplace_type_values()
    end

    # A stored member, because this is the case a guard on "is the row stored"
    # cannot see: nearly every member's status is blank, so a clearing rule
    # keyed on that value fires on every save — a nickname, a locale, a
    # LinkedIn import — and takes the default with it on the way past.
    test "an unrelated save leaves a stored member's preference alone" do
      user = insert(:user)

      changeset = User.changeset(user, %{"nickname" => "nick"})

      assert Ecto.Changeset.get_field(changeset, :desired_workplace_types) ==
               User.workplace_type_values()

      refute Ecto.Changeset.get_change(changeset, :desired_workplace_types)
    end

    test "the preference is cleared once the status goes blank" do
      user = %User{employment_status: "looking", desired_workplace_types: ["remote"]}

      changeset = User.changeset(user, %{"employment_status" => ""})

      assert Ecto.Changeset.get_field(changeset, :desired_workplace_types) == []
    end

    # A preference ticked with no status to carry it is dropped too, so the
    # column never holds an answer the profile has no way to show.
    test "a preference submitted without a status is dropped" do
      changeset = User.changeset(%User{}, %{"desired_workplace_types" => ["remote"]})

      assert Ecto.Changeset.get_field(changeset, :desired_workplace_types) == []
    end
  end

  describe "salary expectation (issue #928)" do
    defp salary_changeset(attrs) do
      User.changeset(%User{}, Map.merge(%{"first_name" => "first_name"}, attrs))
    end

    test "defaults: currency EUR, period year, visibility hidden, amount nil" do
      user = %User{}
      assert user.desired_salary_min == nil
      assert user.desired_salary_currency == "EUR"
      assert user.desired_salary_period == "year"
      assert user.desired_salary_visibility == "hidden"
    end

    test "accepts a positive amount with a whitelisted currency, period and visibility" do
      changeset =
        salary_changeset(%{
          "desired_salary_min" => "60000",
          "desired_salary_currency" => "CHF",
          "desired_salary_period" => "month",
          "desired_salary_visibility" => "members"
        })

      assert changeset.valid?
      assert Ecto.Changeset.get_field(changeset, :desired_salary_min) == 60_000
    end

    test "rejects a zero or negative amount" do
      refute salary_changeset(%{"desired_salary_min" => "0"}).valid?
      refute salary_changeset(%{"desired_salary_min" => "-100"}).valid?

      assert %{desired_salary_min: [_]} =
               errors_on(salary_changeset(%{"desired_salary_min" => "0"}))
    end

    test "rejects an amount that would overflow the int4 column (22003) as a field error" do
      refute salary_changeset(%{"desired_salary_min" => "9999999999"}).valid?

      assert %{desired_salary_min: [_]} =
               errors_on(salary_changeset(%{"desired_salary_min" => "9999999999"}))
    end

    test "an empty amount clears it (stores nil), still valid" do
      user = %User{first_name: "first_name", desired_salary_min: 50_000}
      changeset = User.changeset(user, %{"desired_salary_min" => ""})

      assert changeset.valid?
      assert Ecto.Changeset.get_field(changeset, :desired_salary_min) == nil
    end

    test "rejects a non-whitelisted currency or period" do
      refute salary_changeset(%{"desired_salary_currency" => "BTC"}).valid?
      refute salary_changeset(%{"desired_salary_period" => "fortnight"}).valid?
    end

    test "rejects an unknown visibility value" do
      refute salary_changeset(%{"desired_salary_visibility" => "recruiters"}).valid?
    end

    test "desired_salary_visible?/2 follows the shared visibility rule and needs an amount" do
      # No amount set: never visible, whatever the visibility.
      refute User.desired_salary_visible?(
               %User{desired_salary_min: nil, desired_salary_visibility: "everyone"},
               %User{}
             )

      everyone = %User{desired_salary_min: 60_000, desired_salary_visibility: "everyone"}
      assert User.desired_salary_visible?(everyone, nil)
      assert User.desired_salary_visible?(everyone, %User{})

      members = %User{desired_salary_min: 60_000, desired_salary_visibility: "members"}
      refute User.desired_salary_visible?(members, nil)
      assert User.desired_salary_visible?(members, %User{})

      hidden = %User{desired_salary_min: 60_000, desired_salary_visibility: "hidden"}
      refute User.desired_salary_visible?(hidden, nil)
      refute User.desired_salary_visible?(hidden, %User{})
    end

    test "desired_salary_period_label/1 and currency_symbol/1 map known values" do
      assert User.desired_salary_period_label("year") == "year"
      assert User.desired_salary_period_label("month") == "month"
      assert User.desired_salary_currency_symbol("EUR") == "€"
      assert User.desired_salary_currency_symbol("USD") == "$"
      # Unknown values fall back to the raw code / string.
      assert User.desired_salary_currency_symbol("SEK") == "SEK"
      assert User.desired_salary_period_label("decade") == "decade"
    end

    test "desired_salary_agent_line/1 builds the one-line summary with the code and raw amount" do
      line =
        User.desired_salary_agent_line(%{min: 60_000, currency: "EUR", period: "year"})

      assert line =~ "60000"
      assert line =~ "EUR"
      assert line =~ "year"
    end
  end

  describe "tag list" do
    defp tag_list_changeset(tag_list) do
      User.changeset(%User{}, %{"first_name" => "first_name", "tag_list" => tag_list})
    end

    # The virtual `tag_list` is not validated on the changeset: it is split into
    # real tags after the row commits (Accounts.register_user/3), on both commas
    # and spaces, so any string is accepted here. A run of words is no longer an
    # error, it just becomes several tags. See tags_test.exs / page_controller_test.exs.
    test "accepts a comma-separated list" do
      assert tag_list_changeset("Elixir, Cooking, Go").valid?
    end

    test "accepts a run of space-separated words" do
      assert tag_list_changeset("JavaScript Go Hunde").valid?
    end

    test "accepts no tags at all" do
      assert User.changeset(%User{}, %{"first_name" => "first_name"}).valid?
    end
  end

  describe "also_known_as (Fediverse migration, issue #986)" do
    defp aka_changeset(input) do
      User.changeset(%User{}, %{"first_name" => "first_name", "also_known_as_input" => input})
    end

    test "splits a textarea into a trimmed, de-duplicated actor-URI list" do
      changeset =
        aka_changeset("""
          https://mastodon.social/users/alice
          https://fosstodon.org/users/alice
          https://mastodon.social/users/alice
        """)

      assert changeset.valid?

      assert Ecto.Changeset.get_change(changeset, :also_known_as) == [
               "https://mastodon.social/users/alice",
               "https://fosstodon.org/users/alice"
             ]
    end

    test "an empty textarea leaves the list empty" do
      changeset = aka_changeset("")
      assert changeset.valid?
      assert Ecto.Changeset.get_field(changeset, :also_known_as) == []
    end

    test "clearing the textarea removes an existing list" do
      user = %User{also_known_as: ["https://mastodon.social/users/alice"]}

      changeset =
        User.changeset(user, %{"first_name" => "first_name", "also_known_as_input" => ""})

      assert changeset.valid?
      assert Ecto.Changeset.get_change(changeset, :also_known_as) == []
    end

    test "rejects a non-https entry" do
      changeset = aka_changeset("http://mastodon.social/users/alice")
      refute changeset.valid?
      assert %{also_known_as_input: [_]} = errors_on(changeset)
    end

    test "rejects an entry that is not a URL at all" do
      changeset = aka_changeset("@alice@mastodon.social")
      refute changeset.valid?
    end

    test "rejects more than the allowed number of accounts" do
      too_many =
        1..(User.max_also_known_as() + 1)
        |> Enum.map_join("\n", &"https://mastodon.social/users/alice#{&1}")

      refute aka_changeset(too_many).valid?
    end

    test "an untouched form never clears an existing list" do
      user = %User{also_known_as: ["https://mastodon.social/users/alice"]}
      changeset = User.changeset(user, %{"first_name" => "first_name"})

      assert changeset.valid?
      refute Ecto.Changeset.get_change(changeset, :also_known_as)
    end
  end
end
