defmodule AshDispatch.MixProject do
  use Mix.Project

  @version "0.10.0-rc.1"
  @description "Event-driven notification system for Ash Framework with multiple transport types"
  @source_url "https://github.com/Vulcora/ash_dispatch"

  def project do
    [
      app: :ash_dispatch,
      version: @version,
      elixir: "~> 1.17",
      elixirc_paths: elixirc_paths(Mix.env()),
      compilers: Mix.compilers() ++ [:ash_dispatch],
      start_permanent: Mix.env() == :prod,
      description: @description,
      package: package(),
      deps: deps(),
      docs: docs(),
      source_url: @source_url,
      homepage_url: @source_url,
      name: "AshDispatch",
      consolidate_protocols: Mix.env() != :dev
    ]
  end

  def application do
    [
      extra_applications: [:logger]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      # Core dependencies
      {:ash, "~> 3.0"},
      {:ash_state_machine, "~> 0.2"},
      {:oban, "~> 2.12"},

      # Data layer (Postgres for persistent storage)
      {:ash_postgres, "~> 2.0"},
      # SAT solver for Ash policy validation
      {:picosat_elixir, "~> 0.2"},

      # Optional transport dependencies
      {:swoosh, "~> 1.16", optional: true},
      {:hackney, "~> 1.9 or ~> 4.0", optional: true},
      {:req, "~> 0.5", optional: true},
      {:ash_typescript, "~> 0.2", optional: true},
      # Called when present, never required: Resend webhook verification runs
      # behind Plug (which brings plug_crypto), and a custom topic names a
      # PubSub server. Declared so Hex can hold them to compatible versions.
      {:plug_crypto, "~> 1.2 or ~> 2.0", optional: true},
      # `AshDispatch.Plugs.ResendWebhook` and `.RawBodyReader` call Plug.Conn
      # at runtime and never reference it at compile time, so the library
      # compiles without it exactly as before.
      {:plug, "~> 1.14", optional: true},
      {:phoenix_pubsub, "~> 2.0", optional: true},
      # AshDispatch.Phoenix.LiveView (the on_mount hook) compiles only with it.
      {:phoenix_live_view, "~> 1.0", optional: true},

      # Igniter for code generation/installation
      {:igniter, "~> 0.5", optional: true},

      # Development and testing
      {:ex_doc, "~> 0.34", only: [:dev, :test], runtime: false},
      {:jason, "~> 1.2"},
      {:smokestack, "~> 0.8", only: [:test]},
      {:faker, "~> 0.18", only: [:test]}
    ]
  end

  defp package do
    [
      name: "ash_dispatch",
      licenses: ["MIT"],
      links: %{
        "GitHub" => @source_url
      },
      files: ~w(lib .formatter.exs mix.exs README.md LICENSE CHANGELOG.md)
    ]
  end

  defp docs do
    [
      main: "readme",
      source_ref: "v#{@version}",
      source_url: @source_url,
      formatters: ["html"],
      extras: [
        "README.md",
        "CHANGELOG.md",
        # Tutorials
        "lib/documentation/tutorials/getting-started.md",
        "lib/documentation/tutorials/manual-dispatch-and-events.md",
        # Topics
        "lib/documentation/topics/what-is-ash-dispatch.md",
        "lib/documentation/topics/architecture.md",
        "lib/documentation/topics/app-integration.md",
        "lib/documentation/topics/delivery-receipts.md",
        "lib/documentation/topics/localization.md",
        "lib/documentation/topics/priority.md",
        "lib/documentation/topics/phoenix-integration.md",
        "lib/documentation/topics/liveview.md",
        "lib/documentation/topics/counter-broadcasting.md",
        "lib/documentation/topics/configuration.md",
        "lib/documentation/topics/code-generation.md",
        "lib/documentation/topics/typescript-sdk.md",
        "lib/documentation/topics/generator.md",
        "lib/documentation/topics/recipient-resolution.md",
        "lib/documentation/topics/recipient-extractor.md",
        "lib/documentation/topics/user-preferences.md",
        "lib/documentation/topics/digests.md",
        "lib/documentation/topics/tenancy.md",
        "lib/documentation/topics/oban-configuration.md",
        "lib/documentation/topics/previews-and-testing.md",
        # DSL Reference
        "lib/documentation/dsls/DSL-AshDispatch-Resource.md"
      ],
      groups_for_extras: [
        Tutorials: ~r/documentation\/tutorials\/.*/,
        Topics: ~r/documentation\/topics\/.*/,
        "DSL Reference": ~r/documentation\/dsls\/.*/
      ],
      groups_for_modules: [
        Core: [
          AshDispatch,
          AshDispatch.Event,
          AshDispatch.Event.RecipientExtractor,
          AshDispatch.Dispatcher,
          AshDispatch.Context,
          AshDispatch.Clock,
          AshDispatch.Log,
          AshDispatch.Channel
        ],
        "Previews & Templates": [
          AshDispatch.Preview,
          AshDispatch.Preview.Rendered,
          AshDispatch.Event.Catalogue,
          AshDispatch.TemplateResolver,
          AshDispatch.StrictTemplates,
          AshDispatch.TemplateError
        ],
        "Delivery policy": [
          AshDispatch.Delivery,
          AshDispatch.DeliveryMode,
          AshDispatch.EligibleRecipient,
          AshDispatch.Gate,
          AshDispatch.Gate.Info,
          AshDispatch.Reason
        ],
        Tenancy: [
          AshDispatch.Tenancy,
          AshDispatch.Tenants,
          AshDispatch.Tenancy.Cron,
          AshDispatch.Tenancy.Job
        ],
        Transports: [
          AshDispatch.Transports.Email,
          AshDispatch.Transports.InApp,
          AshDispatch.Transports.SMS,
          AshDispatch.Transports.Webhook,
          AshDispatch.Transports.Discord,
          AshDispatch.Transports.Slack,
          AshDispatch.Transports.SlackDM,
          AshDispatch.Transports.SlackChannel,
          AshDispatch.SlackError
        ],
        "Email Backend": [
          AshDispatch.EmailBackend.Swoosh
        ],
        "Webhooks & Plugs": [
          AshDispatch.WebhookHandlers.Resend,
          AshDispatch.Plugs.ResendWebhook,
          AshDispatch.Plugs.RawBodyReader
        ],
        Workers: [
          AshDispatch.Transport.Queue,
          AshDispatch.Workers.SendEmail,
          AshDispatch.Workers.SendWebhook,
          AshDispatch.Workers.SendSlackDM,
          AshDispatch.Workers.SendSlackChannel,
          AshDispatch.Workers.AddSlackReaction,
          AshDispatch.Workers.RetryFailedDeliveries,
          AshDispatch.Workers.Prune,
          AshDispatch.Workers.Stranded,
          AshDispatch.Workers.FlushDigests
        ],
        Digests: [
          AshDispatch.Digest,
          AshDispatch.DigestRenderer,
          AshDispatch.DigestRenderer.Default
        ],
        Resources: [
          AshDispatch.Receipts,
          AshDispatch.Resources.DeliveryReceipt,
          AshDispatch.Resources.Notification,
          AshDispatch.Resources.Notification.Base,
          AshDispatch.Resources.Preference.Base,
          AshDispatch.Resources.EventCatalogue,
          AshDispatch.Resources.EventCatalogue.Base
        ],
        "Preferences & LiveView": [
          AshDispatch.UserPreference.Resource,
          AshDispatch.PolicyChecks.PreferenceWriter,
          AshDispatch.Phoenix.LiveView
        ],
        "Behaviours & Plugins": [
          AshDispatch.UserPreference,
          AshDispatch.Event.Interpolation
        ],
        "DSL & Extensions": [
          AshDispatch.Resource,
          AshDispatch.Resource.Dsl,
          AshDispatch.Dsl.Sections
        ],
        Testing: [
          AshDispatch.Test,
          AshDispatch.Sample,
          AshDispatch.Doctor,
          AshDispatch.Doctor.Error
        ]
      ],
      before_closing_head_tag: &before_closing_head_tag/1,
      before_closing_body_tag: &before_closing_body_tag/1
    ]
  end

  # Inject custom CSS for better docs appearance
  defp before_closing_head_tag(:html) do
    """
    <style>
      .sidebar-listNav-list > li > a.sidebar-projectName {
        font-size: 1.2em;
        font-weight: 700;
        color: #2563eb;
      }
      .content-inner h1, .content-inner h2, .content-inner h3 {
        border-bottom: 1px solid #e5e7eb;
        padding-bottom: 0.3em;
      }
    </style>
    """
  end

  defp before_closing_head_tag(_), do: ""

  defp before_closing_body_tag(:html) do
    """
    <script>
      // Add copy buttons to code blocks
      document.querySelectorAll('pre code').forEach(function(block) {
        if (!block.parentElement.querySelector('.copy-button')) {
          const button = document.createElement('button');
          button.className = 'copy-button';
          button.textContent = 'Copy';
          button.onclick = function() {
            navigator.clipboard.writeText(block.textContent);
            button.textContent = 'Copied!';
            setTimeout(() => button.textContent = 'Copy', 2000);
          };
          block.parentElement.style.position = 'relative';
          block.parentElement.appendChild(button);
        }
      });
    </script>
    """
  end

  defp before_closing_body_tag(_), do: ""
end
