defmodule Tymeslot.Bookings.MeetingLinks do
  @moduledoc """
  The view, reschedule and cancel links of a booking.

  The reschedule and cancel links are the booker's, on the public booking
  pages. The view link is the organiser's: every message that carries it
  (the external-change email, chat notifications, webhook payloads) goes to
  the host, so it opens the booking in their dashboard, behind sign-in
  (`host_view_url/1`). There is no public page that shows a booking. It is
  keyed on the meeting's id, never its uid: the uid is the booker's bearer
  capability, and the view link travels to chat channels, webhook endpoints
  and inboxes the booker never chose to trust with it.

  The links are built when they are rendered, from the meeting's uid and id, the
  organiser's username *now* and the application's base URL *now*. A booking
  also stores a copy of them (`view_url`, `reschedule_url`, `cancel_url`),
  written once at booking time; that copy goes stale as soon as the host
  changes their username or the deployment moves domain, so nothing that
  shows a link to anyone reads it.

  Also here: the links a booking's other emails carry, the guest's RSVP
  links (`guest_rsvp_urls/1`) and the host's request-review links
  (`approval_urls/1`).

  A host without a username gets the uid-only form (`/meeting/:uid/cancel`),
  which the router resolves to the host's current page once they have one.

  The booker's links (reschedule, cancel, RSVP) are on the origin of the
  brand the booking was made under (`Tymeslot.Brands.origin_for/1`), the
  canonical one for an unbranded booking. The organiser's links stay on the
  canonical host, where the dashboard is.

  A booking made through the REST booking API is the exception for its
  booker: their mail sends them to the agent that made it
  (`for_booker/2`, `Tymeslot.BookingApi.BookerLinks`), since the booking
  page may not be open to them. Everyone else (the organiser, the API's own
  answer, webhooks and chat notifications) keeps the links `for_meeting/1`
  builds.
  """

  alias Tymeslot.BookingApi.BookerLinks
  alias Tymeslot.Brands
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Profiles.ProfileQueries
  alias Tymeslot.Utils.UrlBuilder

  @type links :: %{
          view_url: String.t() | nil,
          reschedule_url: String.t() | nil,
          cancel_url: String.t() | nil
        }

  @type page :: :cancel | :cancel_confirmed | :reschedule

  @suffixes %{
    cancel: "/cancel",
    cancel_confirmed: "/cancel-confirmed",
    reschedule: "/reschedule"
  }

  # The pages a link can be resolved to by uid; there is no public view page.
  @pages [:cancel, :cancel_confirmed, :reschedule]

  @doc """
  The links to show for `meeting`.

  A group meeting is the exception: its slot is never cancelled or moved
  through the public uid links, and the links its participants see are their
  own seat links, which `Tymeslot.Meetings.Recipient.as_seen_by/2` lays over
  the struct. Those are returned as the struct carries them.
  """
  @spec for_meeting(map()) :: links()
  def for_meeting(meeting), do: links(meeting, &current_username/1)

  @doc """
  `for_meeting/1` for a caller already holding the organiser's profile
  (`nil` when they have none), which saves reading it again.
  """
  @spec for_meeting(map(), map() | nil) :: links()
  def for_meeting(meeting, organizer_profile),
    do: links(meeting, fn _user_id -> organizer_profile && organizer_profile.username end)

  defp links(%MeetingSchema{capacity: capacity, uid: uid} = meeting, _username_fn)
       when is_integer(capacity) and capacity > 1 do
    meeting
    |> Map.take([:view_url, :reschedule_url, :cancel_url])
    |> Map.put(:view_url, uid && view_url(meeting))
  end

  defp links(%{uid: uid} = meeting, username_fn) when is_binary(uid) do
    meeting
    |> Map.get(:organizer_user_id)
    |> username_fn.()
    |> build(uid, Brands.origin_for(meeting))
    |> Map.put(:view_url, view_url(meeting))
  end

  # Without a uid there is nothing to link to; whatever the map carries stands.
  defp links(meeting, _username_fn) when is_map(meeting) do
    %{
      view_url: Map.get(meeting, :view_url),
      reschedule_url: Map.get(meeting, :reschedule_url),
      cancel_url: Map.get(meeting, :cancel_url)
    }
  end

  @doc """
  `meeting` with its link fields replaced by `for_meeting/1`, for templates
  that render straight from the meeting struct.
  """
  @spec with_current_links(map()) :: map()
  def with_current_links(meeting) when is_map(meeting),
    do: Map.merge(meeting, for_meeting(meeting))

  @doc """
  The links to show `meeting`'s booker, in the mail sent to them.

  For a booking made through the REST booking API, the reschedule and
  cancel links go to the agent that made it
  (`Tymeslot.BookingApi.BookerLinks`), or are nil when there is no manage
  URL for it: such a booking never sends its booker to the booking page.
  Any other booking's are `for_meeting/2`'s. `organizer_profile` as for
  `for_meeting/2`; omitted, it is read.
  """
  @spec for_booker(map(), map() | nil | :read) :: links()
  def for_booker(meeting, organizer_profile \\ :read) do
    links =
      case organizer_profile do
        :read -> for_meeting(meeting)
        profile -> for_meeting(meeting, profile)
      end

    case BookerLinks.for_meeting(meeting) do
      {:ok, agent_links} -> Map.merge(links, agent_links)
      :none -> links
      {:error, :no_manage_url} -> %{links | reschedule_url: nil, cancel_url: nil}
    end
  end

  @doc """
  `meeting` with its link fields replaced by `for_booker/2`, for the
  booker's templates that render straight from the meeting struct.
  """
  @spec with_booker_links(map()) :: map()
  def with_booker_links(meeting) when is_map(meeting),
    do: Map.merge(meeting, for_booker(meeting))

  @doc """
  The links for a booking with `uid` whose organiser is called `username`.

  Used at booking time to fill the stored columns, and by `for_meeting/1`.
  The booking has no id yet at that point, so its `view_url` is the
  organiser's meetings list; `for_meeting/1` narrows it to the booking.
  `origin` is where the booker's links point: the booking's brand's, or by
  default the canonical one.
  """
  @spec build(String.t() | nil, String.t(), String.t()) :: %{
          view_url: String.t(),
          reschedule_url: String.t(),
          cancel_url: String.t()
        }
  def build(username, uid, origin \\ UrlBuilder.base_url()) when is_binary(uid) do
    %{
      view_url: meetings_list_url(),
      reschedule_url: origin <> path(username, uid, :reschedule),
      cancel_url: origin <> path(username, uid, :cancel)
    }
  end

  @doc """
  The organiser's link to the booking with id `meeting_id`: their
  dashboard's meetings list showing that booking alone. Built from the
  application's base URL now, never read from the stored `view_url`.
  """
  @spec host_view_url(Ecto.UUID.t()) :: String.t()
  def host_view_url(meeting_id) when is_binary(meeting_id),
    do: UrlBuilder.build_url("/dashboard/meetings?" <> URI.encode_query(meeting: meeting_id))

  defp view_url(%{id: id}) when is_binary(id), do: host_view_url(id)
  defp view_url(_unsaved), do: meetings_list_url()

  defp meetings_list_url, do: UrlBuilder.build_url("/dashboard/meetings")

  @doc """
  Where `page` for the booking with `uid` lives now, as a path.

  Resolves the organiser by the meeting rather than by any username in the
  link, so a link built before the host renamed themselves, or before they
  had a username at all, still reaches the page. The uid is what authorises
  the page, so answering from it reveals nothing the link did not already
  grant. `{:error, :not_found}` when no meeting has that uid or its organiser
  has no username.
  """
  @spec current_path(String.t(), page()) :: {:ok, String.t()} | {:error, :not_found}
  def current_path(uid, page) when is_binary(uid) and page in @pages do
    case MeetingQueries.organizer_username_by_uid(uid) do
      {:ok, username} -> {:ok, path(username, uid, page)}
      {:error, :not_found} -> {:error, :not_found}
    end
  end

  defp path(username, uid, action) when is_binary(username) and username != "",
    do: "/#{username}/meeting/#{uid}#{Map.fetch!(@suffixes, action)}"

  defp path(_no_username, uid, action), do: "/meeting/#{uid}#{Map.fetch!(@suffixes, action)}"

  defp current_username(nil), do: nil

  defp current_username(user_id) do
    case ProfileQueries.get_by_user_id(user_id) do
      {:ok, profile} -> profile.username
      {:error, :not_found} -> nil
    end
  end

  @doc """
  Builds the public accept/decline RSVP URLs for a guest's token, on
  `origin`: the origin of the booking's brand (`Tymeslot.Brands.origin_for/1`),
  by default the canonical one.
  """
  @spec guest_rsvp_urls(String.t(), String.t()) :: %{
          accept_url: String.t(),
          decline_url: String.t()
        }
  def guest_rsvp_urls(token, origin \\ UrlBuilder.base_url()) when is_binary(token) do
    %{
      accept_url: origin <> "/guest/#{token}/accept",
      decline_url: origin <> "/guest/#{token}/decline"
    }
  end

  @doc """
  Where a host answers a booking request from their email.

  Both actions point at the same review page. The `intent` parameter only
  preselects a choice for the host to confirm — it never acts on its own,
  because mail security scanners and link preview crawlers fetch every URL in
  an inbound message and would otherwise answer the request for them.
  """
  @spec approval_urls(String.t()) :: %{
          review_url: String.t(),
          approve_url: String.t(),
          decline_url: String.t()
        }
  def approval_urls(token) when is_binary(token) do
    review_url = UrlBuilder.base_url() <> "/meeting-request/#{token}"

    %{
      review_url: review_url,
      approve_url: review_url <> "?intent=approve",
      decline_url: review_url <> "?intent=decline"
    }
  end
end
