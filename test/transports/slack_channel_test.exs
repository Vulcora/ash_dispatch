defmodule AshDispatch.Transports.SlackChannelTest do
  @moduledoc """
  The `:slack_channel` transport: a channel post by the app's bot, its threads
  and its reactions.

  Slack is stubbed with `Req.Test` and receipts are
  `AshDispatch.Test.StrictReceipt`, as in `AshDispatch.Transports.SlackDMTest`.
  What goes through the real receipt resource and the real `oban_jobs` table is
  in `slack_channel_postgres_test.exs`.
  """

  # Async disabled: environment variables, the worker's Req options, the
  # receipt resource and per-module log levels are global.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  @moduletag :capture_log

  alias AshDispatch.Channel
  alias AshDispatch.Context
  alias AshDispatch.Dispatcher
  alias AshDispatch.SlackError
  alias AshDispatch.Test.StrictReceipt
  alias AshDispatch.Test.TransportReceipt
  alias AshDispatch.Transports.SlackChannel
  alias AshDispatch.Workers.AddSlackReaction
  alias AshDispatch.Workers.SendSlackChannel
  alias AshDispatch.Workers.SendSlackDM

  @env "ASH_DISPATCH_TEST_SLACK_BOT_TOKEN"
  @token "xoxb-0000-1111-s3cr3tB0tT0k3n"
  @channel_id "C0123456789"
  @ts "1700000000.000100"
  @parent "1699999999.000900"

  @loud [SendSlackDM, SendSlackChannel, AddSlackReaction, SlackChannel]

  defp put_env(key, value) do
    previous = Application.fetch_env(:ash_dispatch, key)
    Application.put_env(:ash_dispatch, key, value)

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(:ash_dispatch, key, old)
        :error -> Application.delete_env(:ash_dispatch, key)
      end
    end)
  end

  setup do
    System.put_env(@env, @token)
    put_env(:delivery_receipt_resource, StrictReceipt)
    put_env(SendSlackDM, req_options: [plug: {Req.Test, __MODULE__}])
    Enum.each(@loud, &Logger.put_module_level(&1, :debug))

    # Jobs run inside `Oban.insert/1`, in this process. See
    # `AshDispatch.Test.PreviewCase` for why not `testing: :inline`.
    start_supervised!(
      {Oban,
       name: Oban,
       repo: AshDispatch.Test.Setup.Repo,
       engine: Oban.Engines.Inline,
       notifier: {Oban.Notifiers.Isolated, []},
       peer: {Oban.Peers.Isolated, [leader?: false]},
       plugins: [],
       queues: [],
       stager: false}
    )

    on_exit(fn ->
      System.delete_env(@env)
      Enum.each(@loud, &Logger.delete_module_level/1)
    end)

    :ok
  end

  defp channel(metadata \\ %{bot_token_env: @env, channel_id: @channel_id}),
    do: %Channel{transport: :slack_channel, audience: :team, metadata: metadata}

  defp context(variables \\ %{}),
    do: %Context{event_id: "order.paid", data: %{}, variables: variables, metadata: %{}}

  defp receipt!(content \\ %{}, attrs \\ %{}) do
    StrictReceipt
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          status: :scheduled,
          event_id: "order.paid",
          transport: :slack_channel,
          recipient: @channel_id,
          content: Map.merge(%{"notification_message" => "Order 1 was paid"}, content)
        },
        attrs
      )
    )
    |> Ash.create!(authorize?: false)
  end

  defp reload(receipt), do: Ash.get!(StrictReceipt, receipt.id, authorize?: false)

  defp job(receipt, attempt \\ 1) do
    {:ok, args} = SlackChannel.job_args(receipt, channel())
    # What Oban stores: the args after a JSON round trip.
    %Oban.Job{args: args |> Jason.encode!() |> Jason.decode!(), attempt: attempt}
  end

  # A Slack that answers each method with the next of its answers, repeating
  # the last one, and tells the test what it was asked. An answer is a JSON
  # body or a function of the conn.
  defp slack(answers \\ %{}) do
    test = self()

    defaults = %{
      "chat.postMessage" => [%{"ok" => true, "channel" => @channel_id, "ts" => @ts}],
      "conversations.join" => [%{"ok" => true, "channel" => %{"id" => @channel_id}}],
      "reactions.add" => [%{"ok" => true}]
    }

    {:ok, agent} = Agent.start_link(fn -> Map.merge(defaults, answers) end)

    Req.Test.stub(__MODULE__, fn conn ->
      "/api/" <> method = conn.request_path
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      [auth] = Plug.Conn.get_req_header(conn, "authorization")
      send(test, {:slack, method, Jason.decode!(raw), auth})

      answer =
        Agent.get_and_update(agent, fn state ->
          case state[method] do
            [last] -> {last, state}
            [next | rest] -> {next, Map.put(state, method, rest)}
          end
        end)

      if is_function(answer), do: answer.(conn), else: Req.Test.json(conn, answer)
    end)
  end

  defp refused(error), do: %{"ok" => false, "error" => error}

  defp status(code, headers \\ []) do
    fn conn ->
      headers
      |> Enum.reduce(conn, fn {name, value}, conn ->
        Plug.Conn.put_resp_header(conn, name, value)
      end)
      |> Plug.Conn.put_status(code)
      |> Req.Test.json(%{})
    end
  end

  defp calls(acc \\ []) do
    receive do
      {:slack, method, _body, _auth} -> calls([method | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  describe "a channel post" do
    test "goes to the channel id with the bot token, and its ts is on the receipt" do
      slack()
      receipt = receipt!()

      assert :ok = SendSlackChannel.perform(job(receipt))

      assert_received {:slack, "chat.postMessage", posted, auth}
      assert posted == %{"channel" => @channel_id, "text" => "Order 1 was paid"}
      assert auth == "Bearer " <> @token
      assert calls() == []

      sent = reload(receipt)
      assert sent.status == :sent
      assert sent.provider_id == @ts
      assert sent.provider_response == %{id: @ts, ts: @ts, channel: @channel_id}
      assert SlackChannel.thread_ts(sent) == @ts
    end

    test "blocks go with the text" do
      slack()
      blocks = [%{"type" => "section", "text" => %{"type" => "mrkdwn", "text" => "*Paid*"}}]

      assert :ok = SendSlackChannel.perform(job(receipt!(%{"slack_blocks" => blocks})))

      assert_received {:slack, "chat.postMessage", posted, _}
      assert posted["text"] == "Order 1 was paid"
      assert posted["blocks"] == blocks
    end

    test "attachments go with the text and the blocks" do
      slack()
      blocks = [%{"type" => "section", "text" => %{"type" => "mrkdwn", "text" => "*Paid*"}}]
      attachments = [%{"color" => "#2EB67D", "fallback" => "Paid", "blocks" => blocks}]
      content = %{"slack_blocks" => blocks, "slack_attachments" => attachments}

      assert :ok = SendSlackChannel.perform(job(receipt!(content)))

      assert_received {:slack, "chat.postMessage", posted, _}
      assert posted["text"] == "Order 1 was paid"
      assert posted["blocks"] == blocks
      assert posted["attachments"] == attachments
    end

    test "a receipt already sent, or interrupted while sending, is not posted again" do
      slack()
      receipt = receipt!()
      job = job(receipt)

      assert :ok = SendSlackChannel.perform(job)
      assert calls() == ["chat.postMessage"]
      assert :ok = SendSlackChannel.perform(%{job | attempt: 2})

      interrupted = receipt!(%{}, %{status: :sending})
      assert {:cancel, reason} = SendSlackChannel.perform(job(interrupted, 2))
      assert reason =~ "not sent again"
      assert calls() == []
    end

    test "the job is unique on its idempotency key, in every state" do
      receipt = receipt!()
      {:ok, args} = SlackChannel.job_args(receipt, channel())

      assert args["idempotency_key"] == "slack_channel:order.paid:#{receipt.id}:#{@channel_id}"

      unique = SendSlackChannel.new(args).changes.unique
      assert unique.keys == [:idempotency_key, :tenant]
      assert :completed in unique.states
      assert unique.period == :infinity
    end
  end

  describe "through the dispatcher" do
    setup do
      put_env(:delivery_receipt_resource, TransportReceipt)
      :ok
    end

    defp team_of_three do
      put_env(:audiences, team: {__MODULE__, :team, []})
    end

    def team, do: for(n <- 1..3, do: %{id: Ecto.UUID.generate(), email: "p#{n}@example.com"})

    test "one post and one receipt, however many people the audience holds" do
      team_of_three()
      slack()
      channel = %{channel() | content: %{notification_message: "Order {{id}} was paid"}}

      assert {:ok, _} = Dispatcher.dispatch_channel(context(%{id: "A-17"}), channel, %{})

      assert_received {:slack, "chat.postMessage", %{"text" => "Order A-17 was paid"}, _}
      assert calls() == []

      assert [receipt] = Ash.read!(TransportReceipt, authorize?: false)
      assert receipt.status == :sent
      assert receipt.recipient == @channel_id
      assert receipt.audience == :team
      assert receipt.user_id == nil
    end

    test "thread, broadcast and reaction are content, and templates like the rest" do
      content = %{
        notification_message: "Paid",
        slack_thread_ts: "{{thread_ts}}",
        slack_reply_broadcast: true,
        slack_reaction: "{{emoji}}",
        slack_blocks: [%{type: "section", text: %{type: "mrkdwn", text: "*{{id}}*"}}],
        slack_attachments: [%{color: "#2EB67D", fallback: "Paid {{id}}"}]
      }

      context = context(%{thread_ts: @parent, emoji: "tada", id: "A-17"})
      channel = %{channel() | content: content}

      assert {:ok, attrs} =
               Dispatcher.build_receipt(context, channel, %{}, SlackChannel.recipient(channel))

      assert attrs.content.slack_thread_ts == @parent
      assert attrs.content.slack_reply_broadcast == true
      assert attrs.content.slack_reaction == "tada"
      assert [%{text: %{text: "*A-17*"}}] = attrs.content.slack_blocks

      assert [%{color: "#2EB67D", fallback: "Paid A-17"}] = attrs.content.slack_attachments

      # No earlier post to answer: a new thread, not an answer to "".
      assert {:ok, attrs} =
               Dispatcher.build_receipt(
                 context(%{id: "A-17"}),
                 channel,
                 %{},
                 SlackChannel.recipient(channel)
               )

      refute Map.has_key?(attrs.content, :slack_thread_ts)
      refute Map.has_key?(attrs.content, :slack_reaction)
    end

    test "without a channel id the receipt is skipped and says so" do
      slack()
      channel = channel(%{bot_token_env: @env})

      Dispatcher.dispatch_channel(context(), channel, %{})

      assert [receipt] = Ash.read!(TransportReceipt, authorize?: false)
      assert receipt.status == :skipped
      assert receipt.error_message == "No channel_id configured"
      assert calls() == []
    end
  end

  describe "a thread" do
    test "thread_ts and reply_broadcast are sent, and the receipt remembers the thread" do
      slack()
      receipt = receipt!(%{"slack_thread_ts" => @parent, "slack_reply_broadcast" => true})

      assert :ok = SendSlackChannel.perform(job(receipt))

      assert_received {:slack, "chat.postMessage", posted, _}
      assert posted["thread_ts"] == @parent
      assert posted["reply_broadcast"] == true

      sent = reload(receipt)
      assert sent.provider_id == @ts
      # The next answer goes to the same thread, not to this answer.
      assert SlackChannel.thread_ts(sent) == @parent
    end

    test "an answer is not broadcast unless asked, and a broadcast needs a thread" do
      slack()

      :ok = SendSlackChannel.perform(job(receipt!(%{"slack_thread_ts" => @parent})))
      assert_received {:slack, "chat.postMessage", posted, _}
      assert posted["thread_ts"] == @parent
      refute Map.has_key?(posted, "reply_broadcast")

      :ok = SendSlackChannel.perform(job(receipt!(%{"slack_reply_broadcast" => true})))
      assert_received {:slack, "chat.postMessage", posted, _}
      refute Map.has_key?(posted, "thread_ts")
      refute Map.has_key?(posted, "reply_broadcast")
    end
  end

  describe "a reaction" do
    test "is added to the sent post by a job of its own" do
      slack()
      receipt = receipt!(%{"slack_reaction" => ":tada:"})

      assert :ok = SendSlackChannel.perform(job(receipt))

      assert_received {:slack, "reactions.add", body, "Bearer " <> @token}
      assert body == %{"channel" => @channel_id, "timestamp" => @ts, "name" => "tada"}

      sent = reload(receipt)
      assert sent.status == :sent
      assert sent.provider_response["reactions"] == %{"tada" => %{"status" => "added"}}
      # What was there about the post is still there.
      assert SlackChannel.thread_ts(sent) == @ts
    end

    test "that is refused leaves the post sent, with Slack's error beside it" do
      slack(%{"reactions.add" => [refused("missing_scope")]})
      receipt = receipt!(%{"slack_reaction" => "tada"})

      assert :ok = SendSlackChannel.perform(job(receipt))

      sent = reload(receipt)
      assert sent.status == :sent
      assert sent.error_message == nil

      assert sent.provider_response["reactions"]["tada"] == %{
               "status" => "failed",
               "error" => "missing_scope",
               "method" => "reactions.add",
               "class" => "token",
               "needs_human" => true
             }
    end

    test "that cannot even be enqueued leaves the post sent" do
      stop_supervised!(Oban)
      slack()
      receipt = receipt!(%{"slack_reaction" => "tada"})

      assert :ok = SendSlackChannel.perform(job(receipt))
      assert reload(receipt).status == :sent
    end

    test "is not attempted for a post that failed" do
      slack(%{"chat.postMessage" => [refused("is_archived")]})

      {:cancel, _} = SendSlackChannel.perform(job(receipt!(%{"slack_reaction" => "tada"})))
      assert calls() == ["chat.postMessage"]
    end

    defp reaction_job(answers) do
      slack()
      receipt = receipt!()
      :ok = SendSlackChannel.perform(job(receipt))
      {:ok, args} = SlackChannel.reaction_args(reload(receipt), "tada", @env)
      slack(answers)
      calls()
      {receipt, %Oban.Job{args: args, attempt: 1}}
    end

    test "already there counts as added" do
      {receipt, job} = reaction_job(%{"reactions.add" => [refused("already_reacted")]})

      assert :ok = AddSlackReaction.perform(job)

      assert reload(receipt).provider_response["reactions"]["tada"] == %{"status" => "added"}
    end

    test "waits for Retry-After, and a timeout is retried: a reaction cannot be doubled" do
      {_receipt, job} =
        reaction_job(%{
          "reactions.add" => [
            status(429, [{"retry-after", "9"}]),
            &Req.Test.transport_error(&1, :timeout),
            %{"ok" => true}
          ]
        })

      assert {:snooze, 9} = AddSlackReaction.perform(job)
      assert {:error, _} = AddSlackReaction.perform(job)
      assert :ok = AddSlackReaction.perform(job)
    end

    test "joins a channel the bot could post to without being in" do
      {_receipt, job} =
        reaction_job(%{"reactions.add" => [refused("not_in_channel"), %{"ok" => true}]})

      assert :ok = AddSlackReaction.perform(job)
      assert calls() == ["reactions.add", "conversations.join", "reactions.add"]
    end

    test "react/3 refuses a receipt that was not sent, and a missing token name" do
      assert {:error, "the receipt has no sent Slack post to react to"} =
               SlackChannel.react(receipt!(), "tada", bot_token_env: @env)

      slack()
      receipt = receipt!()
      :ok = SendSlackChannel.perform(job(receipt))

      assert {:error, "No bot_token_env configured"} =
               SlackChannel.react(reload(receipt), "tada", [])

      assert {:ok, _job} = SlackChannel.react(reload(receipt), "eyes", bot_token_env: @env)
      assert reload(receipt).provider_response["reactions"]["eyes"] == %{"status" => "added"}
    end
  end

  describe "not_in_channel" do
    test "joins once and posts again" do
      slack(%{
        "chat.postMessage" => [
          refused("not_in_channel"),
          %{"ok" => true, "channel" => @channel_id, "ts" => @ts}
        ]
      })

      receipt = receipt!()
      assert :ok = SendSlackChannel.perform(job(receipt))

      assert calls() == ["chat.postMessage", "conversations.join", "chat.postMessage"]
      assert reload(receipt).status == :sent
    end

    test "still refused after the join: no second join" do
      slack(%{"chat.postMessage" => [refused("not_in_channel")]})
      receipt = receipt!()

      assert {:cancel, _} = SendSlackChannel.perform(job(receipt))

      assert calls() == ["chat.postMessage", "conversations.join", "chat.postMessage"]
      assert reload(receipt).error_message == "slack chat.postMessage: not_in_channel"
    end

    test "a refused join says both errors, and needs a person" do
      slack(%{
        "chat.postMessage" => [refused("not_in_channel")],
        "conversations.join" => [refused("method_not_supported_for_channel_type")]
      })

      receipt = receipt!()
      assert {:cancel, _} = SendSlackChannel.perform(job(receipt))
      assert calls() == ["chat.postMessage", "conversations.join"]

      failed = reload(receipt)
      assert failed.status == :failed_permanent

      assert failed.error_message ==
               "slack chat.postMessage: not_in_channel; " <>
                 "slack conversations.join: method_not_supported_for_channel_type"

      assert failed.provider_response["error"] == "not_in_channel"

      assert failed.provider_response["join_error"] ==
               "method_not_supported_for_channel_type"

      assert SlackError.of(failed) ==
               %{code: "not_in_channel", class: :channel, needs_human: true}
    end

    test "a rate limited join waits and the whole job runs again" do
      slack(%{
        "chat.postMessage" => [refused("not_in_channel")],
        "conversations.join" => [status(429, [{"retry-after", "12"}])]
      })

      receipt = receipt!()
      assert {:snooze, 12} = SendSlackChannel.perform(job(receipt))
      assert reload(receipt).status == :failed
    end

    test "channel_not_found does not try to join" do
      slack(%{"chat.postMessage" => [refused("channel_not_found")]})

      assert {:cancel, _} = SendSlackChannel.perform(job(receipt!()))
      assert calls() == ["chat.postMessage"]
    end
  end

  describe "Slack's error is on the receipt, with its class" do
    for {code, class, needs_human} <- [
          {"invalid_auth", "token", true},
          {"account_inactive", "token", true},
          {"token_revoked", "token", true},
          {"missing_scope", "token", true},
          {"channel_not_found", "channel", true},
          {"is_archived", "channel", true},
          {"msg_too_long", "other", false},
          {"a_code_from_next_year", "other", false}
        ] do
      test "#{code}: permanent, #{class}, needs a person: #{needs_human}" do
        slack(%{"chat.postMessage" => [refused(unquote(code))]})
        receipt = receipt!()

        assert {:cancel, _} = SendSlackChannel.perform(job(receipt))

        failed = reload(receipt)
        assert failed.status == :failed_permanent
        assert failed.error_message == "slack chat.postMessage: #{unquote(code)}"

        assert failed.provider_response == %{
                 "error" => unquote(code),
                 "method" => "chat.postMessage",
                 "class" => unquote(class),
                 "needs_human" => unquote(needs_human)
               }
      end
    end

    test "ratelimited waits for Retry-After and the next attempt sends" do
      slack(%{
        "chat.postMessage" => [
          status(429, [{"retry-after", "17"}]),
          %{"ok" => true, "channel" => @channel_id, "ts" => @ts}
        ]
      })

      receipt = receipt!()
      assert {:snooze, 17} = SendSlackChannel.perform(job(receipt))

      waiting = reload(receipt)
      assert waiting.status == :failed
      assert waiting.error_message =~ "17s"

      assert SlackError.of(waiting) ==
               %{code: "ratelimited", class: :ratelimited, needs_human: false}

      assert :ok = SendSlackChannel.perform(job(waiting, 2))
      sent = reload(receipt)
      assert sent.status == :sent
      assert SlackError.of(sent) == nil
    end

    test "a transient error and a 5xx are retried; a 4xx is not" do
      for {answer, result, class} <- [
            {refused("internal_error"), :error, "transient"},
            {status(503), :error, "transport"},
            {status(403), :cancel, "transport"}
          ] do
        slack(%{"chat.postMessage" => [answer]})
        receipt = receipt!()

        assert {^result, _} = SendSlackChannel.perform(job(receipt))
        assert reload(receipt).provider_response["class"] == class
      end
    end

    test "a post that got no answer is not sent again, and one that never left is" do
      slack(%{"chat.postMessage" => [&Req.Test.transport_error(&1, :timeout)]})
      receipt = receipt!()

      assert {:cancel, reason} = SendSlackChannel.perform(job(receipt))
      assert reason =~ "may have been delivered"

      ended = reload(receipt)
      assert ended.status == :failed_permanent
      assert ended.provider_response["class"] == "transport"
      assert SlackError.of(ended) == nil

      slack(%{"chat.postMessage" => [&Req.Test.transport_error(&1, :econnrefused)]})
      assert {:error, _} = SendSlackChannel.perform(job(receipt!()))
    end
  end

  describe "SlackError" do
    test "reads a :slack_dm receipt's error from its sentence" do
      for {message, expected} <- [
            {"slack conversations.open: user_not_found", {"user_not_found", :recipient, false}},
            {"slack chat.postMessage: invalid_auth", {"invalid_auth", :token, true}},
            {"ratelimited: Slack asked to retry after 5s", {"ratelimited", :ratelimited, false}}
          ] do
        {code, class, needs_human} = expected

        assert SlackError.of(%{status: :failed_permanent, error_message: message}) ==
                 %{code: code, class: class, needs_human: needs_human}
      end

      for message <- [
            "slack chat.postMessage: HTTP 503",
            "slack chat.postMessage: no answer (:timeout) after the message was sent",
            "slack conversations.open: %Req.TransportError{reason: :timeout}",
            "receipt has no text to send",
            nil
          ] do
        assert SlackError.of(%{status: :failed, error_message: message}) == nil
      end
    end
  end

  describe "delivery_mode" do
    test "a dry run sends neither the post nor a reaction" do
      {_receipt, reaction} = reaction_job(%{})
      put_env(:delivery_mode, :dry_run)
      receipt = receipt!()

      assert :ok = SendSlackChannel.perform(job(receipt))
      assert {:cancel, "delivery_dry_run"} = AddSlackReaction.perform(reaction)

      assert reload(receipt).status == :skipped
      assert calls() == []
    end
  end

  describe "nothing to send with, or to" do
    test "an unset variable skips at dispatch and when the job runs" do
      receipt = receipt!()
      job = job(receipt)
      slack()
      System.delete_env(@env)

      assert {:skip, "bot_token_env #{@env} is not set"} ==
               SlackChannel.job_args(receipt, channel())

      assert :ok = SendSlackChannel.perform(job)
      assert reload(receipt).status == :skipped
      assert calls() == []
    end

    test "a channel name, or a test send's email, is not a channel id" do
      for recipient <- ["#sales", "sales", "me@example.com", "U012ABCDEF"] do
        assert {:skip, reason} =
                 SlackChannel.job_args(receipt!(%{}, %{recipient: recipient}), channel())

        # The reason is logged, and an override's recipient is an email.
        refute reason =~ recipient
      end
    end
  end

  describe "the token is never kept" do
    test "not in the args, on a receipt or in a log line, on any outcome" do
      # Slack echoing the token back is the hard case.
      echo = refused("bad " <> @token)

      outcomes = [
        %{},
        %{"chat.postMessage" => [echo]},
        %{"chat.postMessage" => [refused("not_in_channel")], "conversations.join" => [echo]},
        %{"reactions.add" => [echo]},
        %{"chat.postMessage" => [status(429)]},
        %{"chat.postMessage" => [status(500)]},
        %{"chat.postMessage" => [&Req.Test.transport_error(&1, :timeout)]}
      ]

      log =
        capture_log([level: :debug], fn ->
          for answers <- outcomes do
            slack(answers)
            receipt = receipt!(%{"slack_reaction" => "tada"})
            job = job(receipt)
            result = SendSlackChannel.perform(job)

            refute Jason.encode!(job.args) =~ "xoxb-"
            refute inspect(result) =~ @token
            refute inspect(Map.from_struct(reload(receipt)), limit: :infinity) =~ @token
          end
        end)

      assert log =~ "Slack channel"
      assert log =~ "Slack reaction"
      assert log =~ "[redacted]"
      refute log =~ @token
    end

    test "not in a reaction's args" do
      slack()
      receipt = receipt!()
      :ok = SendSlackChannel.perform(job(receipt))

      {:ok, args} = SlackChannel.reaction_args(reload(receipt), "tada", @env)
      assert args["bot_token_env"] == @env
      refute Jason.encode!(args) =~ "xoxb-"
    end
  end
end
