defmodule AshDispatch.Workers.SendSlackChannel do
  @moduledoc """
  Posts one `:slack_channel` receipt to its Slack channel.

  Enqueued by `AshDispatch.Transports.SlackChannel`, which documents the
  behaviour. The job's flow and the HTTP client are
  `AshDispatch.Workers.SendSlackDM`'s, and so is the configuration
  (`req_options`, `base_url`).

  ## Job args

    * `receipt_id` — the receipt. Text, blocks, thread and channel id are read
      from it.
    * `bot_token_env` — the NAME of the environment variable holding the bot
      token, read when the job runs.
    * `idempotency_key` — see
      `AshDispatch.Transports.SlackChannel.idempotency_key/1`. The job is
      unique on it.
    * `tenant` — the receipt's schema, when there is one.
  """

  use Oban.Worker,
    queue: :webhooks,
    max_attempts: 5,
    # Never twice, as in `AshDispatch.Workers.SendSlackDM`.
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
  alias AshDispatch.Transports.SlackChannel
  alias AshDispatch.Transports.SlackDM
  alias AshDispatch.Workers.SendSlackDM

  require Logger

  @impl Oban.Worker
  def perform(%Oban.Job{} = job) do
    SendSlackDM.run(job, %{
      label: "Slack channel",
      address: &SlackChannel.address/1,
      post: &post/3,
      sent: &react/2,
      error_details: true
    })
  end

  defp post(token, receipt, text) do
    thread = SlackChannel.thread(receipt.content)

    body =
      %{"channel" => receipt.recipient, "text" => text}
      |> put_list("blocks", SlackDM.blocks(receipt.content))
      |> put_list("attachments", SlackChannel.attachments(receipt.content))
      |> Map.merge(thread)

    posted =
      joining(token, receipt.recipient, fn ->
        token |> SendSlackDM.call("chat.postMessage", body) |> SendSlackDM.uncertain()
      end)

    with {:ok, answer} <- posted do
      ts = answer["ts"]
      response = %{id: ts, ts: ts, channel: answer["channel"] || receipt.recipient}

      case thread do
        %{"thread_ts" => thread_ts} -> {:ok, Map.put(response, :thread_ts, thread_ts)}
        _ -> {:ok, response}
      end
    end
  end

  defp put_list(body, _field, nil), do: body
  defp put_list(body, field, list), do: Map.put(body, field, list)

  @doc false
  # Runs `call`; when Slack answers `not_in_channel`, joins the channel and
  # runs it once more. Nothing was posted by a call answered that way, so the
  # second one cannot be a duplicate.
  #
  # A join that failed for a passing reason (a 429, a 5xx) is the job's result,
  # so it is retried. One that was refused leaves `not_in_channel` as the
  # error, with the refusal beside it: that is what a person has to fix.
  @spec joining(String.t(), String.t(), (-> {:ok, map()} | {:error, map()})) ::
          {:ok, map()} | {:error, map()}
  def joining(token, channel, call) do
    with {:error, %{kind: :slack, error: "not_in_channel"} = failure} <- call.() do
      case SendSlackDM.call(token, "conversations.join", %{"channel" => channel}) do
        {:ok, _joined} ->
          call.()

        {:error, join} ->
          if SendSlackDM.permanent?(join),
            do: {:error, Map.put(failure, :join, join)},
            else: {:error, join}
      end
    end
  end

  # The post is already sent and marked so. Nothing here may change that: an
  # exception would make Oban report a failed job for a delivered message.
  defp react(receipt, args) do
    case ContentMap.get_content(receipt.content, :slack_reaction) do
      emoji when is_binary(emoji) and emoji != "" ->
        case SlackChannel.react(receipt, emoji, bot_token_env: args["bot_token_env"]) do
          {:ok, _job} ->
            :ok

          {:error, reason} ->
            Logger.warning(
              "Slack reaction for receipt #{receipt.id} not enqueued: #{inspect(reason)}"
            )
        end

      _ ->
        :ok
    end
  rescue
    error ->
      Logger.warning(
        "Slack reaction for receipt #{receipt.id} not enqueued: #{inspect(error.__struct__)}"
      )
  end
end
