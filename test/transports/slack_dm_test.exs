defmodule AshDispatch.Transports.SlackDMTest do
  @moduledoc """
  The `:slack_dm` transport: a Slack direct message sent with a bot token.

  Slack is stubbed with `Req.Test`, the way the webhook tests stub it. The
  receipts are `AshDispatch.Test.StrictReceipt`, which refuses the same state
  transitions as the real receipt resource, so "never twice" is tested
  against the state machine that enforces it.
  """

  # Async disabled: sets environment variables, the worker's Req options,
  # the receipt resource and per-module log levels, all of which are global.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  @moduletag :capture_log

  alias AshDispatch.Channel
  alias AshDispatch.Context
  alias AshDispatch.Dispatcher
  alias AshDispatch.Test.StrictReceipt
  alias AshDispatch.Transports.Slack
  alias AshDispatch.Transports.SlackDM
  alias AshDispatch.Workers.SendSlackDM

  @env "ASH_DISPATCH_TEST_SLACK_BOT_TOKEN"
  @token "xoxb-0000-1111-s3cr3tB0tT0k3n"
  @user "U012ABCDEF"
  @dm "D0DMCHANNEL"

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

    Logger.put_module_level(SendSlackDM, :debug)
    Logger.put_module_level(SlackDM, :debug)

    on_exit(fn ->
      System.delete_env(@env)
      Logger.delete_module_level(SendSlackDM)
      Logger.delete_module_level(SlackDM)
    end)

    :ok
  end

  defp channel(metadata \\ %{bot_token_env: @env}),
    do: %Channel{transport: :slack_dm, audience: :user, metadata: metadata}

  defp receipt!(attrs \\ %{}) do
    StrictReceipt
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          status: :scheduled,
          event_id: "order.shipped",
          transport: :slack_dm,
          recipient: @user,
          content: %{"notification_message" => "Order 1 has shipped"}
        },
        attrs
      )
    )
    |> Ash.create!(authorize?: false)
  end

  defp reload(receipt), do: Ash.get!(StrictReceipt, receipt.id, authorize?: false)

  defp job(receipt, attempt \\ 1) do
    {:ok, args} = SlackDM.job_args(receipt, channel())
    # What Oban stores: the args after a JSON round trip.
    %Oban.Job{args: args |> Jason.encode!() |> Jason.decode!(), attempt: attempt}
  end

  # A Slack that opens the DM and posts to it, telling the test what it got.
  defp slack_ok(post \\ nil) do
    test = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = Jason.decode!(raw)
      [auth] = Plug.Conn.get_req_header(conn, "authorization")
      send(test, {:slack, conn.request_path, body, auth})

      case conn.request_path do
        "/api/conversations.open" ->
          Req.Test.json(conn, %{"ok" => true, "channel" => %{"id" => @dm}})

        "/api/chat.postMessage" ->
          (post ||
             fn conn ->
               Req.Test.json(conn, %{"ok" => true, "channel" => @dm, "ts" => "1700000000.000100"})
             end).(conn)
      end
    end)
  end

  describe "a successful delivery" do
    test "opens the DM, posts the text to it and marks the receipt sent" do
      slack_ok()
      receipt = receipt!()

      assert :ok = SendSlackDM.perform(job(receipt))

      assert_received {:slack, "/api/conversations.open", %{"users" => @user}, auth}
      assert auth == "Bearer " <> @token

      assert_received {:slack, "/api/chat.postMessage", posted, _auth}
      assert posted == %{"channel" => @dm, "text" => "Order 1 has shipped"}

      sent = reload(receipt)
      assert sent.status == :sent
      assert sent.provider_id == "1700000000.000100"
    end

    test "blocks go with the text, and the text is still sent" do
      slack_ok()
      blocks = [%{"type" => "section", "text" => %{"type" => "mrkdwn", "text" => "*Shipped*"}}]

      receipt =
        receipt!(%{
          content: %{"notification_message" => "Order 1 has shipped", "slack_blocks" => blocks}
        })

      assert :ok = SendSlackDM.perform(job(receipt))

      assert_received {:slack, "/api/chat.postMessage", posted, _auth}
      assert posted["text"] == "Order 1 has shipped"
      assert posted["blocks"] == blocks
    end

    test "the token is read when the job runs, so a rotated one is used" do
      slack_ok()
      receipt = receipt!()
      job = job(receipt)
      System.put_env(@env, "xoxb-rotated")

      assert :ok = SendSlackDM.perform(job)
      assert_received {:slack, "/api/conversations.open", _body, "Bearer xoxb-rotated"}
    end
  end

  describe "blocks are templates" do
    test "every string in an inline event's blocks is interpolated, keys and non-strings are not" do
      context = %Context{
        event_id: "order.shipped",
        data: %{},
        variables: %{id: "A-17", total: 120},
        metadata: %{}
      }

      blocks = [
        %{
          type: "section",
          text: %{type: "mrkdwn", text: "*Order {{id}}* has shipped"},
          fields: [%{type: "mrkdwn", text: "Total: {{total}}"}, 42]
        }
      ]

      channel = %{
        channel()
        | content: %{notification_message: "Order {{id}} has shipped", slack_blocks: blocks}
      }

      {_status, attrs} =
        Dispatcher.build_receipt(context, channel, %{}, %{id: Ecto.UUID.generate()})

      assert attrs.content.notification_message == "Order A-17 has shipped"

      assert attrs.content.slack_blocks == [
               %{
                 type: "section",
                 text: %{type: "mrkdwn", text: "*Order A-17* has shipped"},
                 fields: [%{type: "mrkdwn", text: "Total: 120"}, 42]
               }
             ]
    end
  end

  describe "HTTP 429" do
    test "snoozes for Retry-After seconds and leaves the receipt claimable" do
      Req.Test.stub(__MODULE__, fn conn ->
        conn
        |> Plug.Conn.put_resp_header("retry-after", "17")
        |> Plug.Conn.put_status(429)
        |> Req.Test.json(%{"ok" => false, "error" => "ratelimited"})
      end)

      receipt = receipt!()

      assert {:snooze, 17} = SendSlackDM.perform(job(receipt))

      failed = reload(receipt)
      assert failed.status == :failed
      assert failed.error_message =~ "ratelimited"
      assert failed.error_message =~ "17s"

      # The next attempt claims it again and sends.
      slack_ok()
      assert :ok = SendSlackDM.perform(job(failed, 2))
      assert reload(receipt).status == :sent
    end

    test "without a Retry-After header it waits a minute" do
      Req.Test.stub(__MODULE__, &(&1 |> Plug.Conn.put_status(429) |> Req.Test.json(%{})))

      assert {:snooze, 60} = SendSlackDM.perform(job(receipt!()))
    end
  end

  describe "ok: false" do
    defp post_fails(error) do
      slack_ok(fn conn -> Req.Test.json(conn, %{"ok" => false, "error" => error}) end)
    end

    for error <- ~w(channel_not_found not_in_channel invalid_auth) do
      test "#{error} from chat.postMessage is permanent and says so on the receipt" do
        post_fails(unquote(error))
        receipt = receipt!()

        assert {:cancel, reason} = SendSlackDM.perform(job(receipt))
        assert reason =~ unquote(error)

        failed = reload(receipt)
        assert failed.status == :failed_permanent
        assert failed.error_message == "slack chat.postMessage: #{unquote(error)}"
      end
    end

    test "user_not_found from conversations.open cancels before anything is posted" do
      Req.Test.stub(__MODULE__, fn conn ->
        send(self(), {:path, conn.request_path})
        Req.Test.json(conn, %{"ok" => false, "error" => "user_not_found"})
      end)

      receipt = receipt!()

      assert {:cancel, _} = SendSlackDM.perform(job(receipt))
      refute_received {:path, "/api/chat.postMessage"}

      failed = reload(receipt)
      assert failed.status == :failed_permanent
      assert failed.error_message == "slack conversations.open: user_not_found"
    end

    test "HTTP 200 with ok: false is never a success" do
      post_fails("is_archived")
      receipt = receipt!()

      refute SendSlackDM.perform(job(receipt)) == :ok
      refute reload(receipt).status == :sent
    end

    test "Slack's own transient errors are retried" do
      post_fails("internal_error")
      receipt = receipt!()

      assert {:error, _} = SendSlackDM.perform(job(receipt))
      assert reload(receipt).status == :failed
    end
  end

  describe "other HTTP failures, as in SendWebhook" do
    test "a 4xx is permanent" do
      Req.Test.stub(__MODULE__, &(&1 |> Plug.Conn.put_status(403) |> Req.Test.json(%{})))
      receipt = receipt!()

      assert {:cancel, _} = SendSlackDM.perform(job(receipt))
      assert reload(receipt).status == :failed_permanent
    end

    test "a 5xx is retried" do
      Req.Test.stub(__MODULE__, &(&1 |> Plug.Conn.put_status(503) |> Req.Test.json(%{})))
      receipt = receipt!()

      assert {:error, _} = SendSlackDM.perform(job(receipt))
      assert reload(receipt).status == :failed
    end

    test "a timeout on chat.postMessage is not retried: it may have been posted" do
      slack_ok(&Req.Test.transport_error(&1, :timeout))
      receipt = receipt!()

      assert {:cancel, reason} = SendSlackDM.perform(job(receipt))
      assert reason =~ "may have been delivered"

      ended = reload(receipt)
      assert ended.status == :failed_permanent
      assert ended.error_message =~ "not sent again"

      # The first post did go out — that is the point.
      assert_received {:slack, "/api/chat.postMessage", _, _}

      # Nothing makes the next attempt post it again.
      slack_ok()
      assert :ok = SendSlackDM.perform(job(ended, 2))
      refute_received {:slack, "/api/chat.postMessage", _, _}
    end

    test "a closed connection on chat.postMessage is uncertain too" do
      slack_ok(&Req.Test.transport_error(&1, :closed))
      receipt = receipt!()

      assert {:cancel, _} = SendSlackDM.perform(job(receipt))
      assert reload(receipt).status == :failed_permanent
    end

    test "a refused connection on chat.postMessage never reached Slack, and is retried" do
      slack_ok(&Req.Test.transport_error(&1, :econnrefused))
      receipt = receipt!()

      assert {:error, _} = SendSlackDM.perform(job(receipt))
      assert reload(receipt).status == :failed
    end

    test "a timeout on conversations.open is retried" do
      Req.Test.stub(__MODULE__, &Req.Test.transport_error(&1, :timeout))
      receipt = receipt!()

      assert {:error, _} = SendSlackDM.perform(job(receipt))
      assert reload(receipt).status == :failed
    end
  end

  describe "a missing bot token variable" do
    test "skips at dispatch with a reason that names the variable" do
      System.delete_env(@env)

      assert {:skip, "bot_token_env #{@env} is not set"} ==
               SlackDM.job_args(receipt!(), channel())
    end

    test "skips when the channel names no variable at all" do
      assert {:skip, "No bot_token_env configured"} ==
               SlackDM.job_args(receipt!(), channel(%{}))
    end

    test "deliver/4 skips the receipt instead of raising" do
      System.delete_env(@env)
      receipt = receipt!(%{status: :pending})

      assert {:ok, skipped} =
               SlackDM.deliver(receipt, %Context{event_id: "order.shipped"}, channel(), [])

      assert skipped.status == :skipped
      assert skipped.error_message == "bot_token_env #{@env} is not set"
    end

    test "unset by the time the job runs: skipped, nothing sent" do
      Req.Test.stub(__MODULE__, fn conn ->
        send(self(), :called_slack)
        Req.Test.json(conn, %{"ok" => true})
      end)

      receipt = receipt!()
      job = job(receipt)
      System.delete_env(@env)

      assert :ok = SendSlackDM.perform(job)
      refute_received :called_slack

      skipped = reload(receipt)
      assert skipped.status == :skipped
      assert skipped.error_message == "bot_token_env #{@env} is not set"
    end
  end

  describe "a recipient without a Slack user id" do
    test "the dispatcher still writes a receipt, and the transport skips it" do
      put_env(:recipient_fields, slack_dm: [identifier: :slack_user_id])

      context = %Context{event_id: "order.shipped", data: %{}, variables: %{}, metadata: %{}}

      channel = %{
        channel()
        | content: %{notification_message: "Order 1 has shipped"}
      }

      assert {:ok, attrs} =
               Dispatcher.build_receipt(context, channel, %{}, %{id: Ecto.UUID.generate()})

      assert attrs.recipient == SlackDM.missing_recipient()

      receipt = receipt!(%{status: :pending, recipient: attrs.recipient, content: attrs.content})

      assert {:ok, skipped} = SlackDM.deliver(receipt, context, channel, [])
      assert skipped.status == :skipped
      assert skipped.error_message == "recipient has no Slack user id"
    end

    test "a recipient with one is addressed by it" do
      put_env(:recipient_fields, slack_dm: [identifier: :slack_user_id])
      context = %Context{event_id: "order.shipped", data: %{}, variables: %{}, metadata: %{}}

      assert {:ok, attrs} =
               Dispatcher.build_receipt(context, channel(), %{}, %{
                 id: Ecto.UUID.generate(),
                 slack_user_id: @user
               })

      assert attrs.recipient == @user
    end

    test "an optional channel still drops the recipient, as every optional channel does" do
      put_env(:recipient_fields, slack_dm: [identifier: :slack_user_id])
      context = %Context{event_id: "order.shipped", data: %{}, variables: %{}, metadata: %{}}

      assert {:skip, _attrs} =
               Dispatcher.build_receipt(context, %{channel() | optional: true}, %{}, %{
                 id: Ecto.UUID.generate()
               })
    end

    test "job_args/2 refuses it too" do
      assert {:skip, "recipient has no Slack user id"} =
               SlackDM.job_args(receipt!(%{recipient: SlackDM.missing_recipient()}), channel())
    end
  end

  describe "never twice" do
    test "one idempotency key per event and recipient, and the job is unique on it" do
      receipt = receipt!()
      {:ok, args} = SlackDM.job_args(receipt, channel())

      assert args["idempotency_key"] == "slack_dm:order.shipped:#{receipt.id}:#{@user}"
      assert SlackDM.job_args(receipt, channel()) == {:ok, args}

      unique = SendSlackDM.new(args).changes.unique
      assert unique.keys == [:idempotency_key, :tenant]
      assert :completed in unique.states
      assert unique.period == :infinity
    end

    test "a receipt already sent is not posted again" do
      slack_ok()
      receipt = receipt!()
      job = job(receipt)

      assert :ok = SendSlackDM.perform(job)
      assert_received {:slack, "/api/conversations.open", _, _}
      assert_received {:slack, "/api/chat.postMessage", _, _}

      assert :ok = SendSlackDM.perform(%{job | attempt: 2})
      refute_received {:slack, _, _, _}
    end

    test "a receipt left in :sending by an interrupted attempt is not resumed" do
      slack_ok()
      receipt = receipt!(%{status: :sending})

      assert {:cancel, reason} = SendSlackDM.perform(job(receipt, 2))
      assert reason =~ "not sent again"
      refute_received {:slack, _, _, _}
    end
  end

  describe "the token is never kept" do
    test "not in the job args" do
      {:ok, args} = SlackDM.job_args(receipt!(), channel())
      stored = Jason.encode!(args)

      assert args["bot_token_env"] == @env
      refute stored =~ @token
      refute stored =~ "xoxb-"
    end

    test "not on the receipt, sent or failed" do
      slack_ok()
      sent = receipt!()
      :ok = SendSlackDM.perform(job(sent))

      # Slack echoing the token back in an error must not put it on the receipt.
      slack_ok(fn conn -> Req.Test.json(conn, %{"ok" => false, "error" => "bad " <> @token}) end)
      failed = receipt!()
      {:cancel, _} = SendSlackDM.perform(job(failed))

      for receipt <- [reload(sent), reload(failed)] do
        refute inspect(Map.from_struct(receipt), limit: :infinity) =~ @token
      end
    end

    test "not in any log line, on any outcome" do
      outcomes = [
        fn -> slack_ok() end,
        fn ->
          slack_ok(fn conn -> Req.Test.json(conn, %{"ok" => false, "error" => @token}) end)
        end,
        fn ->
          Req.Test.stub(__MODULE__, &(&1 |> Plug.Conn.put_status(429) |> Req.Test.json(%{})))
        end,
        fn ->
          Req.Test.stub(__MODULE__, &(&1 |> Plug.Conn.put_status(500) |> Req.Test.json(%{})))
        end,
        fn -> Req.Test.stub(__MODULE__, &Req.Test.transport_error(&1, :timeout)) end
      ]

      log =
        capture_log([level: :debug], fn ->
          for stub <- outcomes do
            stub.()
            SendSlackDM.perform(job(receipt!()))
          end

          SlackDM.deliver(
            receipt!(%{status: :pending, recipient: SlackDM.missing_recipient()}),
            %Context{event_id: "order.shipped"},
            channel(),
            []
          )
        end)

      assert log =~ "Slack DM"
      refute log =~ @token
    end
  end

  describe "the webhook transport is unchanged" do
    test ":slack is still the webhook transport, with the args it always had" do
      assert {:ok, Slack} = AshDispatch.Transport.Registry.module_for(:slack)
      assert {:ok, SlackDM} = AshDispatch.Transport.Registry.module_for(:slack_dm)

      receipt = %{id: "r1", content: %{notification_message: "Order 1 created"}}

      channel = %Channel{
        transport: :slack,
        audience: :team,
        webhook_url: "https://hooks.slack.test/services/T/B/x"
      }

      assert {:ok, args} = Slack.job_args(receipt, %Context{}, channel)

      assert args == %{
               "receipt_id" => "r1",
               "webhook_url" => "https://hooks.slack.test/services/T/B/x",
               "payload" => %{"text" => "Order 1 created"},
               "headers" => %{"Content-Type" => "application/json"}
             }
    end

    test "a :slack channel is still built for the webhook, with its URL" do
      context = %Context{event_id: "order.created", data: %{}, variables: %{}, metadata: %{}}

      channel = %Channel{
        transport: :slack,
        audience: :team,
        webhook_url: "https://hooks.slack.test/services/T/B/x",
        content: %{notification_message: "Order 1 created"}
      }

      {_status, attrs} = Dispatcher.build_receipt(context, channel, %{}, %{id: "u1"})

      assert attrs.content[:webhook_url] == "https://hooks.slack.test/services/T/B/x"
      assert attrs.content[:notification_message] == "Order 1 created"
      refute Map.has_key?(attrs.content, :slack_blocks)
    end
  end
end
