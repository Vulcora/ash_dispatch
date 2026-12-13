defmodule AshDispatch.SlackError do
  @moduledoc """
  Slack's own error codes, and which of them a person has to fix.

  Slack answers HTTP 200 with `ok: false` and a code (`not_in_channel`,
  `invalid_auth`, …). The code is kept word for word. This module says what
  kind of problem it is, so a host can show "invite the bot to the channel"
  or pause on a revoked token without keeping a list of its own.

      AshDispatch.SlackError.of(receipt)
      #=> %{code: "not_in_channel", class: :channel, needs_human: true}

  `of/1` reads a failed `:slack_channel` or `:slack_dm` receipt. A
  `:slack_channel` receipt also stores the same facts in
  `provider_response`, for a query in SQL:

      %{
        "error" => "not_in_channel",
        "method" => "chat.postMessage",
        "class" => "channel",
        "needs_human" => true
      }

  ## The classes

  | Class | Examples | Needs a person |
  |---|---|---|
  | `:token` | `invalid_auth`, `token_revoked`, `account_inactive`, `missing_scope` | yes: the token or the app's scopes |
  | `:channel` | `not_in_channel`, `channel_not_found`, `is_archived` | yes: invite the bot, or change the channel |
  | `:recipient` | `user_not_found`, `user_disabled` | no: that person cannot be reached |
  | `:ratelimited` | `ratelimited` | no: sent again after `Retry-After` |
  | `:transient` | `internal_error`, `service_unavailable` | no: retried |
  | `:transport` | an HTTP error, a timeout (no code from Slack) | no |
  | `:other` | `msg_too_long`, `invalid_blocks`, any unknown code | no |
  """

  alias AshDispatch.ContentMap

  @type class ::
          :token | :channel | :recipient | :ratelimited | :transient | :transport | :other

  @token ~w(invalid_auth not_authed account_inactive token_revoked token_expired
            missing_scope not_allowed_token_type no_permission access_denied
            org_login_required ekm_access_denied team_access_not_granted)

  @channel ~w(not_in_channel channel_not_found is_archived restricted_action
              restricted_action_read_only_channel restricted_action_thread_only_channel
              method_not_supported_for_channel_type)

  @recipient ~w(user_not_found user_disabled user_not_visible cannot_dm_bot)

  # Slack's own transient errors: `ok: false`, but "not now" rather than
  # "not ever". Everything else Slack answers `ok: false` with is about the
  # request itself, and sending it again gets the same answer.
  # `AshDispatch.Workers.SendSlackDM.permanent?/1` reads this list.
  @transient ~w(internal_error fatal_error service_unavailable request_timeout)

  @doc "The kind of problem a Slack error code is."
  @spec class(String.t()) :: class()
  def class(code) when code in @token, do: :token
  def class(code) when code in @channel, do: :channel
  def class(code) when code in @recipient, do: :recipient
  def class("ratelimited"), do: :ratelimited
  def class(code) when code in @transient, do: :transient
  def class(code) when is_binary(code), do: :other

  @doc """
  Whether a person has to do something before the same call can succeed:
  replace the token, add a scope, invite the bot.
  """
  @spec needs_human?(String.t()) :: boolean()
  def needs_human?(code), do: class(code) in [:token, :channel]

  @doc """
  The Slack error on a failed receipt, or `nil` when there is none: the
  receipt did not fail, or Slack never answered with a code.
  """
  @spec of(map()) :: %{code: String.t(), class: class(), needs_human: boolean()} | nil
  def of(%{status: status} = receipt) when status in [:failed, :failed_permanent] do
    case stored(receipt) || from_message(Map.get(receipt, :error_message)) do
      nil -> nil
      code -> %{code: code, class: class(code), needs_human: needs_human?(code)}
    end
  end

  def of(_receipt), do: nil

  defp stored(receipt) do
    case ContentMap.get_content(Map.get(receipt, :provider_response), :error) do
      code when is_binary(code) and code != "" -> code
      _ -> nil
    end
  end

  # "slack chat.postMessage: not_in_channel", with or without what
  # conversations.join answered after a semicolon.
  defp from_message("ratelimited:" <> _), do: "ratelimited"

  defp from_message("slack " <> _ = message) do
    case Regex.run(~r/\Aslack [\w.]+: ([a-z0-9_]+)(?:;|\z)/, message) do
      [_, code] -> code
      nil -> nil
    end
  end

  defp from_message(_message), do: nil

  @doc false
  # What a failed call leaves on the receipt. `scrub` removes the token from
  # anything Slack wrote.
  @spec details(map(), (String.t() -> String.t())) :: map()
  def details(%{kind: :ratelimited} = failure, _scrub),
    do: coded("ratelimited", Map.get(failure, :method))

  def details(%{kind: :slack, error: error} = failure, scrub) do
    details = coded(scrub.(error), failure.method)

    case failure do
      %{join: %{kind: :slack, error: join}} -> Map.put(details, "join_error", scrub.(join))
      _ -> details
    end
  end

  def details(failure, _scrub) do
    %{
      "method" => Map.get(failure, :method),
      "class" => "transport",
      "needs_human" => false
    }
  end

  defp coded(code, method) do
    %{
      "error" => code,
      "method" => method,
      "class" => Atom.to_string(class(code)),
      "needs_human" => needs_human?(code)
    }
  end
end
