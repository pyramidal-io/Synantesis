defmodule Tymeslot.BookingApi.CancelRequest do
  @moduledoc """
  A cancellation request to the REST booking API, parsed from its JSON body
  (`POST /api/v1/pages/:page_id/bookings/:booking_id/cancel`).

  The body is optional. Its one field, `reason`, says why the booking is
  cancelled: it is sanitised as the booking form's free text is, trimmed,
  and refused above 500 characters. An empty reason is no reason.
  Unknown fields are refused, as for a booking request
  (`Tymeslot.BookingApi.BookingRequest`).
  """

  alias Tymeslot.Security.UniversalSanitizer

  @max_reason_length 500

  defstruct reason: nil

  @type t :: %__MODULE__{reason: String.t() | nil}

  @typedoc "Messages by field path, such as `reason`."
  @type errors :: %{String.t() => [String.t()]}

  @doc "The longest reason accepted, in characters."
  @spec max_reason_length() :: pos_integer()
  def max_reason_length, do: @max_reason_length

  @doc "Parses a decoded JSON body."
  @spec parse(map()) :: {:ok, t()} | {:error, errors()}
  def parse(params) when is_map(params) do
    case Map.keys(params) -- ["reason"] do
      [] -> reason(Map.get(params, "reason"))
      unknown -> {:error, Map.new(unknown, &{&1, ["is not a known field"]})}
    end
  end

  defp reason(nil), do: {:ok, %__MODULE__{}}

  defp reason(value) when is_binary(value) do
    # Strict, as the booker's message is: the reason reaches Slack and
    # Telegram messages and webhook consumers, not only escaped templates.
    case UniversalSanitizer.sanitize_and_validate(value, field: :cancellation_reason) do
      {:ok, sanitized} -> trimmed(String.trim(sanitized))
      {:error, message} -> {:error, %{"reason" => [message]}}
    end
  end

  defp reason(_value), do: {:error, %{"reason" => ["must be a string"]}}

  defp trimmed(""), do: {:ok, %__MODULE__{}}

  defp trimmed(reason) do
    if String.length(reason) <= @max_reason_length,
      do: {:ok, %__MODULE__{reason: reason}},
      else: {:error, %{"reason" => ["must be at most #{@max_reason_length} characters"]}}
  end
end
