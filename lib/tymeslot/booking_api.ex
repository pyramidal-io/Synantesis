defmodule Tymeslot.BookingApi do
  @moduledoc """
  The REST booking API: a supported way for an integration to list a booking
  page's meeting types, read their free times, book them, and cancel or move
  the bookings it made (docs/BOOKING_API.md).

  An integration calls it with a bearer credential the operator issued
  (`Tymeslot.Release.BookingApi`). Each credential is bound to one owner and
  one of the owner's booking pages, and lists the operations it may call
  (`operations/0`). It answers for that page alone: another page, another
  owner's meeting type or a booking it did not make is not found.

  The API books through the same domain path as the booking page
  (`Tymeslot.Bookings.Create`): the same schedule, limits, calendar check,
  organiser booking lock, notifications and branded links. A page a brand
  serves from its verified host is booked under that brand, as the brand's
  host would book it (`Tymeslot.Brands`).

  The initial scope is free one-to-one meeting types, including those that
  hold bookings for the host's approval. Paid and group types are listed,
  marked unsupported, and refused.

  A booking is cancelled or moved on its booker's behalf, by the booker's
  rules (`Tymeslot.BookingApi.Bookings.cancel/3`,
  `Tymeslot.BookingApi.Bookings.reschedule/4`).

  The whole API is off unless the operator turns it on
  (`SYNANTESIS_BOOKING_API`, `enabled?/0`). Turned off, every route answers
  404 and nothing else changes.
  """

  alias Tymeslot.Auth
  alias Tymeslot.BookingApi.CredentialQueries
  alias Tymeslot.BookingApi.CredentialSchema
  alias Tymeslot.BookingApi.Scope
  alias Tymeslot.BookingPages.BookingPageQueries
  alias Tymeslot.BookingPages.BookingPageSchema
  alias Tymeslot.Clock
  alias Tymeslot.Profiles.ProfileQueries
  alias Tymeslot.Profiles.ProfileSchema

  @operations ~w(
    meeting_types:read availability:read bookings:create bookings:read bookings:cancel
    bookings:reschedule
  )

  # Tokens are "syn_" and 32 random bytes, URL-safe base64 without padding.
  @token_prefix "syn_"
  @token_bytes 32
  @max_token_length 128
  @shown_prefix_length 12

  # How stale `last_used_at` may be before a request writes it again: one
  # write a minute at most, not one per request.
  @touch_after_seconds 60

  @typedoc "An operation a credential may be allowed to call."
  @type operation :: String.t()

  @doc "The operations a credential can be allowed."
  @spec operations() :: [operation()]
  def operations, do: @operations

  @doc """
  Whether the operator turned the API on. Read on every request, so turning
  it off takes effect on the next one.
  """
  @spec enabled?() :: boolean()
  def enabled?, do: Application.get_env(:tymeslot, :booking_api, [])[:enabled] == true

  @doc """
  The manage URL for the bookers of unbranded bookings made through the API
  (`SYNANTESIS_BOOKING_API_MANAGE_URL`), or nil. A brand's bookings use the
  brand's own (`Tymeslot.Brands.Brand`).
  """
  @spec default_manage_url() :: String.t() | nil
  def default_manage_url, do: Application.get_env(:tymeslot, :booking_api, [])[:manage_url]

  @doc """
  The scope a bearer `token` grants: its credential, booking page and the
  page owner's profile.

  `{:error, :unauthorized}` for a token that is malformed, unknown, revoked
  or expired, or whose owner no longer owns the page or is waiting to be
  deleted. One answer for all of them, so a caller learns nothing about
  which credentials exist.
  """
  @spec authenticate(String.t() | nil) :: {:ok, Scope.t()} | {:error, :unauthorized}
  def authenticate(token) when is_binary(token) do
    with true <- well_formed?(token),
         %CredentialSchema{} = credential <- CredentialQueries.get_by_token_hash(hash(token)),
         true <- active?(credential, Clock.utc_now()),
         {:ok, page, profile} <- owned_page(credential),
         false <- Auth.deletion_pending?(credential.user_id) do
      {:ok, %Scope{credential: touch(credential), page: page, profile: profile}}
    else
      _refused -> {:error, :unauthorized}
    end
  end

  def authenticate(_no_token), do: {:error, :unauthorized}

  @doc "Whether `scope`'s credential may call `operation`."
  @spec permits?(Scope.t(), operation()) :: boolean()
  def permits?(%Scope{credential: %CredentialSchema{operations: allowed}}, operation)
      when operation in @operations,
      do: operation in allowed

  @doc """
  Issues a credential for the booking page `booking_page_id`, owned by the
  page's owner. Returns the credential and its token, which is shown here
  once and never stored.

  Options:

    * `:operations`: the operations it may call, all of them by default;
    * `:expires_at`: when it stops working, never by default.
  """
  @spec issue(integer(), String.t(), keyword()) ::
          {:ok, CredentialSchema.t(), String.t()}
          | {:error, :page_not_found | :invalid_label | :invalid_operations | :invalid_expiry}
  def issue(booking_page_id, label, opts \\ []) when is_integer(booking_page_id) do
    operations = Keyword.get(opts, :operations, @operations)
    expires_at = Keyword.get(opts, :expires_at)

    with {:ok, user_id} <- page_owner(booking_page_id),
         :ok <- validate_label(label),
         :ok <- validate_operations(operations),
         :ok <- validate_expiry(expires_at) do
      token = generate_token()

      credential =
        CredentialQueries.insert!(%CredentialSchema{
          user_id: user_id,
          booking_page_id: booking_page_id,
          label: String.trim(label),
          token_hash: hash(token),
          token_prefix: String.slice(token, 0, @shown_prefix_length),
          operations: Enum.uniq(operations),
          expires_at: expires_at && DateTime.truncate(expires_at, :second)
        })

      {:ok, credential, token}
    end
  end

  @doc """
  Revokes the credential `id`: it stops working on the next request. The
  bookings it made stay readable by the page's other credentials.
  """
  @spec revoke(integer()) :: {:ok, CredentialSchema.t()} | {:error, :not_found}
  def revoke(id) when is_integer(id) do
    case CredentialQueries.get(id) do
      nil -> {:error, :not_found}
      %CredentialSchema{revoked_at: %DateTime{}} = credential -> {:ok, credential}
      credential -> CredentialQueries.revoke(credential, Clock.utc_now())
    end
  end

  @doc "Every credential, newest first, optionally for one booking page."
  @spec list_credentials(integer() | nil) :: [CredentialSchema.t()]
  def list_credentials(booking_page_id \\ nil), do: CredentialQueries.list(booking_page_id)

  @doc "Whether `credential` works at `now`: not revoked and not expired."
  @spec active?(CredentialSchema.t(), DateTime.t()) :: boolean()
  def active?(%CredentialSchema{revoked_at: %DateTime{}}, _now), do: false
  def active?(%CredentialSchema{expires_at: nil}, _now), do: true

  def active?(%CredentialSchema{expires_at: expires_at}, now),
    do: DateTime.compare(expires_at, now) == :gt

  # The page must still be the credential owner's: pages do not move between
  # profiles, but the check is one join and keeps the binding explicit.
  defp owned_page(%CredentialSchema{booking_page_id: page_id, user_id: user_id}) do
    with %BookingPageSchema{} = page <- BookingPageQueries.get(page_id),
         %ProfileSchema{user_id: ^user_id} = profile <-
           ProfileQueries.get_with_user(page.profile_id) do
      {:ok, page, profile}
    else
      _not_owned -> :error
    end
  end

  defp page_owner(page_id) do
    with %BookingPageSchema{profile_id: profile_id} <- BookingPageQueries.get(page_id),
         user_id when is_integer(user_id) <- ProfileQueries.user_id_for_profile(profile_id) do
      {:ok, user_id}
    else
      _missing -> {:error, :page_not_found}
    end
  end

  defp validate_label(label) when is_binary(label) do
    trimmed = String.trim(label)
    if trimmed != "" and String.length(trimmed) <= 100, do: :ok, else: {:error, :invalid_label}
  end

  defp validate_label(_label), do: {:error, :invalid_label}

  defp validate_operations([_first | _rest] = operations) do
    if Enum.all?(operations, &(&1 in @operations)), do: :ok, else: {:error, :invalid_operations}
  end

  defp validate_operations(_operations), do: {:error, :invalid_operations}

  defp validate_expiry(nil), do: :ok

  defp validate_expiry(%DateTime{} = expires_at) do
    if DateTime.compare(expires_at, Clock.utc_now()) == :gt,
      do: :ok,
      else: {:error, :invalid_expiry}
  end

  defp validate_expiry(_expires_at), do: {:error, :invalid_expiry}

  defp well_formed?(token) do
    byte_size(token) <= @max_token_length and String.starts_with?(token, @token_prefix)
  end

  defp generate_token do
    @token_prefix <> Base.url_encode64(:crypto.strong_rand_bytes(@token_bytes), padding: false)
  end

  defp hash(token), do: :crypto.hash(:sha256, token)

  defp touch(%CredentialSchema{last_used_at: last_used_at} = credential) do
    now = DateTime.truncate(Clock.utc_now(), :second)

    if is_nil(last_used_at) or DateTime.diff(now, last_used_at) >= @touch_after_seconds do
      :ok = CredentialQueries.touch(credential.id, now)
      %{credential | last_used_at: now}
    else
      credential
    end
  end
end
