defmodule Tymeslot.BookingApi.BookerCapability do
  @moduledoc """
  The capability in a booker's link to the agent that made their booking
  (`Tymeslot.BookingApi.BookerLinks`).

  A booking made through the REST booking API is changed through the agent
  that made it, not through the booking page. Its booker's mail links to the
  agent's manage URL with this capability; the agent hands it back to
  `Tymeslot.BookingApi.Bookings.resolve/2`, which answers with the booking,
  and then cancels or moves it with the operations it already has.

  The capability is a `Phoenix.Token` (`Tymeslot.SignedToken`, purpose
  `:booker_capability`) naming three things:

    * the booking's id in the API (never the meeting's uid, which is the
      booker's bearer capability on the booking page);
    * the credential that made the booking: no other credential can resolve
      it, so the capability alone lets nobody act;
    * the meeting's end when the link was made. It ends then, or earlier
      when the meeting has since moved to end earlier (`expired?/2`): a move
      sends fresh links with its "rescheduled" mail.

  Its text is URL-safe base64 with dots. Clients treat it as opaque.
  """

  alias Tymeslot.SignedToken

  # The payload's shape: a version tag first, so a later shape can be told
  # apart without a new salt.
  @version 1

  # What a capability can be at most, as clients may rely on
  # (docs/BOOKING_API.md); a signed payload is far shorter.
  @max_length 1024

  @type claims :: %{
          booking_id: Ecto.UUID.t(),
          credential_id: pos_integer(),
          expires_at: DateTime.t()
        }

  @doc "The longest capability text accepted."
  @spec max_length() :: pos_integer()
  def max_length, do: @max_length

  @doc """
  The capability for the API booking `booking_id`, made by `credential_id`,
  for a meeting that ends at `ends_at`.
  """
  @spec sign(Ecto.UUID.t(), pos_integer(), DateTime.t()) :: String.t()
  def sign(booking_id, credential_id, %DateTime{} = ends_at)
      when is_binary(booking_id) and is_integer(credential_id) do
    SignedToken.sign(
      :booker_capability,
      {@version, booking_id, credential_id, DateTime.to_unix(ends_at)}
    )
  end

  @doc """
  The claims of a capability this instance signed, or `{:error, :invalid}`
  for anything else: another purpose's token, a tampered or truncated one,
  or text that is no token at all. Says nothing about whether the booking
  exists, whose it is, or whether the link has ended.
  """
  @spec verify(term()) :: {:ok, claims()} | {:error, :invalid}
  def verify(token) when is_binary(token) and byte_size(token) <= @max_length do
    case SignedToken.verify(:booker_capability, token, validate: &claims/1) do
      {:ok, claims} -> {:ok, claims}
      {:error, _reason} -> {:error, :invalid}
    end
  end

  def verify(_token), do: {:error, :invalid}

  @doc """
  Whether the link has ended at `now`: past the meeting's end when the link
  was made, or past `current_end`, the meeting's end now.
  """
  @spec expired?(claims(), DateTime.t() | nil, DateTime.t()) :: boolean()
  def expired?(%{expires_at: issued_end}, current_end, %DateTime{} = now) do
    DateTime.compare(now, issued_end) != :lt or
      (match?(%DateTime{}, current_end) and DateTime.compare(now, current_end) != :lt)
  end

  defp claims({@version, booking_id, credential_id, ends_at})
       when is_binary(booking_id) and is_integer(credential_id) and is_integer(ends_at) do
    case DateTime.from_unix(ends_at) do
      {:ok, expires_at} ->
        {:ok, %{booking_id: booking_id, credential_id: credential_id, expires_at: expires_at}}

      {:error, _reason} ->
        {:error, :invalid}
    end
  end

  defp claims(_payload), do: {:error, :invalid}
end
