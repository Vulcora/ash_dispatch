defmodule AshDispatch.Workers.AddSlackReaction do
  @moduledoc """
  Adds one emoji reaction to a Slack post the bot has sent.

  A delivery of its own: the post's receipt is `:sent` before this job exists
  and stays `:sent` whatever happens here. Enqueued by
  `AshDispatch.Transports.SlackChannel` for an event with `slack_reaction`,
  and by `AshDispatch.Transports.SlackChannel.react/3`.

  The outcome is written to the post's receipt:

      provider_response["reactions"]["tada"]
      #=> %{"status" => "added"}
      #=> %{"status" => "failed", "error" => "missing_scope", "class" => "token",
      #     "needs_human" => true, "method" => "reactions.add"}

  `already_reacted` counts as added, so unlike a post a reaction can always be
  retried safely. A 429 waits for `Retry-After`, 5xx and network errors are
  retried, `not_in_channel` joins the channel once, and any other refusal ends
  the job.

  ## Job args

  `receipt_id`, `name` (the emoji), `bot_token_env` (the variable's NAME),
  `idempotency_key` and, when there is one, `tenant`.
  """

  use Oban.Worker,
    queue: :webhooks,
    max_attempts: 5,
    unique: [
      keys: [:idempotency_key, :tenant],
      states: [:available, :scheduled, :executing, :retryable, :completed],
      period: :infinity
    ]

  @impl Oban.Worker
  def __opts__ do
    Keyword.put(super(), :queue, AshDispatch.Transport.Queue.for_transport(:slack_channel))
  end

  alias AshDispatch.ContentMap
  alias AshDispatch.Delivery
  alias AshDispatch.ReceiptStatus
  alias AshDispatch.SlackError
  alias AshDispatch.Transports.SlackChannel
  alias AshDispatch.Transports.SlackDM
  alias AshDispatch.Workers.SendSlackChannel
  alias AshDispatch.Workers.SendSlackDM

  require Logger

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    with {:ok, receipt} <- receipt(args),
         {:ok, channel, ts} <- posted(receipt),
         :send <- Delivery.mode_verdict(receipt),
         {:ok, token} <- SlackDM.read_token(args["bot_token_env"]) do
      add(receipt, token, channel, ts, args["name"])
    else
      {:retry, reason} ->
        {:error, reason}

      # Not a failure of the post, and nothing a retry would change.
      {_, reason} ->
        Logger.warning("Slack reaction for receipt #{args["receipt_id"]} not sent: #{reason}")
        {:cancel, reason}
    end
  end

  defp receipt(args) do
    case AshDispatch.Tenancy.Job.receipt(args) do
      {:error, error} ->
        Logger.error("Failed to fetch receipt #{args["receipt_id"]}: #{inspect(error)}")
        {:retry, :receipt_not_found}

      result ->
        result
    end
  end

  defp posted(receipt) do
    case {receipt.status, SlackChannel.posted(receipt)} do
      {:sent, {channel, ts}} -> {:ok, channel, ts}
      _ -> {:cancel, "the receipt has no sent Slack post to react to"}
    end
  end

  defp add(receipt, token, channel, ts, name) do
    body = %{"channel" => channel, "timestamp" => ts, "name" => name}

    result =
      SendSlackChannel.joining(token, channel, fn ->
        SendSlackDM.call(token, "reactions.add", body)
      end)

    case result do
      {:ok, _answer} ->
        added(receipt, name)

      {:error, %{kind: :slack, error: "already_reacted"}} ->
        added(receipt, name)

      {:error, failure} ->
        failed(receipt, name, failure, token)
    end
  end

  defp added(receipt, name) do
    record(receipt, name, %{"status" => "added"})
    :ok
  end

  defp failed(receipt, name, failure, token) do
    scrub = &SendSlackDM.scrub(&1, token)
    record(receipt, name, Map.put(SlackError.details(failure, scrub), "status", "failed"))

    case failure do
      %{kind: :ratelimited, retry_after: seconds} ->
        Logger.warning("Slack reaction for receipt #{receipt.id} ratelimited; snoozing")
        {:snooze, seconds}

      _ ->
        reason = scrub.(SendSlackDM.describe(failure))
        Logger.warning("Slack reaction for receipt #{receipt.id} failed: #{reason}")
        if SendSlackDM.permanent?(failure), do: {:cancel, reason}, else: {:error, reason}
    end
  end

  # String keys throughout: that is what the column holds after a round trip,
  # and a map with both spellings would say everything twice.
  defp record(receipt, name, outcome) do
    response = receipt.provider_response || %{}
    reactions = ContentMap.get_content(response, :reactions) || %{}

    response =
      response
      |> Map.new(fn {key, value} -> {to_string(key), value} end)
      |> Map.put("reactions", Map.put(reactions, name, outcome))

    ReceiptStatus.put_provider_response(receipt, response)
  end
end
