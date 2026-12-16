defmodule AshDispatch.Transports.SlackChannel do
  use AshDispatch.Transport, atom: :slack_channel, skip_receipt?: false

  @moduledoc """
  Slack channel posts, sent by the app's bot (async via Oban).

  The same bot and the same client as `AshDispatch.Transports.SlackDM`, but
  the message goes to a channel. `AshDispatch.Transports.Slack`, which posts
  through an incoming webhook, is a separate transport and is unchanged. What
  the bot can do and a webhook cannot: answer in a thread, react to its own
  post, and say which message it posted.

  Messages only go out. Nothing here receives anything from Slack.

  ## Experimental

  Like `:slack_dm`, and for the same reason: both are planned to move to their
  own package, `ash_dispatch_slack`, once transports can be added from outside
  this library, and the configuration may change on the way. Pin an exact
  version if you use it.

  ## Configuration

      event :order_created,
        channels: [
          [
            transport: :slack_channel,
            audience: :team,
            metadata: [
              bot_token_env: "SLACK_BOT_TOKEN",
              channel_id: "C0123456789"
            ]
          ]
        ]

    * `bot_token_env` is the NAME of the environment variable with the bot
      token, never the token. It is read when the message is sent, and is kept
      out of the job args, the receipt and the log exactly as
      `AshDispatch.Transports.SlackDM` describes.
    * `channel_id` is the channel's id (`C…`, or `G…` for an older private
      channel), not its name. It is not a secret. An event module's
      `channels/1` can choose it per event or tenant.

  Scopes: `chat:write`; `chat:write.public` and `channels:join` for public
  channels the bot is not in; `reactions:write` for reactions. A private
  channel needs a person to invite the bot.

  ## One post per channel

  A channel is one address, so an event gives one post and one receipt,
  whatever the audience resolves to. The audience is only a label on the
  receipt here: no audience needs to be configured for it, `recipients/2` is
  not called, and no person's preferences apply. Use `should_send?/2` or a
  gate to hold a post back. A host with an `AshDispatch.EligibleRecipient`
  check is still asked, with no user id and `transport: :slack_channel`, as
  for every other delivery.

  The receipt's `recipient` is the channel id. A dispatch with a
  `recipient_email` override (a test send) is addressed to that email and so
  ends `:skipped`, not in the channel.

  ## Content

    * `notification_message` (or `message`) — the text, always sent.
    * `slack_blocks` — Block Kit blocks (optional).
    * `slack_attachments` — attachments (optional), as with
      `AshDispatch.Transports.Slack`. A coloured bar beside blocks needs one:
      `[%{color: "#2EB67D", blocks: [...]}]`.
    * `slack_thread_ts` — the `ts` of the post to answer (optional).
    * `slack_reply_broadcast` — `true` also shows a threaded answer in the
      channel. Ignored without `slack_thread_ts`.
    * `slack_reaction` — an emoji name (`"tada"`) the bot reacts with once the
      post is sent (optional).

  Inline, these are templates like the rest of the content, and a
  `slack_thread_ts` that renders empty starts a new thread. An event module
  returns them from `extra_content/2`.

  ## Threads

  A sent receipt holds the post's `ts` in `provider_id`, and `ts`, `channel`
  and (for an answer) `thread_ts` in `provider_response`. `thread_ts/1` gives
  the value a later post should use to land in the same thread:

      content: [
        notification_message: "Order {{id}} was paid",
        slack_thread_ts: "{{thread_ts}}",
        slack_reply_broadcast: true
      ]

  ## Reactions

  A reaction is its own Oban job (`AshDispatch.Workers.AddSlackReaction`),
  enqueued after the post is marked `:sent`. Whatever happens to it, the post
  stays sent. The outcome is written to the post's receipt, under
  `provider_response["reactions"]`. `react/3` adds one to a post that is
  already sent.

  ## When Slack says no

  Retries, `Retry-After`, 5xx, an unanswered post and "never twice" work as in
  `AshDispatch.Transports.SlackDM`. Two things are added:

    * **`not_in_channel`** — the bot calls `conversations.join` once and posts
      again. If it may not join, the receipt says both why the post was
      refused and why the join was.
    * **The error is on the receipt**, word for word, with a class that says
      if a person has to fix it. See `AshDispatch.SlackError`.

  ## When nothing is sent

  The receipt becomes `:skipped` with the reason, and nothing raises:
  no `bot_token_env`, a variable that is unset, no `channel_id`, or a
  recipient that is not a channel id.
  """

  import AshDispatch.ContentMap

  alias AshDispatch.Channel
  alias AshDispatch.ReceiptStatus
  alias AshDispatch.Tenancy
  alias AshDispatch.Transports.Preferences
  alias AshDispatch.Transports.SlackDM
  alias AshDispatch.Workers.AddSlackReaction
  alias AshDispatch.Workers.SendSlackChannel

  require Logger

  # The receipt resource requires a recipient; this is what it says when the
  # channel names none.
  @missing_recipient "(no Slack channel id)"

  @doc false
  @spec missing_recipient() :: String.t()
  def missing_recipient, do: @missing_recipient

  @doc false
  # The one "recipient" of a channel post. No `:id`: it is not a user.
  @spec recipient(Channel.t() | map()) :: map()
  def recipient(channel), do: %{slack_channel_id: channel_id(channel)}

  @doc "The channel id a channel is configured with, or `nil`."
  @spec channel_id(Channel.t() | map()) :: String.t() | nil
  def channel_id(channel) do
    case get_content(Map.get(channel, :metadata), :channel_id) do
      id when is_binary(id) and id != "" -> id
      _ -> nil
    end
  end

  @doc """
  Enqueues `AshDispatch.Workers.SendSlackChannel` for the receipt, or skips it
  with the reason nothing can be sent.
  """
  def deliver(receipt, context, channel, event_config) do
    Preferences.with_consent(receipt, context, channel, event_config, fn ->
      case job_args(receipt, channel) do
        {:ok, args} ->
          {:ok, SlackDM.enqueue(receipt, channel, args, SendSlackChannel, "Slack channel")}

        {:skip, reason} ->
          Logger.warning("Slack channel transport: #{reason} for receipt #{receipt.id}, skipping")
          {:ok, ReceiptStatus.mark_skipped(receipt, reason)}
      end
    end)
  end

  @doc """
  The `AshDispatch.Workers.SendSlackChannel` job args for a receipt, or why
  there are none.

  The receipt id, the NAME of the token variable, the idempotency key and the
  tenant. Never the token.
  """
  @spec job_args(map(), Channel.t() | map()) :: {:ok, map()} | {:skip, String.t()}
  def job_args(receipt, channel) do
    with {:ok, name} <- SlackDM.token_env(channel),
         :ok <- address(receipt) do
      args =
        %{
          "receipt_id" => receipt.id,
          "bot_token_env" => name,
          "idempotency_key" => idempotency_key(receipt)
        }
        |> SlackDM.put_tenant(Tenancy.of(receipt))

      {:ok, args}
    end
  end

  @doc "The idempotency key of one channel post: the event, the receipt and the channel."
  @spec idempotency_key(map()) :: String.t()
  def idempotency_key(receipt) do
    "slack_channel:#{Map.get(receipt, :event_id)}:#{receipt.id}:#{Map.get(receipt, :recipient)}"
  end

  @doc false
  # `:ok` when the receipt is addressed to a Slack channel. Shared with the
  # worker. The value itself is not in the reason: under a recipient override
  # it is a person's email, and the reason is logged.
  @spec address(map()) :: :ok | {:skip, String.t()}
  def address(receipt) do
    case Map.get(receipt, :recipient) do
      empty when empty in [nil, "", @missing_recipient] ->
        {:skip, "No channel_id configured"}

      id when is_binary(id) ->
        if id =~ ~r/\A[CG][A-Z0-9]+\z/,
          do: :ok,
          else: {:skip, "the recipient is not a Slack channel id (C…)"}
    end
  end

  @doc """
  The `ts` to use as `slack_thread_ts` to answer a sent receipt's post: the
  post's own, or the thread's when the post was itself an answer.

  `nil` for a receipt that was not sent.
  """
  @spec thread_ts(map()) :: String.t() | nil
  def thread_ts(receipt) do
    response = Map.get(receipt, :provider_response)
    get_content(response, :thread_ts) || get_content(response, :ts)
  end

  @doc """
  Reacts to a sent post with an emoji, as a job of its own.

      SlackChannel.react(receipt, "tada", bot_token_env: "SLACK_BOT_TOKEN")

  `{:ok, job}`, or `{:error, reason}` when nothing was enqueued. Enqueueing the
  same emoji for the same post twice returns the first job.
  """
  @spec react(map(), String.t(), keyword()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def react(receipt, emoji, opts) do
    with {:ok, args} <- reaction_args(receipt, emoji, Keyword.get(opts, :bot_token_env)) do
      args |> AddSlackReaction.new() |> Oban.insert()
    end
  end

  @doc false
  @spec reaction_args(map(), String.t(), String.t() | nil) :: {:ok, map()} | {:error, String.t()}
  def reaction_args(receipt, emoji, bot_token_env) do
    name = emoji |> to_string() |> String.trim() |> String.trim(":")

    cond do
      Map.get(receipt, :status) != :sent or is_nil(posted(receipt)) ->
        {:error, "the receipt has no sent Slack post to react to"}

      name == "" ->
        {:error, "no emoji name"}

      not is_binary(bot_token_env) or bot_token_env == "" ->
        {:error, "No bot_token_env configured"}

      true ->
        {:ok,
         %{
           "receipt_id" => receipt.id,
           "bot_token_env" => bot_token_env,
           "name" => name,
           "idempotency_key" => "slack_reaction:#{receipt.id}:#{name}"
         }
         |> SlackDM.put_tenant(Tenancy.of(receipt))}
    end
  end

  @doc false
  # Where a sent post is: `{channel, ts}`.
  @spec posted(map()) :: {String.t(), String.t()} | nil
  def posted(receipt) do
    response = Map.get(receipt, :provider_response)

    case {get_content(response, :channel), get_content(response, :ts)} do
      {channel, ts} when is_binary(channel) and is_binary(ts) -> {channel, ts}
      _ -> nil
    end
  end

  @doc false
  @spec attachments(map() | nil) :: list() | nil
  def attachments(content) do
    case get_content(content, :slack_attachments) do
      attachments when is_list(attachments) and attachments != [] -> attachments
      _ -> nil
    end
  end

  @doc false
  # The chat.postMessage fields that put a post in a thread.
  @spec thread(map() | nil) :: map()
  def thread(content) do
    case get_content(content, :slack_thread_ts) do
      ts when is_binary(ts) and ts != "" ->
        if get_content(content, :slack_reply_broadcast) == true,
          do: %{"thread_ts" => ts, "reply_broadcast" => true},
          else: %{"thread_ts" => ts}

      _ ->
        %{}
    end
  end
end
