defmodule Tymeslot.BookingApi.CredentialQueries do
  @moduledoc "Reads and writes of REST booking API credentials (`Tymeslot.BookingApi`)."

  import Ecto.Query, only: [from: 2]

  alias Ecto.Changeset
  alias Tymeslot.BookingApi.CredentialSchema
  alias Tymeslot.Repo

  @doc "The credential whose token hashes to `token_hash`, or nil."
  @spec get_by_token_hash(binary()) :: CredentialSchema.t() | nil
  def get_by_token_hash(token_hash) when is_binary(token_hash),
    do: Repo.get_by(CredentialSchema, token_hash: token_hash)

  @doc "The credential `id`, or nil."
  @spec get(integer()) :: CredentialSchema.t() | nil
  def get(id) when is_integer(id), do: Repo.get(CredentialSchema, id)

  @doc "Stores a new credential."
  @spec insert!(CredentialSchema.t()) :: CredentialSchema.t()
  def insert!(%CredentialSchema{} = credential), do: Repo.insert!(credential)

  @doc "Stamps `credential` revoked at `at`."
  @spec revoke(CredentialSchema.t(), DateTime.t()) ::
          {:ok, CredentialSchema.t()} | {:error, Changeset.t()}
  def revoke(%CredentialSchema{} = credential, %DateTime{} = at) do
    credential
    |> Changeset.change(revoked_at: DateTime.truncate(at, :second))
    |> Repo.update()
  end

  @doc "Records that the credential `id` was used at `at`."
  @spec touch(integer(), DateTime.t()) :: :ok
  def touch(id, %DateTime{} = at) when is_integer(id) do
    {_count, _rows} =
      Repo.update_all(from(c in CredentialSchema, where: c.id == ^id),
        set: [last_used_at: DateTime.truncate(at, :second)]
      )

    :ok
  end

  @doc "Every credential, newest first, or those of one booking page."
  @spec list(integer() | nil) :: [CredentialSchema.t()]
  def list(nil), do: Repo.all(from(c in CredentialSchema, order_by: [desc: c.id]))

  def list(booking_page_id) when is_integer(booking_page_id) do
    Repo.all(
      from(c in CredentialSchema,
        where: c.booking_page_id == ^booking_page_id,
        order_by: [desc: c.id]
      )
    )
  end
end
