defmodule AshDispatch.Workers.SendWebhook do
  @moduledoc """
  Oban worker for sending webhooks asynchronously.

  This worker:
  1. Fetches the DeliveryReceipt by ID
  2. Marks receipt as `:sending`
  3. Sends HTTP POST to webhook URL
  4. Marks receipt as `:sent` or `:failed`

  ## Usage

  Jobs are enqueued automatically by webhook transports (Discord, Slack, generic Webhook):

      # Discord transport enqueues job
      Discord.deliver(receipt, context, channel, event_config)

      # Worker processes job asynchronously
      %{
        "receipt_id" => "...",
        "webhook_url" => "https://discord.com/api/webhooks/...",
        "payload" => %{
          "content" => "Order #1234 created",
          "embeds" => [...]
        },
        "headers" => %{
          "Content-Type" => "application/json"
        }
      }

  ## Retries

  Oban handles retries automatically:
  - Max 5 attempts (configurable)
  - Exponential backoff (configurable)
  - Failed jobs can be manually retried

  ## HTTP Client

  Uses Req for HTTP requests with:
  - Automatic retries for network errors
  - Timeout handling (10 seconds default)
  - JSON encoding/decoding
  - Comprehensive error reporting

  ## Webhook Formats

  Discord and Slack use different JSON formats:

  ### Discord
      {
        "content": "Message text",
        "embeds": [{
          "title": "Order Created",
          "description": "Order #1234",
          "color": 5814783
        }]
      }

  ### Slack
      {
        "text": "Message text",
        "blocks": [{
          "type": "section",
          "text": {"type": "mrkdwn", "text": "Order #1234"}
        }]
      }
  """

  use Oban.Worker,
    queue: :webhooks,
    max_attempts: 5

  # The queue is read at runtime rather than baked in by `use Oban.Worker`, so
  # a host can put this transport's sends on a queue of its own without a fork
  # — and so a campaign's channel can name a third queue through `queue:` on
  # the channel, which `new/2` merges over this.
  @impl Oban.Worker
  def __opts__ do
    Keyword.put(super(), :queue, AshDispatch.Transport.Queue.for_transport(:webhook))
  end

  alias AshDispatch.Config
  alias AshDispatch.Delivery
  alias AshDispatch.ReceiptStatus
  alias AshDispatch.Transports.WebhookUrl

  require Logger

  # req is optional; `send_webhook/1` returns an error when it is missing.
  @compile {:no_warn_undefined, Req}

  @doc """
  Processes webhook sending job.

  ## Job Args

  - `receipt_id` - DeliveryReceipt UUID
  - `webhook_url` - Full webhook URL, or
  - `webhook_url_env` - the NAME of the environment variable that holds it,
    read when the job runs (see `AshDispatch.Transports.WebhookUrl`). The
    Slack and Discord transports send this one for a channel with
    `metadata.webhook_url_env`, so the URL is never stored in `oban_jobs.args`.
  - `payload` - JSON payload to send (encoded by the HTTP client)
  - `raw_body` - optional pre-serialised body, sent verbatim. Takes
    precedence over `payload`; required when the request is signed, so the
    signed bytes and the sent bytes are the same bytes.
  - `headers` - Optional HTTP headers (defaults to JSON content type)

  ## Returns

  - `:ok` on success (2xx response)
  - `{:error, reason}` on failure (Oban will retry)

  ## Whether anything is sent at all

  `AshDispatch.DeliveryMode` is read before the request is built, so a host on
  `:blocked`, `:dry_run` or an allow-list gets a `:skipped` receipt and no HTTP
  call. The allow-list is matched against the receipt's recipient — for a
  `:webhook` channel that is the receiver, not the URL.

  ## The URL in the log

  A webhook URL is a credential, so no log line carries it: every line shows
  `AshDispatch.Transports.WebhookUrl.mask/1` (scheme and host) instead, at
  every level and on every outcome.
  """
  @impl Oban.Worker
  def perform(%Oban.Job{args: args} = job) do
    receipt_id = args["receipt_id"]

    Logger.info("Processing webhook job for receipt #{receipt_id}")

    # Fetch receipt (bypass authorization - workers run as system), in the
    # tenant the job names.
    case AshDispatch.Tenancy.Job.receipt(args) do
      {:ok, receipt} ->
        process_webhook(receipt, args, job.attempt)

      {:cancel, reason} ->
        {:cancel, reason}

      {:error, error} ->
        Logger.error("Failed to fetch receipt #{receipt_id}: #{inspect(error)}")
        {:error, :receipt_not_found}
    end
  end

  # Private functions

  defp process_webhook(receipt, args, attempt) do
    case Delivery.verdict(receipt) do
      {:skip, reason} ->
        Delivery.hold(receipt, reason)
        :ok

      :send ->
        post(receipt, args, attempt)
    end
  end

  defp post(receipt, args, attempt) do
    # Claiming the receipt used to be `{:ok, receipt} = mark_sending(receipt)`,
    # which raised a MatchError on a state the transition cannot leave — so a
    # duplicate job crashed instead of completing, and a receipt an earlier
    # attempt had left in `:sending` crashed on every attempt until the job
    # gave up, never sending. `claim/2` answers all three cases; see
    # `AshDispatch.ReceiptStatus.claim/2`.
    # FALSE by default: before 0.10.0 this worker raised a MatchError on a
    # receipt it could not claim and never POSTed, so resuming by default
    # would mean a host that upgrades and changes nothing can get a second
    # Slack or Discord post. This worker also declares no `unique:`, unlike
    # SendEmail and SendSMS, so two jobs for one receipt are possible here in
    # a way they are not there. `config :ash_dispatch,
    # webhook_resume_interrupted: true` asks for it.
    resume? =
      Config.resume_interrupted?(:webhook) and is_integer(attempt) and attempt > 1

    case ReceiptStatus.claim(receipt, attempt: attempt, resume: resume?) do
      {:ok, claimed} ->
        if receipt.status == :sending do
          Logger.warning(
            "Receipt #{receipt.id} was left in :sending by an earlier attempt of this job, sending now"
          )
        end

        send_claimed(claimed, args)

      :duplicate ->
        duplicate(receipt)

      {:error, reason} ->
        Logger.error("Receipt #{receipt.id} mark_sending failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  # A receipt this job cannot claim.
  #
  # On rc.5 the hard match raised, so the job FAILED, Oban retried it and
  # eventually discarded it — and that failing job is a signal a host's
  # alerting sees. Completing as a success instead is a quieter library and an
  # undisclosed change to what a host's dashboard shows, so it is not the
  # default: the job fails, as it did.
  #
  # It completes only for a host that has asked for one of the two mechanisms
  # that make an unclaimable receipt an expected state rather than a surprise:
  # `webhook_resume_interrupted: true`, which says "my own earlier attempt may
  # be holding this", or a `stranded_sending` other than `:ignore`, which says
  # "the sweep will deal with what is left". Either way the host knows what it
  # is looking at, and the noise is the thing it opted out of.
  #
  # `{:error, _}` rather than re-raising: Oban records both in the job's
  # `errors` and retries both, so the signal is identical, and a stacktrace
  # from a state machine refusing a transition tells nobody anything.
  defp duplicate(receipt) do
    if Config.resume_interrupted?(:webhook) or
         AshDispatch.Workers.Stranded.sending_mode() != :ignore do
      Logger.info(
        "Receipt #{receipt.id} state transition conflict (likely duplicate job), " <>
          "completing as success"
      )

      :ok
    else
      Logger.error(
        "Receipt #{receipt.id} could not be claimed (status #{receipt.status}); failing the " <>
          "job, as before 0.10.0. `webhook_resume_interrupted: true` or a `stranded_sending` " <>
          "other than :ignore makes this a success instead."
      )

      {:error, :receipt_not_claimable}
    end
  end

  defp send_claimed(receipt, args) do
    # Send webhook
    case send_webhook(args) do
      {:ok, response} ->
        # Mark as sent
        ReceiptStatus.mark_sent(receipt, response)
        Logger.info("Webhook sent successfully for receipt #{receipt.id}")
        :ok

      {:error, reason} ->
        ReceiptStatus.mark_failed(receipt, reason)

        url = resolved_url(args)

        if permanent?(reason) do
          # `{:cancel, _}` stops Oban's retries. A 4xx means the RECEIVER
          # rejected THIS request — an unknown channel, a revoked webhook URL,
          # a recipient that doesn't exist. Sending the exact same request
          # five times changes nothing; it only hides the failure behind a
          # queue that looks busy. The receipt is already `failed`, and that
          # is the answer.
          Logger.warning(
            "Webhook permanently rejected for receipt #{receipt.id}: " <>
              WebhookUrl.scrub(inspect(reason), url)
          )

          {:cancel, reason}
        else
          Logger.error(
            "Webhook failed for receipt #{receipt.id}: " <> WebhookUrl.scrub(inspect(reason), url)
          )

          {:error, reason}
        end
    end
  end

  @doc """
  Whether a failure is permanent — i.e. retrying sends the identical request
  and gets the identical answer.

  `4xx` is the receiver saying *this request is wrong*, with two exceptions
  that are explicitly about time rather than content:

    * `408 Request Timeout` — the receiver wants it again.
    * `429 Too Many Requests` — the receiver wants it later.

  Everything else (network errors, timeouts, `5xx`) stays retryable: those say
  *not now*, not *not ever*.

  A consumer can lean on this: answering `422` when a notification cannot be
  delivered gives an honest `failed` receipt on the first attempt instead of
  five identical attempts and a receipt that only tells the truth minutes later.
  """
  @spec permanent?(term()) :: boolean()
  def permanent?(%{status: status}) when is_integer(status) do
    status >= 400 and status < 500 and status not in [408, 429]
  end

  def permanent?(_), do: false

  @doc """
  Which Req option carries the request body.

  `raw_body` is an ALREADY serialised body and wins when present: a signed
  webhook must transmit exactly the bytes that were signed. Letting the HTTP
  client re-encode a map can change key order or float formatting, and the
  signature then fails *sometimes* — which is worse than always, because it
  looks like a flake instead of a bug.

  Without `raw_body` the behaviour is unchanged (`json: payload`), so the
  Discord and Slack transports are unaffected.
  """
  @spec body_option(map()) :: [{:body, binary()} | {:json, term()}]
  def body_option(%{"raw_body" => raw}) when is_binary(raw), do: [body: raw]
  def body_option(args), do: [json: args["payload"]]

  # req is optional. Without it every webhook-based transport (:webhook,
  # :discord, :slack) fails here with a message that says why, the same way
  # the Elks SMS backend does, rather than with an UndefinedFunctionError.
  defp send_webhook(args) do
    if Code.ensure_loaded?(Req) do
      request(args)
    else
      {:error, "req is missing — add {:req, \"~> 0.5\"} to send webhooks"}
    end
  end

  @doc """
  Sends the job's request and returns what `perform/1` acts on.

  The URL comes from `AshDispatch.Transports.WebhookUrl.resolve/1`: the job's
  `"webhook_url"`, or the variable named by `"webhook_url_env"`, read now. An
  unset variable is `{:error, reason}` naming the variable; the receipt is
  marked failed and Oban retries, so setting the variable and waiting is enough.

  Extra Req options come from
  `config :ash_dispatch, AshDispatch.Workers.SendWebhook, req_options: [...]`,
  passed straight into `Req.post/2` — a test stub, a proxy.
  """
  @spec request(map()) :: {:ok, map()} | {:error, term()}
  def request(args) do
    case WebhookUrl.resolve(args) do
      {:ok, webhook_url} ->
        post_webhook(webhook_url, args)

      {:error, reason} ->
        Logger.error("Webhook not sent for receipt #{args["receipt_id"]}: #{reason}")
        {:error, reason}
    end
  end

  defp resolved_url(args) do
    case WebhookUrl.resolve(args) do
      {:ok, url} -> url
      _ -> nil
    end
  end

  defp req_options do
    :ash_dispatch
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:req_options, [])
  end

  defp post_webhook(webhook_url, args) do
    masked = WebhookUrl.mask(webhook_url)
    payload = args["payload"]
    headers = args["headers"] || %{"Content-Type" => "application/json"}

    # `raw_body` is an ALREADY serialised body. It exists because a signed
    # webhook must send exactly the bytes that were signed: if the HTTP client
    # re-encodes a map, key order and float formatting can change and the
    # signature breaks — sometimes, which is worse than always. Without it the
    # worker behaves as before (`json: payload`), so the Discord and Slack
    # transports are unaffected.
    body_option = body_option(args)

    Logger.debug("""
    Sending webhook:
    URL: #{masked}
    Payload: #{inspect(payload, pretty: true)}
    Headers: #{inspect(headers)}
    """)

    # Use Req to send HTTP POST
    case Req.post(
           webhook_url,
           body_option ++
             [
               headers: headers,
               receive_timeout: 10_000,
               # We handle retries via Oban
               retry: false
             ] ++ req_options()
         ) do
      {:ok, %{status: status} = response} when status in 200..299 ->
        # Success - extract any useful info from response
        response_data = %{
          id: extract_id_from_response(response),
          status: status,
          body: response.body
        }

        Logger.info("Webhook delivered successfully: status=#{status}, url=#{masked}")
        {:ok, response_data}

      {:ok, %{status: status, body: body}} ->
        # HTTP error (4xx, 5xx)
        error = %{
          status: status,
          body: body,
          reason: "HTTP #{status} response"
        }

        Logger.warning(
          "Webhook HTTP error: status=#{status}, url=#{masked}, body=" <>
            WebhookUrl.scrub(inspect(body), webhook_url)
        )

        {:error, error}

      {:error, error} ->
        # Network error, timeout, etc.
        Logger.error(
          "Webhook request failed: " <>
            WebhookUrl.scrub(inspect(error), webhook_url) <> ", url=#{masked}"
        )

        {:error, error}
    end
  end

  # Extract ID from response (if available)
  # Discord and Slack typically return message IDs
  # Plain map matching, deliberately: req is an OPTIONAL dep, and a
  # %Req.Response{} pattern makes this module fail to COMPILE in any app
  # that does not include req (surfaced in a prod release build where the
  # dev-only transitive req was absent). Req.post/2 above is a runtime
  # call and safe to reference without the dep loaded at compile time.
  defp extract_id_from_response(%{body: body}) when is_map(body) do
    # Try common ID fields
    body["id"] || body["message_id"] || body["ts"] || generate_id()
  end

  defp extract_id_from_response(_), do: generate_id()

  defp generate_id do
    "webhook_#{System.unique_integer([:positive])}"
  end
end
