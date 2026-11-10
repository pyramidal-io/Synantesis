defmodule Tymeslot.Brands.Delivery do
  @moduledoc """
  The sender a booking's mail goes out under (`Tymeslot.Emails.Sender`),
  for the workers that send it to bind before they build it:
  `Tymeslot.Workers.EmailWorker` for every job about a meeting, and the
  workers that send a booking's mail on their own (the refund notice).

  A booking's mail goes out under the brand the booking was made under,
  looked up when the mail is sent: the brand's verified sender, or the
  instance's for an unbranded booking. A brand that cannot send
  (`Tymeslot.Brands.delivery_sender/1`) holds the job instead (`hold/3`), so
  nothing goes out under the wrong identity. Every other job (account,
  poll, integration and operator mail) keeps the instance sender.
  """

  alias Tymeslot.Brands
  alias Tymeslot.Brands.AttributionQueries
  alias Tymeslot.Emails.EmailActions
  alias Tymeslot.Emails.Sender
  alias Tymeslot.Infrastructure.AdminAlerts
  alias Tymeslot.Workers.SnoozePolicy

  require Logger

  # A held job is checked again every ten minutes, for a week in all.
  @hold_seconds 600
  @hold_max_executions 1008

  @type sender_result :: {:ok, Sender.t() | nil} | {:error, Brands.unavailable_reason()}

  @doc """
  The sender for a job of `action` with `args`: `{:ok, nil}` for the
  instance's, `{:ok, sender}` for a brand's, or the reason the booking's
  brand cannot send. A meeting that no longer exists is left to the job's
  handler, which discards it.
  """
  @spec sender_for_job(String.t(), map()) :: sender_result()
  def sender_for_job(action, %{"meeting_id" => meeting_id}) when is_binary(meeting_id) do
    if booking_action?(action), do: sender_for_meeting_id(meeting_id), else: {:ok, nil}
  end

  def sender_for_job(_action, _args), do: {:ok, nil}

  @doc "As `sender_for_job/2`, for the mail of the meeting `meeting_id`."
  @spec sender_for_meeting_id(String.t() | nil) :: sender_result()
  def sender_for_meeting_id(meeting_id) when is_binary(meeting_id) do
    case AttributionQueries.by_meeting_id(meeting_id) do
      {:ok, brand_key} -> Brands.delivery_sender(brand_key)
      :not_found -> {:ok, nil}
    end
  end

  def sender_for_meeting_id(nil), do: {:ok, nil}

  # Every action about a meeting is a booking's mail: its confirmations,
  # reminders, cancellations, reschedules and booking requests, to the
  # booker, the guests and the host alike.
  defp booking_action?(action) do
    case EmailActions.required_fields(action) do
      {:ok, fields} -> "meeting_id" in fields
      :error -> false
    end
  end

  @doc """
  Holds `job`, whose booking's brand cannot send for `reason`: snoozed ten
  minutes at a time for up to a week, then discarded, recorded as an error,
  since mail a week late about a booking does more harm than good. Every
  hold is logged and reported to the operator (`report_unavailable/2`),
  whose alerts collapse to one per brand.
  """
  @spec hold(Brands.unavailable_reason(), Oban.Job.t(), String.t()) ::
          {:snooze, pos_integer()} | {:discard, String.t()}
  def hold(reason, %Oban.Job{} = job, what) when is_binary(what) do
    executions = SnoozePolicy.executions(job)
    message = "Branded sender unavailable: " <> describe(reason)

    report_unavailable(reason, %{job_id: job.id, mail: what, executions: executions})

    case SnoozePolicy.snooze_or_exhaust(executions,
           max_snoozes: @hold_max_executions,
           base_seconds: @hold_seconds,
           jitter_seconds: 60
         ) do
      {:snooze, seconds} -> {:snooze, seconds}
      :exhausted -> {:discard, message <> " for a week"}
    end
  end

  @doc """
  Logs that a booking's mail was not sent because its brand cannot send,
  and alerts the operator (`:brand_sender_unavailable`, one alert per brand
  however many bookings are held).
  """
  @spec report_unavailable(Brands.unavailable_reason(), map()) :: :ok
  def report_unavailable(reason, context) when is_map(context) do
    Logger.error(
      "Branded sender unavailable: " <> describe(reason),
      [brand_key: brand_key(reason)] ++ Map.to_list(context)
    )

    _reported =
      AdminAlerts.report(:brand_sender_unavailable,
        summary: describe(reason),
        context: Map.put(context, :brand_key, brand_key(reason))
      )

    :ok
  end

  @doc """
  Runs `fun` under the sender of `meeting`'s brand, for a booking's mail
  sent outside an email job; `{:error, {:brand_sender_unavailable, reason}}`
  without running it when the brand cannot send, reported to the operator.
  """
  @spec with_meeting_sender(map(), (-> result)) ::
          result | {:error, {:brand_sender_unavailable, Brands.unavailable_reason()}}
        when result: var
  def with_meeting_sender(meeting, fun) when is_function(fun, 0) do
    case Brands.delivery_sender(Map.get(meeting, :brand_key)) do
      {:ok, sender} ->
        Sender.with_sender(sender, fun)

      {:error, reason} ->
        report_unavailable(reason, %{meeting_id: Map.get(meeting, :id)})
        {:error, {:brand_sender_unavailable, reason}}
    end
  end

  @doc "The brand an unavailable reason is about."
  @spec brand_key(Brands.unavailable_reason()) :: String.t()
  def brand_key({_reason, brand_key}), do: brand_key

  @doc "An unavailable reason, for the operator."
  @spec describe(Brands.unavailable_reason()) :: String.t()
  def describe({:unknown_brand, key}), do: "no brand #{key} is configured"
  def describe({:host_unverified, key}), do: "the hostname of brand #{key} is not verified"
  def describe({:sender_unverified, key}), do: "the sender of brand #{key} is not verified"
end
