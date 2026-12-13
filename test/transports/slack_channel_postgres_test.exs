defmodule AshDispatch.Transports.SlackChannelPostgresTest do
  @moduledoc """
  A `:slack_channel` post through the real receipt resource and a real
  `oban_jobs` table: what is stored about the token, the thread, Slack's error
  and the reaction. The ETS receipts in `slack_channel_test.exs` cannot show
  what a jsonb column or a job row holds.
  """
  use AshDispatch.Test.PerTenantCase, async: false

  alias AshDispatch.Channel
  alias AshDispatch.Context
  alias AshDispatch.Dispatcher
  alias AshDispatch.SlackError
  alias AshDispatch.Transports.SlackChannel
  alias AshDispatch.Workers.AddSlackReaction
  alias AshDispatch.Workers.SendSlackChannel
  alias AshDispatch.Workers.SendSlackDM

  @moduletag :postgres
  @moduletag :capture_log

  @env "ASH_DISPATCH_TEST_SLACK_BOT_TOKEN"
  @token "xoxb-0000-1111-s3cr3tB0tT0k3n"
  @tenant "tenant_a"

  setup do
    # Oban's own table, so a job is a row. As in
    # `AshDispatch.Transports.ObanJobIdTest`.
    PerTenant.Repo.query!("drop table if exists oban_jobs cascade")
    PerTenant.Repo.query!("drop type if exists oban_job_state cascade")

    PerTenant.Repo.query!(
      "create table if not exists schema_migrations (version bigint primary key, inserted_at timestamp)"
    )

    PerTenant.Repo.query!("delete from schema_migrations where version = 0")

    Ecto.Migrator.run(PerTenant.Repo, [{0, AshDispatch.Test.ObanMigration}], :up,
      all: true,
      log: false
    )

    start_supervised!(
      {Oban,
       name: Oban,
       repo: PerTenant.Repo,
       notifier: {Oban.Notifiers.Isolated, []},
       peer: {Oban.Peers.Isolated, [leader?: false]},
       plugins: [],
       queues: [],
       stager: false}
    )

    System.put_env(@env, @token)

    Application.put_env(:ash_dispatch, SendSlackDM, req_options: [plug: {Req.Test, __MODULE__}])

    on_exit(fn ->
      System.delete_env(@env)
      Application.delete_env(:ash_dispatch, SendSlackDM)
    end)

    :ok
  end

  defp slack(answers) do
    Req.Test.stub(__MODULE__, fn conn ->
      "/api/" <> method = conn.request_path
      Req.Test.json(conn, Map.fetch!(answers, method))
    end)
  end

  defp dispatch!(content) do
    context = %Context{
      event_id: "order.paid",
      data: %{},
      variables: %{},
      metadata: %{},
      tenant: @tenant
    }

    channel = %Channel{
      transport: :slack_channel,
      audience: :team,
      metadata: %{bot_token_env: @env, channel_id: "C0123456789"},
      content: content
    }

    {:ok, _} = Dispatcher.dispatch_channel(context, channel, %{})
    [receipt] = receipts(@tenant)
    receipt
  end

  defp job!(worker) do
    import Ecto.Query, only: [from: 2]
    name = inspect(worker)
    PerTenant.Repo.one!(from(j in Oban.Job, where: j.worker == ^name))
  end

  test "a post, its thread and its reaction" do
    slack(%{
      "chat.postMessage" => %{
        "ok" => true,
        "channel" => "C0123456789",
        "ts" => "1700000000.000100"
      },
      "reactions.add" => %{"ok" => true}
    })

    receipt =
      dispatch!(%{
        notification_message: "Order 1 was paid",
        slack_thread_ts: "1699999999.000900",
        slack_reaction: "tada"
      })

    job = job!(SendSlackChannel)
    assert receipt.status == :scheduled
    assert receipt.oban_job_id == job.id
    assert job.args["tenant"] == @tenant
    assert job.args["bot_token_env"] == @env

    assert :ok = SendSlackChannel.perform(job)
    assert [%{status: :sent} = sent] = receipts(@tenant)
    assert sent.provider_id == "1700000000.000100"
    assert SlackChannel.thread_ts(sent) == "1699999999.000900"

    # The reaction is a job that exists only now, and the post is already sent.
    assert :ok = AddSlackReaction.perform(job!(AddSlackReaction))
    assert [reacted] = receipts(@tenant)
    assert reacted.status == :sent
    assert reacted.provider_response["reactions"] == %{"tada" => %{"status" => "added"}}
    assert reacted.provider_response["ts"] == "1700000000.000100"

    assert no_token_stored?()
  end

  test "Slack's error and its class are stored on the failed receipt" do
    slack(%{"chat.postMessage" => %{"ok" => false, "error" => "invalid_auth"}})
    dispatch!(%{notification_message: "Order 1 was paid"})

    assert {:cancel, _} = SendSlackChannel.perform(job!(SendSlackChannel))

    assert [failed] = receipts(@tenant)
    assert failed.status == :failed_permanent
    assert failed.error_message == "slack chat.postMessage: invalid_auth"
    assert failed.provider_response["error"] == "invalid_auth"
    assert failed.provider_response["needs_human"] == true
    assert SlackError.of(failed) == %{code: "invalid_auth", class: :token, needs_human: true}

    assert no_token_stored?()
  end

  # Every stored byte of both tables, not the fields this test thought of.
  defp no_token_stored? do
    for table <- ["oban_jobs", "#{@tenant}.pt_receipts"] do
      %{rows: rows} = PerTenant.Repo.query!("select row_to_json(t)::text from #{table} t")
      assert rows != []
      refute Enum.any?(rows, fn [row] -> row =~ "xoxb-" end)
    end

    true
  end
end
