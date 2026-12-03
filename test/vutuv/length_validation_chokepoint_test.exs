defmodule Vutuv.LengthValidationChokepointTest do
  @moduledoc """
  Every `validate_length/3` in `lib/` must be `Vutuv.LengthValidation`'s, which
  counts codepoints like `varchar(n)` does. Ecto's own version counts
  graphemes, so a value of decomposed umlauts or emoji sequences passed it and
  raised 22001 on the write (a member's tagline hit the error page).
  """
  use ExUnit.Case, async: true

  @own_file "lib/vutuv/length_validation.ex"

  defp sources do
    "lib/**/*.ex"
    |> Path.wildcard()
    |> Enum.reject(&(&1 == @own_file))
    |> Enum.map(&{&1, File.read!(&1)})
  end

  test "nothing calls Ecto.Changeset.validate_length directly" do
    offenders =
      for {path, src} <- sources(), src =~ "Ecto.Changeset.validate_length", do: path

    assert offenders == []
  end

  test "no module that calls validate_length imports Ecto's version" do
    offenders =
      for {path, src} <- sources(),
          src =~ ~r/\|>\s*validate_length\(|^\s*validate_length\(/m,
          src =~ ~r/^\s*import Ecto\.Changeset\s*$/m or
            src =~ ~r/import Ecto\.Changeset,\s*only:[^\]]*validate_length/,
          do: path

    assert offenders == []
  end
end
