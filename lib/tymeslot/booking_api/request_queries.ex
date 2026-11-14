defmodule Tymeslot.BookingApi.RequestQueries do
  @moduledoc """
  Reads and writes of the REST booking API's idempotency records
  (`Tymeslot.BookingApi.Idempotency`, which owns what they mean).
  """

  import Ecto.Query, only: [from: 2]

  alias Tymeslot.BookingApi.CredentialSchema
  alias Tymeslot.BookingApi.RequestSchema
  alias Tymeslot.Repo

  @key_fields [:credential_id, :booking_page_id, :operation, :idempotency_key]

  @doc """
  Inserts `entry` unless a record already holds its key: `:inserted` or
  `:conflict`.
  """
  @spec insert_new(map()) :: :inserted | :conflict
  def insert_new(entry) when is_map(entry) do
    case Repo.insert_all(RequestSchema, [entry],
           on_conflict: :nothing,
           conflict_target: @key_fields
         ) do
      {1, _rows} -> :inserted
      {0, _rows} -> :conflict
    end
  end

  @doc "The record holding a key, locked for update. Call inside a transaction."
  @spec lock_by_key(integer(), integer(), String.t(), String.t()) :: RequestSchema.t() | nil
  def lock_by_key(credential_id, booking_page_id, operation, key) do
    Repo.one(
      from(r in RequestSchema,
        where:
          r.credential_id == ^credential_id and
            r.booking_page_id == ^booking_page_id and
            r.operation == ^operation and
            r.idempotency_key == ^key,
        lock: "FOR UPDATE"
      )
    )
  end

  @doc "The completed record holding a key, or nil."
  @spec completed_by_key(integer(), integer(), String.t(), String.t()) :: RequestSchema.t() | nil
  def completed_by_key(credential_id, booking_page_id, operation, key) do
    Repo.one(
      from(r in RequestSchema,
        where:
          r.credential_id == ^credential_id and
            r.booking_page_id == ^booking_page_id and
            r.operation == ^operation and
            r.idempotency_key == ^key and
            r.state == ^:completed
      )
    )
  end

  @doc "Gives the record `id` a new claim token and lease."
  @spec reclaim(Ecto.UUID.t(), binary(), DateTime.t(), DateTime.t()) :: :ok
  def reclaim(id, token, locked_until, now) do
    {1, _rows} =
      Repo.update_all(from(r in RequestSchema, where: r.id == ^id),
        set: [claim_token: token, locked_until: locked_until, updated_at: now]
      )

    :ok
  end

  @doc """
  Marks the pending record `id` held under `token` completed with
  `meeting_id`. `false` when no such pending claim exists any more.
  """
  @spec complete(Ecto.UUID.t(), binary(), Ecto.UUID.t(), DateTime.t()) :: boolean()
  def complete(id, token, meeting_id, now) do
    query =
      from(r in RequestSchema,
        where: r.id == ^id and r.state == ^:pending and r.claim_token == ^token
      )

    {count, _rows} =
      Repo.update_all(query,
        set: [
          state: :completed,
          meeting_id: meeting_id,
          claim_token: nil,
          locked_until: nil,
          updated_at: now
        ]
      )

    count == 1
  end

  @doc "Deletes the pending record `id` if it is still held under `token`."
  @spec delete_pending(Ecto.UUID.t(), binary()) :: :ok
  def delete_pending(id, token) do
    {_count, _rows} =
      Repo.delete_all(
        from(r in RequestSchema,
          where: r.id == ^id and r.state == ^:pending and r.claim_token == ^token
        )
      )

    :ok
  end

  @doc """
  The completed record `id` of `operation` on `booking_page_id`, made by a
  credential of `owner_id` for that page, or nil.
  """
  @spec completed_for_page(Ecto.UUID.t(), String.t(), integer(), integer()) ::
          RequestSchema.t() | nil
  def completed_for_page(id, operation, booking_page_id, owner_id) do
    Repo.one(
      from(r in RequestSchema,
        join: c in CredentialSchema,
        on: c.id == r.credential_id,
        where:
          r.id == ^id and r.state == ^:completed and r.operation == ^operation and
            r.booking_page_id == ^booking_page_id and c.user_id == ^owner_id and
            c.booking_page_id == ^booking_page_id
      )
    )
  end

  @doc """
  The completed record of `operation` that made the meeting `meeting_id`,
  or nil when the API did not make it.
  """
  @spec completed_by_meeting(Ecto.UUID.t(), String.t()) :: RequestSchema.t() | nil
  def completed_by_meeting(meeting_id, operation) do
    Repo.one(
      from(r in RequestSchema,
        where:
          r.meeting_id == ^meeting_id and r.operation == ^operation and
            r.state == ^:completed,
        limit: 1
      )
    )
  end
end
