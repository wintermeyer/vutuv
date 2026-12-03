defmodule Vutuv.LengthValidation do
  @moduledoc """
  `validate_length/3` that counts what Postgres counts.

  `Ecto.Changeset.validate_length/3` counts graphemes by default, while a
  `varchar(n)` column counts codepoints. One grapheme can be several
  codepoints: a decomposed umlaut ("a" plus a combining diaeresis, the usual
  shape of text pasted on a Mac) is two, a family emoji is five. Such a value
  passed a `max: 255` check and raised 22001 on the write, so a member saw the
  error page instead of a field error.

  `use VutuvWeb, :model` imports this in place of Ecto's version, so every
  schema counts codepoints unless a call names its own `:count` (the fediverse
  URI caps count `:bytes`). The error messages are Ecto's, unchanged.
  `test/vutuv/length_validation_chokepoint_test.exs` fails the build on a call
  that bypasses it.
  """

  def validate_length(changeset, field, opts) do
    Ecto.Changeset.validate_length(changeset, field, Keyword.put_new(opts, :count, :codepoints))
  end
end
