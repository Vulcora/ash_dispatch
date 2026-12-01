defmodule AshDispatch.Workers.SendSMS do
  @moduledoc """
  Sends one SMS receipt through the configured backend.

  Mirrors `AshDispatch.Workers.SendEmail`, for the same reason: dispatch runs
  in an `after_action` hook **inside the action's transaction**, and an
  outbound HTTPS round trip per recipient does not belong there. The transport
  enqueues, the worker sends.

  Before 0.8.2 the SMS transport called the backend directly. A slow or
  unreachable provider held the action's transaction open, `time:` scheduling
  could not be used, and a failed send could never be retried —
  `RetryFailedDeliveries` only recognises transports that have a worker.

  ## Job arguments

  - `receipt_id` — the receipt's UUID. Everything else is read from the
    receipt, so a retry can never send different text than the one frozen at
    creation.

  ## Whether anything is sent at all

  `AshDispatch.DeliveryMode` is read before the backend is called, so a host on
  `:blocked`, `:dry_run` or an allow-list gets a `:skipped` receipt holding the
  message that was not sent. The backend may also answer `{:skip, reason}`
  itself (since 0.9.3) when it decides not to send.
  """

  use Oban.Worker,
    queue: :sms,
    max_attempts: 5,
    # One job per receipt. A "send now" while the original is still queued must
    # not become two messages to the same phone — and neither may the retry
    # cron while Oban's own backoff retry is still waiting (`:retryable`).
    # `:tenant` too since 0.9.4-rc.1: a receipt id is unique per schema,
    # not across them, so without it the key no longer describes the job.
    # Benign for a host with UUID ids and absent from the args of every
    # job a host without tenants enqueues, which makes it a no-op there.
    unique: [
      keys: [:receipt_id, :tenant],
      states: [:available, :scheduled, :executing, :retryable]
    ]

  # The queue is read at runtime rather than baked in by `use Oban.Worker`, so
  # a host can put this transport's sends on a queue of its own without a fork
  # — and so a campaign's channel can name a third queue through `queue:` on
  # the channel, which `new/2` merges over this.
  @impl Oban.Worker
  def __opts__ do
    Keyword.put(super(), :queue, AshDispatch.Transport.Queue.for_transport(:sms))
  end

  alias AshDispatch.Config
  alias AshDispatch.ContentMap
  alias AshDispatch.Delivery
  alias AshDispatch.ReceiptStatus
  alias AshDispatch.Transports.Email
  alias AshDispatch.Workers.ScrubSensitiveContent

  require Logger

  @impl Oban.Worker
  def perform(%Oban.Job{args: args} = job) do
    case AshDispatch.Tenancy.Job.receipt(args) do
      {:ok, receipt} ->
        process_sms(receipt, job.attempt)

      {:cancel, reason} ->
        {:cancel, reason}

      {:error, error} ->
        Logger.error("Failed to fetch receipt #{args["receipt_id"]}: #{inspect(error)}")
        {:error, :receipt_not_found}
    end
  end

  @doc false
  # Builds a fresh job for a receipt. Used by the retry path, which has no
  # other arguments to carry — the text lives in the receipt.
  def new_for_receipt(receipt) do
    %{"receipt_id" => receipt.id} |> AshDispatch.Tenancy.Job.put_tenant(receipt) |> new()
  end

  defp process_sms(receipt, attempt) do
    # Terminal state: a duplicate job should finish as success, not as a second
    # message. Same early exit as SendEmail.
    if receipt.status in [:sent, :skipped, :failed_permanent] do
      Logger.info(
        "Receipt #{receipt.id} already in terminal state #{receipt.status}, job completing as success"
      )

      :ok
    else
      case Delivery.verdict(receipt) do
        {:skip, reason} ->
          Delivery.hold(receipt, reason)
          :ok

        :send ->
          send_or_refuse(receipt, attempt)
      end
    end
  end

  defp send_or_refuse(receipt, attempt) do
    case {backend(), refusal(receipt)} do
      {nil, _refusal} ->
        ReceiptStatus.mark_skipped(receipt, "transport_not_implemented")
        :ok

      {_backend, reason} when is_binary(reason) ->
        ReceiptStatus.refuse(receipt, reason)
        Logger.error("SMS refused for receipt #{receipt.id}: #{reason}")
        {:cancel, reason}

      {backend, nil} ->
        send_with(backend, receipt, attempt)
    end
  end

  # Same rule as `SendEmail`: the scrub removes a sensitive event's text from
  # `content`, and a reopened receipt must fail closed, not go out empty.
  defp refusal(receipt) do
    text =
      ContentMap.get_content(receipt.content, :message) ||
        ContentMap.get_content(receipt.content, :body)

    cond do
      not Email.sensitive?(receipt.event_id) ->
        nil

      ScrubSensitiveContent.marker() in [text, receipt.body_text] ->
        "sensitive content already scrubbed from the receipt, not sent"

      text in [nil, ""] ->
        "sensitive event's receipt has no text, not sent"

      true ->
        nil
    end
  end

  defp send_with(backend, receipt, attempt) do
    # `resume:` explicitly, and FALSE by default for SMS: before 0.10.0 this
    # worker logged "likely duplicate job" and answered `:ok` without sending,
    # so resuming by default would mean a host that upgrades and changes
    # nothing can get a second text message. `config :ash_dispatch,
    # sms_resume_interrupted: true` asks for it.
    resume? = Config.resume_interrupted?(:sms)

    case ReceiptStatus.claim(receipt,
           attempt: attempt,
           resume: resume? and attempt_after?(attempt)
         ) do
      {:ok, claimed} ->
        if receipt.status == :sending do
          Logger.warning(
            "Receipt #{receipt.id} was left in :sending by an earlier attempt of this job, sending now"
          )
        end

        deliver(backend, claimed)

      # Another job got there first. Same reasoning as SendEmail: a race over
      # one receipt is not an error, it is a duplicate.
      :duplicate ->
        Logger.info(
          "Receipt #{receipt.id} state transition conflict (likely duplicate job), completing as success"
        )

        :ok

      {:error, %Ash.Error.Invalid{errors: errors}} ->
        Logger.error("Receipt #{receipt.id} update failed: #{inspect(errors)}")
        {:error, errors}

      {:error, reason} ->
        Logger.error("Receipt #{receipt.id} mark_sending failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp attempt_after?(attempt), do: is_integer(attempt) and attempt > 1

  # The backend owns its own receipt: it knows which failures are permanent
  # (malformed number, bad credentials) and which are worth retrying, so it
  # marks the receipt itself. Here we only translate the outcome for Oban.
  defp deliver(backend, receipt) do
    case backend.deliver(receipt, context_for(receipt), channel_for(receipt), %{}) do
      {:ok, %{status: status} = updated} when status in [:sent, :skipped, :failed_permanent] ->
        Logger.info("SMS #{status} for receipt #{updated.id}")
        :ok

      {:ok, %{status: :failed} = updated} ->
        # Oban will retry; the receipt already carries the error.
        {:error, updated.error_message || "sms_failed"}

      {:ok, _other} ->
        :ok

      # A backend that did not send and has not marked the receipt itself. The
      # same third answer `SendEmail` accepts: `:skipped`, not `:failed`.
      skipped when skipped in [:skip, :skipped] ->
        skip_from_backend(receipt, "backend did not send")

      {skipped, reason} when skipped in [:skip, :skipped] ->
        skip_from_backend(receipt, reason)

      {:error, reason} ->
        # The backend never got to mark it — do it here, or the receipt strands
        # in :sending, where no cron picks it up.
        ReceiptStatus.mark_failed(receipt, reason)
        Logger.error("SMS failed for receipt #{receipt.id}: #{AshDispatch.Log.reason(reason)}")
        {:error, reason}
    end
  rescue
    error ->
      ReceiptStatus.mark_failed(receipt, error)
      Logger.error("SMS backend raised for receipt #{receipt.id}: #{inspect(error)}")
      {:error, error}
  end

  defp skip_from_backend(receipt, reason) do
    reason = if is_binary(reason), do: reason, else: inspect(reason)
    ReceiptStatus.mark_skipped(receipt, reason)
    Logger.info("SMS not sent by the backend for receipt #{receipt.id}: #{reason}")
    :ok
  end

  # The job carries only the receipt id, so the original context is gone — it
  # holds arbitrary data and does not survive a JSONB round trip. The backend
  # therefore gets a context reconstructed from what the receipt can answer.
  # `data` and `variables` are EMPTY here; a backend that needs them should
  # read `receipt.content`, which is frozen at creation and survives a retry
  # for exactly that reason.
  defp context_for(receipt) do
    %AshDispatch.Context{event_id: receipt.event_id, data: %{}, variables: %{}}
  end

  defp channel_for(receipt) do
    %AshDispatch.Channel{transport: :sms, audience: Map.get(receipt, :audience)}
  end

  defp backend, do: Config.sms_backend()
end
