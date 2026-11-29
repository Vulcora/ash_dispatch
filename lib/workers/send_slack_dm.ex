defmodule AshDispatch.Workers.SendSlackDM do
  @moduledoc """
  Sends one `:slack_dm` receipt as a Slack direct message.

  Enqueued by `AshDispatch.Transports.SlackDM`, which documents the
  behaviour: what is sent, when nothing is, how each answer from Slack is
  treated, and how a message is kept from going out twice.

  ## Job args

    * `receipt_id` — the receipt. Text, blocks and recipient are read from it.
    * `bot_token_env` — the NAME of the environment variable holding the bot
      token, read when the job runs.
    * `idempotency_key` — see `AshDispatch.Transports.SlackDM.idempotency_key/1`.
      The job is unique on it.
    * `tenant` — the receipt's schema, when there is one.

  ## HTTP client

  Req, like `AshDispatch.Workers.SendWebhook`. Extra options come from

      config :ash_dispatch, AshDispatch.Workers.SendSlackDM,
        req_options: [plug: {Req.Test, MyStub}],
        base_url: "https://slack.com/api"

  passed straight into `Req.post/2` — a test stub, a proxy.
  """

  use Oban.Worker,
    queue: :webhooks,
    max_attempts: 5,
    # Never twice: one job per (event, recipient), and a receipt that has been
    # sent keeps its job's key for good, so a later enqueue of the same
    # receipt returns the existing job instead of posting again.
    unique: [
      keys: [:idempotency_key, :tenant],
      states: [:available, :scheduled, :executing, :retryable, :completed],
      period: :infinity
    ]

  @impl Oban.Worker
  def __opts__ do
    Keyword.put(super(), :queue, AshDispatch.Transport.Queue.for_transport(:slack_dm))
  end

  alias AshDispatch.Delivery
  alias AshDispatch.ReceiptStatus
  alias AshDispatch.Transports.SlackDM
  alias AshDispatch.Workers.ScrubSensitiveContent

  require Logger

  # req is optional; `call/3` returns an error when it is missing.
  @compile {:no_warn_undefined, Req}

  @default_base_url "https://slack.com/api"

  # Slack's own transient errors: `ok: false`, but "not now" rather than
  # "not ever". Everything else Slack answers `ok: false` with is about the
  # request itself, and sending it again gets the same answer.
  @transient_errors ~w(internal_error fatal_error service_unavailable request_timeout)

  # Seconds to wait on a 429 that carries no usable Retry-After.
  @default_retry_after 60

  @impl Oban.Worker
  def perform(%Oban.Job{args: args} = job) do
    case AshDispatch.Tenancy.Job.receipt(args) do
      {:ok, receipt} ->
        process(receipt, args, job.attempt)

      {:cancel, reason} ->
        {:cancel, reason}

      {:error, error} ->
        Logger.error("Failed to fetch receipt #{args["receipt_id"]}: #{inspect(error)}")
        {:error, :receipt_not_found}
    end
  end

  defp process(receipt, args, attempt) do
    if receipt.status in [:sent, :skipped, :failed_permanent] do
      Logger.info("Slack DM receipt #{receipt.id} is already #{receipt.status}, not sent again")

      :ok
    else
      case Delivery.verdict(receipt) do
        {:skip, reason} ->
          Delivery.hold(receipt, reason)
          :ok

        :send ->
          claim(receipt, args, attempt)
      end
    end
  end

  # `resume: false` whatever the attempt: a receipt left in `:sending` may
  # already be in the person's DM, and Slack has no idempotency key of its own
  # to make a second post harmless.
  defp claim(receipt, args, attempt) do
    case ReceiptStatus.claim(receipt, attempt: attempt, resume: false) do
      {:ok, claimed} ->
        send_claimed(claimed, args)

      :duplicate ->
        reason = "receipt is #{receipt.status}, possibly sent already; not sent again"
        Logger.warning("Slack DM receipt #{receipt.id}: #{reason}")
        {:cancel, reason}

      {:error, reason} ->
        Logger.error("Slack DM receipt #{receipt.id} could not be claimed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp send_claimed(receipt, args) do
    with {:ok, token} <- token(args),
         :ok <- SlackDM.slack_user_id(receipt),
         {:ok, text} <- text(receipt) do
      deliver(receipt, token, text)
    else
      {:skip, reason} ->
        Logger.warning("Slack DM not sent for receipt #{receipt.id}: #{reason}")
        ReceiptStatus.mark_skipped(receipt, reason)
        :ok

      {:refuse, reason} ->
        Logger.error("Slack DM refused for receipt #{receipt.id}: #{reason}")
        ReceiptStatus.mark_failed_permanent(receipt, reason)
        {:cancel, reason}
    end
  end

  defp token(args) do
    case SlackDM.read_token(args["bot_token_env"]) do
      {:ok, token} -> {:ok, token}
      {:error, reason} -> {:skip, reason}
    end
  end

  defp text(receipt) do
    case SlackDM.text(receipt.content) do
      nil ->
        {:refuse, "receipt has no text to send"}

      text ->
        if text == ScrubSensitiveContent.marker(),
          do: {:refuse, "sensitive content already scrubbed from the receipt, not sent"},
          else: {:ok, text}
    end
  end

  defp deliver(receipt, token, text) do
    case send_dm(token, receipt.recipient, text, SlackDM.blocks(receipt.content)) do
      {:ok, response} ->
        ReceiptStatus.mark_sent(receipt, response)
        Logger.info("Slack DM sent for receipt #{receipt.id} (ts=#{response.ts})")
        :ok

      {:error, failure} ->
        failed(receipt, failure, token)
    end
  end

  @doc """
  Opens the DM with `user_id` and posts `text` (and `blocks`) to it.

  `{:ok, %{id: ts, ts: ts, channel: dm_id}}`, or `{:error, failure}` where
  `failure` is one of

    * `%{kind: :ratelimited, retry_after: seconds}`
    * `%{kind: :slack, error: "user_not_found", method: "conversations.open"}`
    * `%{kind: :http, status: 503, method: "chat.postMessage"}`
    * `%{kind: :transport, reason: term()}` — nothing reached Slack, or it
      happened on `conversations.open`
    * `%{kind: :uncertain, reason: term()}` — `chat.postMessage` was sent and
      no answer came back (a timeout, a closed connection); the message may
      have been posted
  """
  @spec send_dm(String.t(), String.t(), String.t(), list() | nil) ::
          {:ok, map()} | {:error, map()}
  def send_dm(token, user_id, text, blocks \\ nil) do
    with {:ok, %{"channel" => %{"id" => dm_id}}} <-
           call(token, "conversations.open", %{"users" => user_id}),
         {:ok, posted} <-
           token |> call("chat.postMessage", post_body(dm_id, text, blocks)) |> uncertain() do
      ts = posted["ts"]
      {:ok, %{id: ts, ts: ts, channel: posted["channel"] || dm_id}}
    else
      {:ok, _no_channel} ->
        {:error, %{kind: :slack, error: "no_channel_in_response", method: "conversations.open"}}

      {:error, _failure} = error ->
        error
    end
  end

  # A network error on `chat.postMessage` means one of two things: the request
  # never left (the connection was refused, the host did not resolve), or it
  # left and no answer came back — a timeout, a closed connection. In the
  # second case Slack may already have posted the message, and Slack has no
  # idempotency key that would make a second post harmless. So only the first
  # kind stays retryable; everything else is `:uncertain` and is not posted
  # again. `conversations.open` is not wrapped: opening a DM twice opens the
  # same DM.
  @not_sent_reasons [:econnrefused, :nxdomain, :ehostunreach, :enetunreach]

  defp uncertain({:error, %{kind: :transport, reason: reason} = failure}) do
    if transport_reason(reason) in @not_sent_reasons,
      do: {:error, failure},
      else: {:error, %{failure | kind: :uncertain}}
  end

  defp uncertain(result), do: result

  defp transport_reason(%{reason: reason}), do: reason
  defp transport_reason(reason), do: reason

  defp post_body(dm_id, text, nil), do: %{"channel" => dm_id, "text" => text}

  defp post_body(dm_id, text, blocks),
    do: %{"channel" => dm_id, "text" => text, "blocks" => blocks}

  @doc """
  One Slack Web API call. `{:ok, body}` only when Slack said `ok: true`.
  """
  @spec call(String.t(), String.t(), map()) :: {:ok, map()} | {:error, map()}
  def call(token, method, body) do
    if Code.ensure_loaded?(Req) do
      request(token, method, body)
    else
      {:error, %{kind: :transport, reason: "req is missing — add {:req, \"~> 0.5\"}"}}
    end
  end

  defp request(token, method, body) do
    result =
      Req.post(
        base_url() <> "/" <> method,
        [
          json: body,
          headers: [{"authorization", "Bearer " <> token}],
          receive_timeout: 10_000,
          # Retries are Oban's, and a 429 is this worker's to schedule.
          retry: false
        ] ++ req_options()
      )

    case result do
      {:ok, %{status: 429} = response} ->
        {:error, %{kind: :ratelimited, retry_after: retry_after(response), method: method}}

      {:ok, %{status: status, body: %{"ok" => true} = payload}} when status in 200..299 ->
        {:ok, payload}

      {:ok, %{status: status, body: %{"error" => "ratelimited"}}} when status in 200..299 ->
        {:error, %{kind: :ratelimited, retry_after: @default_retry_after, method: method}}

      {:ok, %{status: status, body: payload}} when status in 200..299 ->
        error =
          case payload do
            %{"error" => error} when is_binary(error) -> error
            _ -> "unknown_error"
          end

        {:error, %{kind: :slack, error: error, method: method}}

      {:ok, %{status: status}} ->
        {:error, %{kind: :http, status: status, method: method}}

      {:error, reason} ->
        {:error, %{kind: :transport, reason: reason, method: method}}
    end
  end

  defp retry_after(response) do
    value =
      case response do
        %{headers: headers} when is_map(headers) -> headers["retry-after"]
        %{headers: headers} when is_list(headers) -> :proplists.get_value("retry-after", headers)
        _ -> nil
      end

    value = if is_list(value), do: List.first(value), else: value

    case value && Integer.parse(to_string(value)) do
      {seconds, _} when seconds > 0 -> seconds
      _ -> @default_retry_after
    end
  end

  defp failed(receipt, %{kind: :ratelimited, retry_after: seconds}, _token) do
    reason = "ratelimited: Slack asked to retry after #{seconds}s"
    ReceiptStatus.mark_failed(receipt, reason)
    Logger.warning("Slack DM for receipt #{receipt.id} #{reason}; snoozing")
    {:snooze, seconds}
  end

  defp failed(receipt, %{kind: :uncertain} = failure, token) do
    reason =
      scrub(
        "slack chat.postMessage: no answer (#{inspect(transport_reason(failure.reason))}) " <>
          "after the message was sent; it may have been delivered, so it is not sent again",
        token
      )

    ReceiptStatus.mark_failed_permanent(receipt, reason)
    Logger.warning("Slack DM uncertain for receipt #{receipt.id}: #{reason}")
    {:cancel, reason}
  end

  defp failed(receipt, failure, token) do
    reason = scrub(describe(failure), token)

    if permanent?(failure) do
      ReceiptStatus.mark_failed_permanent(receipt, reason)
      Logger.warning("Slack DM permanently rejected for receipt #{receipt.id}: #{reason}")
      {:cancel, reason}
    else
      ReceiptStatus.mark_failed(receipt, reason)
      Logger.error("Slack DM failed for receipt #{receipt.id}: #{reason}")
      {:error, reason}
    end
  end

  @doc """
  Whether a failure is permanent: sending the same request again would get
  the same answer.

  `ok: false` from Slack is, except for Slack's own transient errors; so is
  any 4xx but 408 and 429, as in `AshDispatch.Workers.SendWebhook.permanent?/1`.
  5xx and network errors are not.
  """
  @spec permanent?(map()) :: boolean()
  def permanent?(%{kind: :slack, error: error}), do: error not in @transient_errors

  def permanent?(%{kind: :http, status: status}),
    do: AshDispatch.Workers.SendWebhook.permanent?(%{status: status})

  def permanent?(_failure), do: false

  defp describe(%{kind: :slack, error: error, method: method}), do: "slack #{method}: #{error}"

  defp describe(%{kind: :http, status: status, method: method}),
    do: "slack #{method}: HTTP #{status}"

  defp describe(%{kind: :transport, reason: reason} = failure),
    do: "slack #{Map.get(failure, :method, "request")}: #{inspect(reason)}"

  @doc """
  `text` with every occurrence of `token` replaced by `"[redacted]"`.

  For a line built from something the worker did not write — an exception,
  a response — so the token cannot reach a log line or a receipt even when
  Slack or the HTTP client echoes it.
  """
  @spec scrub(String.t(), String.t() | nil) :: String.t()
  def scrub(text, token) when is_binary(text) and is_binary(token) and token != "",
    do: String.replace(text, token, "[redacted]")

  def scrub(text, _token), do: text

  defp config, do: Application.get_env(:ash_dispatch, __MODULE__, [])
  defp req_options, do: Keyword.get(config(), :req_options, [])
  defp base_url, do: Keyword.get(config(), :base_url, @default_base_url)
end
