defmodule Tymeslot.Brands.AttributionQueries do
  @moduledoc """
  The brand of the booking a public link leads to, read from the meeting it
  names: by the meeting's uid or id, or by a group seat's management token
  or a guest's RSVP token. `{:ok, brand_key}` (nil for an unbranded
  booking) or `:not_found`, which the page the link opens answers itself.
  """

  import Ecto.Query

  alias Ecto.UUID
  alias Tymeslot.Meetings.GuestSchema
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.ParticipantSchema
  alias Tymeslot.Repo
  alias Tymeslot.Security.Token

  @type result :: {:ok, String.t() | nil} | :not_found

  @doc "The brand of the meeting with `uid`."
  @spec by_meeting_uid(String.t()) :: result()
  def by_meeting_uid(uid) when is_binary(uid),
    do: one(from(m in MeetingSchema, where: m.uid == ^uid, select: {m.id, m.brand_key}))

  @doc "The brand of the meeting with `id`."
  @spec by_meeting_id(String.t()) :: result()
  def by_meeting_id(id) when is_binary(id) do
    case UUID.cast(id) do
      {:ok, id} ->
        one(from(m in MeetingSchema, where: m.id == ^id, select: {m.id, m.brand_key}))

      :error ->
        :not_found
    end
  end

  @doc "The brand of the meeting a group seat's management `token` is for."
  @spec by_seat_token(String.t()) :: result()
  def by_seat_token(token) when is_binary(token) do
    hash = Token.hash_token(token)

    one(
      from(p in ParticipantSchema,
        join: m in MeetingSchema,
        on: m.id == p.meeting_id,
        where: p.management_token_hash == ^hash,
        select: {m.id, m.brand_key}
      )
    )
  end

  @doc "The brand of the meeting a guest's RSVP `token` is for."
  @spec by_guest_token(String.t()) :: result()
  def by_guest_token(token) when is_binary(token) do
    hash = Token.hash_token(token)

    one(
      from(g in GuestSchema,
        join: m in MeetingSchema,
        on: m.id == g.meeting_id,
        where: g.rsvp_token_hash == ^hash,
        select: {m.id, m.brand_key}
      )
    )
  end

  # The meeting's id is selected beside its brand so that a missing row
  # (nil) is told apart from an unbranded one (`{id, nil}`).
  defp one(query) do
    case Repo.one(query) do
      nil -> :not_found
      {_meeting_id, brand_key} -> {:ok, brand_key}
    end
  end
end
