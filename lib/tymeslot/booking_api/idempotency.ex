defmodule Tymeslot.BookingApi.Idempotency do
  @moduledoc """
  The idempotency keys of the REST booking API: a retry of a booking request
  returns the booking it made, never a second one.

  A key is scoped to the credential, the booking page and the operation
  (`Tymeslot.BookingApi.RequestSchema`). A request first claims its key
  (`claim/4`):

    * a new key is claimed for this request, under a lease;
    * a key whose booking was made is replayed;
    * a key held by a request still running is refused as in progress, so
      two concurrent requests with one key never both book;
    * a key used with another payload is refused, whatever its state.

  The booking transaction marks the claim completed with the meeting it
  made (`complete/2`), so the booking and its record commit or roll back
  together: there is no moment at which a booking exists and its key is
  still free, or the other way round. A request that fails without booking
  gives its key back (`release/1`), so a retry runs again.

  A request that dies while holding a key (a crash, a restart, a timeout
  that killed its process) cannot release it. Its booking rolled back with
  it, so once the lease is past the next request with that key takes the
  claim over. The claim token keeps the two apart: a request whose claim
  was taken over cannot complete it, so its booking rolls back.
  """

  alias Ecto.UUID
  alias Tymeslot.BookingApi.RequestQueries
  alias Tymeslot.BookingApi.RequestSchema
  alias Tymeslot.BookingApi.Scope
  alias Tymeslot.Clock
  alias Tymeslot.Repo

  # Longer than the slowest booking a request can make: the calendar read
  # it refreshes is bounded well within this.
  @lease_seconds 120

  # A claim can find the key's row gone between its insert and its read,
  # when the request holding it released it; it then claims again.
  @claim_attempts 3

  @typedoc "A claim held by this request: the row's id and the claim token."
  @type claim :: %{id: UUID.t(), token: binary()}

  @type claim_result ::
          {:claimed, claim()}
          | {:replay, RequestSchema.t()}
          | {:error, :key_reused}
          | {:error, {:in_progress, pos_integer()}}

  @doc "How long a claim holds its key before another request may take it over."
  @spec lease_seconds() :: pos_integer()
  def lease_seconds, do: @lease_seconds

  @doc """
  Claims `key` for `operation` on `scope`'s credential and page, for a
  request whose canonical form hashes to `request_hash`.
  """
  @spec claim(Scope.t(), String.t(), String.t(), binary()) :: claim_result()
  def claim(%Scope{} = scope, operation, key, request_hash)
      when is_binary(operation) and is_binary(key) and is_binary(request_hash) do
    claim(scope, operation, key, request_hash, @claim_attempts)
  end

  defp claim(_scope, _operation, _key, _request_hash, 0),
    do: raise("an idempotency key kept changing hands while it was being claimed")

  defp claim(scope, operation, key, request_hash, attempts) do
    now = Clock.utc_now()
    token = new_token()
    id = UUID.generate()

    entry = %{
      id: id,
      credential_id: scope.credential.id,
      booking_page_id: scope.page.id,
      operation: operation,
      idempotency_key: key,
      request_hash: request_hash,
      state: :pending,
      claim_token: token,
      locked_until: lease_end(now),
      inserted_at: now,
      updated_at: now
    }

    with :conflict <- RequestQueries.insert_new(entry),
         :gone <- claim_existing(scope, operation, key, request_hash) do
      claim(scope, operation, key, request_hash, attempts - 1)
    else
      :inserted -> {:claimed, %{id: id, token: token}}
      result -> result
    end
  end

  # The row is read under its lock, so a request completing it right now is
  # waited for and then replayed, rather than reported as in progress.
  defp claim_existing(scope, operation, key, request_hash) do
    {:ok, result} =
      Repo.transaction(fn ->
        case RequestQueries.lock_by_key(scope.credential.id, scope.page.id, operation, key) do
          nil -> :gone
          row -> decide(row, request_hash, Clock.utc_now())
        end
      end)

    result
  end

  defp decide(%RequestSchema{request_hash: stored}, request_hash, _now)
       when stored != request_hash,
       do: {:error, :key_reused}

  defp decide(%RequestSchema{state: :completed} = row, _request_hash, _now), do: {:replay, row}

  defp decide(%RequestSchema{state: :pending, locked_until: locked_until} = row, _hash, now) do
    if DateTime.compare(locked_until, now) == :gt do
      {:error, {:in_progress, max(DateTime.diff(locked_until, now, :second), 1)}}
    else
      token = new_token()
      :ok = RequestQueries.reclaim(row.id, token, lease_end(now), now)
      {:claimed, %{id: row.id, token: token}}
    end
  end

  @doc """
  Marks `claim` completed with the meeting `meeting_id`. Called inside the
  booking transaction, so the two commit together. `{:error,
  :idempotency_claim_lost}` when another request took the claim over: the
  caller must roll its booking back.
  """
  @spec complete(claim(), UUID.t()) :: :ok | {:error, :idempotency_claim_lost}
  def complete(%{id: id, token: token}, meeting_id) when is_binary(meeting_id) do
    if RequestQueries.complete(id, token, meeting_id, Clock.utc_now()),
      do: :ok,
      else: {:error, :idempotency_claim_lost}
  end

  @doc """
  Gives `claim`'s key back after a request that made no booking, so a retry
  runs again. Does nothing when the claim was taken over or completed.
  """
  @spec release(claim()) :: :ok
  def release(%{id: id, token: token}), do: RequestQueries.delete_pending(id, token)

  @doc """
  The completed booking `id` of `operation` made through any credential of
  `scope`'s owner on `scope`'s page, or nil. A credential that replaced a
  revoked one goes on reading the bookings the old one made.
  """
  @spec completed(Scope.t(), String.t(), String.t()) :: RequestSchema.t() | nil
  def completed(%Scope{} = scope, operation, id) when is_binary(id) do
    case UUID.cast(id) do
      {:ok, uuid} ->
        RequestQueries.completed_for_page(uuid, operation, scope.page.id, Scope.owner_id(scope))

      :error ->
        nil
    end
  end

  @doc """
  The completed record of `key` for `operation` on `scope`'s credential and
  page, or nil: whether some request, this one or one that took its claim
  over, made the key's booking.
  """
  @spec completed_key(Scope.t(), String.t(), String.t()) :: RequestSchema.t() | nil
  def completed_key(%Scope{} = scope, operation, key) when is_binary(key) do
    RequestQueries.completed_by_key(scope.credential.id, scope.page.id, operation, key)
  end

  defp new_token, do: :crypto.strong_rand_bytes(16)

  defp lease_end(now), do: DateTime.add(now, @lease_seconds, :second)
end
