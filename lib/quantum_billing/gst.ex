defmodule QuantumBilling.GST do
  @moduledoc """
  Format rules for Indian GST identifiers.

  A GSTIN is 15 characters: state code (2), PAN (10), entity number, `Z` and a
  checksum, so `pan_from_gstin/1` can cross-check the PAN field.
  """

  import Ecto.Changeset

  # Five letters, four digits, one letter.
  @pan_format ~r/^[A-Z]{5}\d{4}[A-Z]$/

  # State code, PAN, entity number, literal Z, checksum.
  @gstin_format ~r/^\d{2}[A-Z]{5}\d{4}[A-Z][A-Z\d]Z[A-Z\d]$/

  # GSTIN checksum alphabet: the character's position is its value (0-35).
  @checksum_chars ~c"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"
  @checksum_values @checksum_chars |> Enum.with_index() |> Map.new()

  @doc """
  The PAN inside a GSTIN (`"27AABCA1234A1ZJ"` gives `"AABCA1234A"`), or `nil` if malformed.
  """
  def pan_from_gstin(gstin) when is_binary(gstin) do
    if Regex.match?(@gstin_format, gstin), do: binary_part(gstin, 2, 10)
  end

  def pan_from_gstin(_gstin), do: nil

  @doc """
  True when `gstin` is well-formed and its last character is the correct
  checksum. This is offline: it does not say the registration is active.
  """
  def valid_gstin?(gstin) when is_binary(gstin) do
    Regex.match?(@gstin_format, gstin) and checksum_ok?(gstin)
  end

  def valid_gstin?(_gstin), do: false

  @doc """
  The checksum character for the first 14 characters of a GSTIN (the
  mod-36 algorithm), e.g. `checksum_char("27AAPFU0939F1Z")` gives `"V"`.

  Lower-case letters count as upper-case. Gives `nil` for anything shorter
  than 14 characters, or with a character other than a letter or digit in
  those 14, rather than raising.
  """
  @spec checksum_char(term()) :: String.t() | nil
  def checksum_char(<<body::binary-size(14), _rest::binary>>) do
    body
    |> :binary.bin_to_list()
    |> Enum.with_index()
    |> Enum.reduce_while(0, fn {byte, index}, sum ->
      case Map.fetch(@checksum_values, ascii_upcase(byte)) do
        {:ok, value} ->
          product = value * if(rem(index, 2) == 0, do: 1, else: 2)
          {:cont, sum + div(product, 36) + rem(product, 36)}

        :error ->
          {:halt, nil}
      end
    end)
    |> checksum_for_sum()
  end

  def checksum_char(_gstin), do: nil

  defp checksum_for_sum(nil), do: nil
  defp checksum_for_sum(sum), do: <<Enum.at(@checksum_chars, rem(36 - rem(sum, 36), 36))>>

  defp ascii_upcase(byte) when byte in ?a..?z, do: byte - (?a - ?A)
  defp ascii_upcase(byte), do: byte

  defp checksum_ok?(gstin), do: checksum_char(gstin) == binary_part(gstin, 14, 1)

  @doc """
  The two-digit code in a state label (`"Maharashtra (27)"` gives `"27"`), or `nil`.
  """
  def state_code(state) when is_binary(state) do
    case Regex.run(~r/\((\d{2})\)$/, state) do
      [_match, code] -> code
      _no_code -> nil
    end
  end

  def state_code(_state), do: nil

  @doc """
  Validates `field` as a GSTIN, upcasing it first so lower-case input is
  accepted rather than rejected on a technicality.
  """
  def validate_gstin(changeset, field, opts \\ []) do
    message = Keyword.get(opts, :message, "is not a valid GSTIN")

    changeset
    |> update_change(field, &upcase/1)
    |> validate_format(field, @gstin_format, message: message)
    |> validate_gstin_checksum(field)
  end

  # Only reached for well-formed values: a format error is reported on its own.
  defp validate_gstin_checksum(%{errors: errors} = changeset, field) do
    value = get_change(changeset, field)

    if is_binary(value) and not Keyword.has_key?(errors, field) and not checksum_ok?(value) do
      add_error(
        changeset,
        field,
        "has an invalid checksum character; check it for typing mistakes"
      )
    else
      changeset
    end
  end

  @doc """
  Validates `field` as a PAN, upcasing it first.
  """
  def validate_pan(changeset, field, opts \\ []) do
    message = Keyword.get(opts, :message, "is not a valid PAN")

    changeset
    |> update_change(field, &upcase/1)
    |> validate_format(field, @pan_format, message: message)
  end

  @doc """
  Checks the PAN matches the GSTIN's. Skipped when the GSTIN is malformed, which `validate_gstin/3` reports.
  """
  def validate_gstin_matches_pan(changeset, gstin_field, pan_field) do
    gstin = get_field(changeset, gstin_field)
    pan = get_field(changeset, pan_field)
    embedded = pan_from_gstin(gstin)

    if embedded && pan && embedded != pan do
      add_error(changeset, pan_field, "does not match the PAN in the GSTIN (#{embedded})")
    else
      changeset
    end
  end

  defp upcase(nil), do: nil
  defp upcase(value) when is_binary(value), do: value |> String.trim() |> String.upcase()
  defp upcase(value), do: value
end
