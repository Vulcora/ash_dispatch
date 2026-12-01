defmodule AshDispatch.Event do
  @moduledoc """
  Behaviour and DSL for defining events.

  Events represent business occurrences that trigger notifications across
  multiple channels (email, in-app, Discord, etc.).

  ## Usage

  Define an event module:

      defmodule MyApp.Events.Orders.Created do
        use AshDispatch.Event

        dispatch do
          id "orders.created"
          domain :orders

          channels do
            channel :in_app, :user, time: :immediate
            channel :email, :user, time: 5.minutes(), skip_if_read: true
          end

          content do
            subject "Your order has been created"
            notification_title "Order created"
            notification_message "Order #\{\{order_number\}\} has been created"
          end
        end

        # Override for complex logic:
        def prepare_template_assigns(context, channel) do
          %{
            order_number: format_order_id(context.data.order)
          }
        end
      end

  ## Callbacks

  All callbacks are optional with sensible defaults. Override only what you need:

  ### Required (if not in DSL)
  - `id/0` - Event identifier
  - `channels/1` - List of delivery channels

  ### Content
  - `subject/2` - Email subject
  - `from/2` - Email from address
  - `notification_title/2` - In-app notification title
  - `notification_message/2` - In-app notification message

  ### Metadata
  - `domain/0` - Event domain
  - `category/1` - Email preference category
  - `user_configurable?/1` - Can users opt-out?
  - `notification_type/1` - Notification type (:info, :success, :warning, :error)

  ### Advanced
  - `recipients/2` - Get recipients for channel
  - `prepare_template_assigns/2` - Prepare template variables
  - `sample_data/0` - Sample data for previews
  - `generate_send_variables/2` - Generate real data for sending (tokens, URLs, etc.)
  - `counters/2` - Counters to broadcast

  See behaviour documentation for complete list.
  """

  alias AshDispatch.{Channel, Context}
  alias Spark.Dsl.Extension

  @type event_id :: String.t()
  @type context :: Context.t()
  @type channel :: Channel.t()
  @type recipient :: map()
  @type recipients :: [recipient()]

  # Behaviour callbacks

  @doc """
  Returns the unique event identifier.

  ## Example
      def id, do: "orders.created"
  """
  @callback id() :: event_id()

  @doc """
  Returns the event version (for future use).
  """
  @callback version() :: pos_integer()

  @doc """
  Returns the domain this event belongs to.

  ## Example
      def domain, do: :orders
  """
  @callback domain() :: atom()

  @doc """
  Returns the list of delivery channels for this event.

  ## Example
      def channels(_context) do
        [
          %Channel{transport: :in_app, audience: :user},
          %Channel{transport: :email, audience: :user, time: {:in, 300}}
        ]
      end
  """
  @callback channels(context()) :: [channel()]

  @doc """
  Returns the recipients for a specific channel.

  Default implementation delegates to RecipientResolver.from_audience/2.
  """
  @callback recipients(context(), channel()) :: recipients()

  @doc """
  Returns the email preference category for this event.

  Maps to UserEmailPreferences field. If nil, email is not user-configurable.
  """
  @callback category(context()) :: String.t() | nil

  @doc """
  Whether users can opt-out of this event via email preferences.
  """
  @callback user_configurable?(context()) :: boolean()

  @doc """
  Whether this event requires user action.
  """
  @callback action_required?(context()) :: boolean()

  @doc """
  Notification type for UI styling.
  """
  @callback notification_type(context()) :: :info | :success | :warning | :error

  @doc """
  Email subject line.

  Can be overridden per-channel via pattern matching:

      def subject(_ctx, %Channel{audience: :user}), do: "Your order"
      def subject(_ctx, %Channel{audience: :admin}), do: "New order"
  """
  @callback subject(context(), channel()) :: String.t()

  @typedoc """
  An email attachment: raw binary `data` plus metadata. The transport
  base64-encodes `data` for JSONB Oban args; the email backend decodes and
  attaches it (e.g. via `Swoosh.Email.attachment/2`).

  Optional keys:

  - `:type` - `:attachment` (the default when absent) sends a regular
    downloadable attachment; `:inline` embeds the file in the message body so
    it renders without the recipient approving a download.
  - `:cid` - Content-ID an `:inline` attachment is referenced by from the HTML
    template (`<img src="cid:...">`). Defaults to `:filename` when absent.
    Ignored for `:attachment`.
  """
  @type attachment :: %{
          required(:filename) => String.t(),
          required(:content_type) => String.t(),
          required(:data) => binary(),
          optional(:type) => :inline | :attachment,
          optional(:cid) => String.t()
        }

  @doc """
  Email attachments for a channel (optional).

  Return a list of `t:attachment/0` maps. Events without this callback send no
  attachments. Only the email transport consults it.

      def attachments(context, %Channel{transport: :email}) do
        [%{filename: "invoice.pdf", content_type: "application/pdf", data: pdf_binary}]
      end

  ## Inline images (CID)

  Add `type: :inline` to embed an image in the message body instead of
  appending it as a download, then reference it from the HTML template by its
  Content-ID:

      def attachments(_context, %Channel{transport: :email}) do
        [
          %{
            filename: "logo.png",
            content_type: "image/png",
            data: File.read!("priv/static/images/logo.png"),
            type: :inline
          }
        ]
      end

      # templates/email.html.heex
      # <img src="cid:logo.png" alt="Logo" />

  The Content-ID defaults to `:filename`; pass `cid: "logo"` to reference the
  same image as `<img src="cid:logo" />` instead.
  """
  @callback attachments(context(), channel()) :: [attachment()]

  @doc """
  Email from address as {name, email} tuple.
  """
  @callback from(context(), channel()) :: {String.t(), String.t()}

  @doc """
  The email's reply address — `Reply-To` — or `nil` for none.

  ## Why it exists

  The sender (`from/2`) is the organisation: an address that often does not
  accept replies. But an email WRITTEN by a person — *"we're moving our
  meeting"*, *"here's your quote"* — invites an answer, and without a reply
  header that answer lands in `noreply@` and is read by nobody.

  Until 0.8.1 there was no way at all. One consumer worked around it with a
  proxy in front of the Swoosh backend that looked the sender up in the
  database by recipient plus subject, per email — a second state machine
  beside the library's, and one read per send. That is a symptom of a missing
  callback, not a design.

  ## Shape

      def reply_to(context, %Channel{transport: :email}) do
        context.data.meeting.user.email
      end

      def reply_to(_context, _channel), do: nil

  The default is `nil`, i.e. today's behaviour. Anything that is not a string
  is ignored: an email without a reply header is cheaper than an email that
  never leaves.

  The value is carried in `receipt.content` and not only in the job's args.
  Two reasons: a retry builds its args from the receipt
  (`SendEmail.new_for_receipt/1`) and would otherwise lose the header — the
  same trap attachments already have special handling for — and the field
  becomes readable afterwards, so a consumer can MEASURE that the reply path
  was actually set.
  """
  @callback reply_to(context(), channel()) :: String.t() | nil

  @doc """
  Extra email headers — a map of header name to value — or `%{}` for none.

  ## Why it exists

  Some headers belong to the letter rather than to the transport. The common
  one is `X-Entity-Ref-ID`: Gmail threads mails with the same subject from the
  same sender into one conversation, which buries the third "Your booking is
  confirmed" under the first two. A header that is unique per letter keeps
  them apart.

      def headers(context, %Channel{transport: :email}) do
        %{"X-Entity-Ref-ID" => context.data.booking.id}
      end

      def headers(_context, _channel), do: %{}

  Names are strings (or atoms), values strings or integers. Anything else,
  a value with a line break, and the headers the library sets itself (`To`,
  `From`, `Subject`, `Reply-To`, …) are dropped with a warning — the envelope
  has callbacks of its own, and an email without a header is cheaper than an
  email that never leaves.

  The headers are stored in `receipt.content`, so a retry keeps them, and they
  reach the email backend as `:headers` (`AshDispatch.EmailBackend.Swoosh`
  adds each with `Swoosh.Email.header/3`).
  """
  @callback headers(context(), channel()) :: %{String.t() => String.t()}

  @doc """
  In-app notification title.
  """
  @callback notification_title(context(), channel()) :: String.t()

  @doc """
  In-app notification message.
  """
  @callback notification_message(context(), channel()) :: String.t()

  @doc """
  In-app notification action button label.
  """
  @callback action_label(context(), channel()) :: String.t() | nil

  @doc """
  In-app notification action URL.
  """
  @callback action_url(context(), channel()) :: String.t() | nil

  @doc """
  The module's OWN content keys — whatever the receiver can render and the
  library knows nothing about.

  ## Why it exists

  A transport's content is a closed list: `:in_app` carries a title, a body
  and a way onward, `:webhook` the same, `:email` its bodies. That is enough
  while the receiver is a notification list. It is not enough when the
  receiver is a Slack surface that can render facts in two columns, several
  buttons and an icon — without this, every new key of that kind is a change
  to the library.

  Return a map. The keys land in `receipt.content` and travel in the envelope
  like everything else.

      def extra_content(context, %Channel{audience: :slack_channel}) do
        %{
          slack_icon: "contract",
          slack_fields: [%{label: "Amount", value: "13,995"}],
          slack_buttons: [%{text: "Open customer", url: customer_link(context)}]
        }
      end

      def extra_content(_context, _channel), do: %{}

  ## What it may NOT do

  The addition is merged BELOW the transport's own keys. A module returning
  `%{message: ...}` here therefore does not overwrite
  `notification_message/2` — anyone wanting to change the body already has a
  callback for that. The addition is for what is missing, never for rewriting
  what is there.

  The library does NOT validate the content: the keys are an agreement between
  sender and receiver, and a transport that does not recognise them carries
  them unchanged. The receiver must therefore tolerate junk — see the
  consumer's own entry point.
  """
  @callback extra_content(context(), channel()) :: map()

  @doc """
  Prepare additional template assigns.

  Return a map that will be available in templates.

  ## Example
      def prepare_template_assigns(context, channel) do
        %{
          order_number: format_order_id(context.data.order),
          order_url: build_url(context.data.order, channel)
        }
      end
  """
  @callback prepare_template_assigns(context(), channel()) :: map()

  @doc """
  Sample data for event previews.

  Return a map with sample data matching the expected event data structure.

  ## Example
      def sample_data do
        %{
          order: MyApp.Factory.build(MyApp.Orders.Order),
          user: MyApp.Factory.build(MyApp.Accounts.User)
        }
      end
  """
  @callback sample_data() :: map()

  @doc """
  Seeded sample data for event previews.

  `opts` carries `seed: integer`. The same seed must give the same data, so a
  preview that was "shuffled" can be reproduced — a link with the seed in it
  shows the letter its sender saw. `AshDispatch.Preview` also seeds the
  process's `:rand` state with it before calling, so data drawn from `:rand`
  (directly, or through a library built on it) is reproducible without any
  work here.

  The default calls `sample_data/0`, so an event that only defines that keeps
  working unchanged.

  ## Example
      def sample_data(seed: seed) do
        names = ~w(Alva Hugo Maja Elias)

        %{customer: %{name: Enum.at(names, rem(seed, length(names)))}}
      end

  ## Sample variables (since 0.10.0)

  A preview never runs `generate_send_variables/2` — that is where events mint
  reset tokens and invitation links, and a preview must create none — so a
  letter whose template prints such a variable had nowhere to get a plausible
  one. The only way round it was to smuggle the variables into the data under
  a key and unpack them again on the rendering side.

  Answer both instead:

      def sample_data(seed: _seed) do
        %{
          data: %{user: %{email: "alva@example.com"}},
          variables: %{reset_url: "https://example.test/reset/sample-token"}
        }
      end

  A caller's own `variables:` still wins over these. The form is recognised by
  its keys being **exactly** `:data` and `:variables` — both of them, so write
  `variables: %{}` when there are none. An event whose own data key happens to
  be `:data` is then still the old form, and its record is not mistaken for a
  wrapper.
  """
  @callback sample_data(keyword()) :: map()

  @doc """
  What this event is, in words, for the page where somebody picks a letter to
  send.

  Optional, and deliberately NOT defaulted by `use AshDispatch.Event`: an
  event that does not write one is listed exactly as it was before 0.10.0,
  with `nil` where this would be. Surfaced by `AshDispatch.Preview.events/0`
  and by `AshDispatch.Resources.EventCatalogue`.

  Every field is optional prose. See `AshDispatch.Event.Catalogue`.

  ## Example
      @impl true
      def catalogue do
        %{
          name: "Booking reminder",
          description: "Sent the day before a booking, to the guest.",
          trigger: "Automatically, 24 hours before the start time.",
          audience: "The guest who made the booking.",
          group: "Bookings",
          instruction: "Send by hand only if the guest says they never got it."
        }
      end
  """
  @callback catalogue() :: map() | keyword()

  @doc """
  Counters to broadcast when this event creates notifications.

  Return list of counter atoms for specific channel.

  ## Example
      def counters(_ctx, %Channel{transport: :in_app, audience: :user}) do
        [:pending_orders, :cart_items]
      end

      def counters(_ctx, _channel), do: []
  """
  @callback counters(context(), channel()) :: [atom()]

  @doc """
  Whether this event is applicable for a specific user.

  Used by manual trigger to filter events based on user state.
  For example, only show email confirmation event if user is not confirmed.

  This callback is **only** used for filtering the manual trigger event list
  in admin UIs. It does NOT affect normal event dispatch.

  ## Example
      # Only show in manual trigger if user hasn't confirmed
      def applicable_for_user?(user) do
        is_nil(user.confirmed_at)
      end

      # Only show if user is archived
      def applicable_for_user?(user) do
        not is_nil(user.archived_at)
      end
  """
  @callback applicable_for_user?(user :: term()) :: boolean()

  @doc """
  Required resources for manual trigger.

  Declares which resources this event needs to render properly, along with
  optional Ash filters to restrict which records can be selected.

  Used by manual trigger UIs to show resource selectors. For example, an
  "order processed" event needs an Order resource, and should only show
  orders with status: :processed.

  Returns a keyword list where:
  - Key is the data key (e.g., :order, :ticket)
  - Value is either:
    - Just the resource module: `ProductOrder`
    - Tuple with module and filter: `{ProductOrder, filter: [status: :processed]}`

  ## Examples

      # Event needs an order, any status
      def required_resources do
        [order: MyApp.Orders.ProductOrder]
      end

      # Event needs a processed order only
      def required_resources do
        [order: {MyApp.Orders.ProductOrder, filter: [status: :processed]}]
      end

      # Event needs multiple resources
      def required_resources do
        [
          order: {MyApp.Orders.ProductOrder, filter: [status: :completed]},
          user: MyApp.Accounts.User
        ]
      end

      # Event needs no resources (just user context)
      def required_resources do
        []
      end

  The filter keyword list is passed directly to Ash queries, supporting any
  valid Ash filter syntax.
  """
  @callback required_resources() :: keyword(module() | {module(), keyword()})

  @doc """
  Returns the primary resource module for this event.

  This is used by the manual trigger system to know what resource to load.
  Mirrors the DSL pattern where events are defined on a resource.

  ## Example

      def resource, do: MyApp.Accounts.User
  """
  @callback resource() :: module()

  @doc """
  Returns the key to use for the resource in context.data.

  Defaults to deriving from the resource module name if not specified.

  ## Example

      def data_key, do: :user
  """
  @callback data_key() :: atom()

  @doc """
  Generate real variables for actual event dispatch (manual triggers, etc.).

  This callback is called when actually sending an event, allowing events to
  generate real data (tokens, URLs, etc.) instead of using sample data from
  `sample_data/0`.

  The callback receives:
  - `context` - The event context with loaded resource data
  - `opts` - The current variables map passed to dispatch

  Returns:
  - `{:ok, enhanced_opts}` - Success with enhanced variables map
  - `{:error, reason}` - Failure (will abort dispatch, not send with sample data)

  ## When it's called

  - **Manual triggers**: Always called when sending (not previewing)
  - **Normal dispatch**: Only called if variables are missing
  - **Previews**: Never called (uses `sample_data/0` instead)

  ## Security Note

  **IMPORTANT**: For security-critical events (password reset, magic links, invitations),
  always return `{:error, reason}` if token generation fails. Never send emails with
  sample/fallback tokens - this creates a security vulnerability!

  ## Example

  For password reset events that need real JWT tokens:

      def generate_send_variables(context, opts) do
        user = context.data[:user]

        # Only generate if not already provided
        if user && not Map.has_key?(opts, :reset_token) do
          case generate_password_reset_token(user) do
            {:ok, token} ->
              {:ok, Map.put(opts, :reset_token, token)}

            {:error, reason} ->
              # SECURITY: Fail dispatch instead of sending sample token!
              {:error, "Failed to generate password reset token: \#{inspect(reason)}"}
          end
        else
          {:ok, opts}
        end
      end

      defp generate_password_reset_token(user) do
        AshAuthentication.Jwt.token_for_user(user, %{
          purpose: :password_reset,
          token_lifetime: {24, :hours}
        })
      end

  For invitation events:

      def generate_send_variables(context, opts) do
        invited_user = context.data[:invited_user]

        if invited_user && not Map.has_key?(opts, :invitation_token) do
          case generate_invitation_token(invited_user) do
            {:ok, token} ->
              {:ok, Map.put(opts, :invitation_token, token)}

            {:error, reason} ->
              {:error, "Failed to generate invitation token: \#{inspect(reason)}"}
          end
        else
          {:ok, opts}
        end
      end

  ## Best practices

  - Always check if variable already exists before generating
  - Return `{:error, reason}` on generation failure for security-critical data
  - Use this for secure tokens, dynamic URLs, or time-sensitive data
  - Don't duplicate logic from normal action flows - they can provide variables directly
  - **Single Source of Truth**: Keep token generation logic ONLY in this callback,
    not scattered across RPC actions, senders, or other entry points
  """
  @callback generate_send_variables(context(), map()) :: {:ok, map()} | {:error, String.t()}

  @doc """
  Returns the URL path to the source resource for this event.

  This callback enables linking delivery receipts back to their source resources
  (e.g., linking an "order created" receipt to the order itself).

  The callback receives:
  - `context` - The event context with loaded resource data
  - `channel` - The channel being dispatched to (allows audience-specific paths)

  Returns:
  - `String.t()` - The URL path (e.g., "/admin/orders/uuid-here")
  - `nil` - If no source URL is applicable

  ## Pattern Matching on Audience

  Different audiences typically have different paths to the same resource:

      @impl true
      def source_url(context, %{audience: :admin}) do
        path = Application.get_env(:my_app, :app_paths)[:admin][:order]
        String.replace(path, ":id", to_string(context.data.order.id))
      end

      def source_url(context, %{audience: :user}) do
        path = Application.get_env(:my_app, :app_paths)[:user][:order]
        String.replace(path, ":id", to_string(context.data.order.id))
      end

      def source_url(_context, _channel), do: nil

  ## Usage

  The URL is computed at runtime via a calculation on DeliveryReceipt. This allows
  the same receipt to show different URLs based on who is viewing (admin vs user).

  To load the source URL on a receipt:

      receipt = Ash.load!(receipt, [:source_url])

  The calculation uses `source_type` and `source_id` (persisted on the receipt) to
  look up the event module and call this callback.
  """
  @callback source_url(context(), channel()) :: String.t() | nil

  @doc """
  A condition on the event: does it go out at all?

  Asked at dispatch, once per channel, and again at the moment of sending — the
  second ask is what makes it work for a delayed delivery. When it closes, a
  `:skipped` receipt exists for every channel that would have been used, each
  carrying the reason.

      @impl true
      def gate(%AshDispatch.Gate.Info{} = info) do
        case MyApp.Bookings.fetch(info.source_id) do
          {:ok, %{cancelled_at: nil}} -> true
          {:ok, _booking} -> {false, "the booking was cancelled"}
          :error -> {false, "the booking is gone"}
        end
      end

  Only `true` and `:ok` let the event out; a gate that raises closes it. The
  `gate:` option in the resource DSL wins over this callback. See
  `AshDispatch.Gate` for the full contract — it has more to say about what the
  struct carries at each stage than fits here.

  Unlike `c:should_send?/2`, which drops a channel without a trace, this leaves
  a record.
  """
  @callback gate(info :: AshDispatch.Gate.Info.t()) ::
              true | false | nil | :ok | {:ok, boolean()} | {false, String.t()} | {:error, term()}

  @doc """
  What this email contributes to a digest (`time: {:digest, window}` on the
  channel, see `AshDispatch.Digest`). Optional.

  Return a map; string or atom keys. The default renderer reads `title`,
  `summary`, `url` and `label` (the link's text); a host renderer may read
  anything else it puts here. Missing keys fall back to the email's subject
  (`title`) and the first paragraph of its text body (`summary`).

  Called once, when the email is batched — the item is stored on the receipt
  like the rest of the letter, so the digest says what the event said then.

      def digest_item(context, _channel) do
        %{
          title: "Order \#{context.data.order.number} shipped",
          summary: "Tracking: \#{context.data.order.tracking_number}",
          url: order_url(context.data.order),
          label: "Track the parcel"
        }
      end
  """
  @callback digest_item(context(), channel()) :: map()

  # Optional advanced callbacks
  @callback template_variant(context(), channel()) :: atom() | nil
  @callback should_send?(context(), channel()) :: boolean()
  @callback prepare_data(any(), any()) :: map()
  @callback enrich_context(context(), channel()) :: context()

  # Define as optional
  @optional_callbacks [
    version: 0,
    domain: 0,
    category: 1,
    user_configurable?: 1,
    action_required?: 1,
    notification_type: 1,
    subject: 2,
    from: 2,
    reply_to: 2,
    notification_title: 2,
    notification_message: 2,
    action_label: 2,
    action_url: 2,
    extra_content: 2,
    attachments: 2,
    digest_item: 2,
    prepare_template_assigns: 2,
    sample_data: 0,
    sample_data: 1,
    # Not defaulted by the `use` macro on purpose: `function_exported?` has to
    # tell "this event describes itself" from "this event does not", and a
    # default would make every event answer an empty description.
    catalogue: 0,
    headers: 2,
    generate_send_variables: 2,
    source_url: 2,
    counters: 2,
    applicable_for_user?: 1,
    required_resources: 0,
    resource: 0,
    data_key: 0,
    template_variant: 2,
    should_send?: 2,
    gate: 1,
    prepare_data: 2,
    enrich_context: 2
  ]

  # Spark DSL Extension
  use Extension,
    sections: [AshDispatch.Dsl.Sections.dispatch_section()],
    transformers: [
      AshDispatch.Dsl.Transformers.InferEventId,
      AshDispatch.Dsl.Transformers.SetDefaults,
      AshDispatch.Dsl.Transformers.ValidateChannels
    ]

  @doc false
  defmacro __using__(opts) do
    transports = Keyword.get(opts, :transports, [])
    custom_topic_opts = Keyword.get(transports, :custom_topic)

    transport_quoted =
      if custom_topic_opts do
        AshDispatch.Event.CustomTopic.inject(custom_topic_opts)
      else
        nil
      end

    quote do
      @behaviour AshDispatch.Event

      use Spark.Dsl, default_extensions: [extensions: [unquote(__MODULE__)]]

      import AshDispatch.Channel, only: [channel: 2, channel: 3]

      unquote(transport_quoted)

      # Default implementations that read from DSL first, then fallback

      @impl true
      def id do
        # Try to read from DSL
        case safe_get_dsl_opt(:id, [:dispatch]) do
          nil ->
            # Fallback: derive from module name
            __MODULE__
            |> Module.split()
            |> List.last()
            |> Macro.underscore()

          id ->
            id
        end
      end

      @impl true
      def version, do: 1

      @impl true
      def domain do
        safe_get_dsl_opt(:domain, [:dispatch])
      end

      @impl true
      def channels(context) do
        # Read channel entities from DSL (if module has DSL)
        if function_exported?(__MODULE__, :spark_is, 0) do
          case Spark.Dsl.Extension.get_entities(__MODULE__, [:dispatch, :channels]) do
            [] -> []
            channels -> channels
          end
        else
          []
        end
      rescue
        _ -> []
      end

      @impl true
      def recipients(context, channel) do
        # Smart default: automatically resolve recipients based on audience
        # Uses Ash introspection - no hardcoded patterns needed
        AshDispatch.Event.Helpers.resolve_recipients_for_audience(context, channel)
      end

      @impl true
      def category(_context) do
        safe_get_dsl_opt(:category, [:dispatch])
      end

      @impl true
      def user_configurable?(_context) do
        case safe_get_dsl_opt(:user_configurable?, [:dispatch]) do
          nil -> true
          value -> value
        end
      end

      @impl true
      def action_required?(_context) do
        case safe_get_dsl_opt(:action_required?, [:dispatch, :metadata]) do
          nil -> false
          value -> value
        end
      end

      @impl true
      def notification_type(_context) do
        case safe_get_dsl_opt(:notification_type, [:dispatch, :metadata]) do
          nil -> :info
          value -> value
        end
      end

      @impl true
      def subject(context, channel) do
        # Try DSL first (only if module has DSL configured)
        case safe_get_dsl_opt(:subject) do
          nil ->
            __static_subject()

          subject ->
            AshDispatch.Event.Interpolation.interpolate(subject, context, channel, __MODULE__)
        end
      end

      @impl true
      def from(_context, _channel) do
        from_name = safe_get_dsl_opt(:from_name)
        from_email = safe_get_dsl_opt(:from_email)

        case {from_name, from_email} do
          {nil, nil} ->
            __static_from()

          {name, email} ->
            {name || AshDispatch.Config.default_from_name(),
             email || AshDispatch.Config.default_from_email()}
        end
      end

      @impl true
      def notification_title(context, channel) do
        case safe_get_dsl_opt(:notification_title) do
          nil ->
            __static_notification_title()

          title ->
            AshDispatch.Event.Interpolation.interpolate(title, context, channel, __MODULE__)
        end
      end

      @impl true
      def notification_message(context, channel) do
        case safe_get_dsl_opt(:notification_message) do
          nil ->
            __static_notification_message()

          message ->
            AshDispatch.Event.Interpolation.interpolate(message, context, channel, __MODULE__)
        end
      end

      @impl true
      def action_label(_context, _channel) do
        safe_get_dsl_opt(:action_label)
      end

      @impl true
      def action_url(context, channel) do
        case safe_get_dsl_opt(:action_url) do
          nil -> nil
          url -> AshDispatch.Event.Interpolation.interpolate(url, context, channel, __MODULE__)
        end
      end

      @impl true
      # No reply address by default — the email looks as it did before 0.8.1.
      # Anyone writing an email in a person's name overrides this.
      def reply_to(_context, _channel), do: nil

      @impl true
      # No extra keys by default. Anyone wanting to contribute something the
      # receiver can render — facts, buttons, an icon — overrides this.
      def extra_content(_context, _channel), do: %{}

      @impl true
      def prepare_template_assigns(_context, _channel), do: %{}

      @impl true
      def sample_data, do: %{}

      @impl true
      # Unseeded by default: an event that only defines `sample_data/0` keeps
      # it, whatever the seed. `AshDispatch.Preview` has already seeded
      # `:rand`, so data drawn from it is reproducible anyway.
      def sample_data(_opts), do: sample_data()

      @impl true
      # No extra headers by default — the email looks as it did before 0.8.6.
      def headers(_context, _channel), do: %{}

      @impl true
      def counters(_context, _channel) do
        # Read from DSL counter broadcasts
        # For now, return empty list
        []
      end

      @impl true
      def applicable_for_user?(user) do
        # Try DSL filter first
        case safe_get_dsl_opt(:manual_trigger_filter, [:dispatch]) do
          nil ->
            # No DSL filter, default to true (show for all users)
            true

          filter ->
            # Use Ash query engine to evaluate filter against user
            AshDispatch.Event.Helpers.evaluate_user_filter(user, filter)
        end
      end

      @impl true
      def required_resources do
        # Default: event requires no additional resources beyond user context
        # Override to declare required resources with optional filters
        []
      end

      @impl true
      def template_variant(_context, _channel), do: nil

      @impl true
      def should_send?(context, channel) do
        # Try DSL filter first
        case safe_get_dsl_opt(:should_send_filter, [:dispatch]) do
          nil ->
            # No DSL filter, default to true (always send)
            true

          filter ->
            # Extract the target user (recipient) from the context
            # For should_send?, we need to evaluate against each recipient
            # This is a simplified version - full implementation would need to
            # evaluate per-recipient in the dispatcher
            # In the dispatch's tenant, when the host's users are per tenant:
            # without it the filter query raises, is rescued to `false`, and
            # every channel with a `should_send_filter` is skipped silently.
            case AshDispatch.Event.Helpers.extract_target_user(context, channel) do
              nil ->
                true

              user ->
                AshDispatch.Event.Helpers.evaluate_user_filter(
                  user,
                  filter,
                  Map.get(context, :tenant)
                )
            end
        end
      end

      @impl true
      def prepare_data(_changeset, _resource), do: %{}

      @impl true
      def enrich_context(context, _channel), do: context

      @impl true
      def source_url(context, channel) do
        # Default implementation using configured URL builder
        # Apps configure: config :ash_dispatch, url_builder: MyApp.UrlBuilder
        url_builder = AshDispatch.Config.url_builder()

        if url_builder do
          # Get resource key from data_key callback (use apply to avoid compile-time warning)
          resource_key =
            if function_exported?(__MODULE__, :data_key, 0) do
              apply(__MODULE__, :data_key, [])
            else
              nil
            end

          if resource_key do
            resource = Map.get(context.data, resource_key)

            if resource && is_map(resource) && Map.has_key?(resource, :id) do
              try do
                url_builder.build_resource_url(
                  resource_key,
                  resource,
                  audience: channel.audience,
                  path_only: true
                )
              rescue
                # Gracefully handle missing path configs
                ArgumentError -> nil
              end
            end
          end
        end
      end

      # Helper to safely get DSL option (returns nil if module doesn't have DSL)
      defp safe_get_dsl_opt(opt_name, path \\ [:dispatch, :content]) do
        if function_exported?(__MODULE__, :spark_is, 0) do
          Spark.Dsl.Extension.get_opt(__MODULE__, path, opt_name, nil)
        else
          nil
        end
      rescue
        _ -> nil
      end

      # Private static defaults (can be overridden by defining these functions)
      defp __static_subject, do: "Notification"

      defp __static_from do
        {AshDispatch.Config.default_from_name(), AshDispatch.Config.default_from_email()}
      end

      defp __static_notification_title, do: "Notification"
      defp __static_notification_message, do: "You have a new notification"

      @doc false
      # The placeholder this macro answers when NOTHING was declared — no DSL
      # `notification_message`, no override. `AshDispatch.EventResolver` asks
      # so that a transport template can fill a body the host never wrote,
      # and never one it did. Stated rather than compared against a literal
      # string somewhere else in the library.
      def __ash_dispatch_placeholder__(:notification_message),
        do: __static_notification_message()

      def __ash_dispatch_placeholder__(:notification_title), do: __static_notification_title()
      def __ash_dispatch_placeholder__(_other), do: nil

      # Make everything overridable
      defoverridable id: 0,
                     version: 0,
                     domain: 0,
                     channels: 1,
                     recipients: 2,
                     category: 1,
                     user_configurable?: 1,
                     action_required?: 1,
                     notification_type: 1,
                     subject: 2,
                     from: 2,
                     reply_to: 2,
                     notification_title: 2,
                     notification_message: 2,
                     action_label: 2,
                     action_url: 2,
                     extra_content: 2,
                     prepare_template_assigns: 2,
                     sample_data: 0,
                     sample_data: 1,
                     headers: 2,
                     counters: 2,
                     applicable_for_user?: 1,
                     required_resources: 0,
                     template_variant: 2,
                     should_send?: 2,
                     prepare_data: 2,
                     enrich_context: 2,
                     source_url: 2
    end
  end
end
