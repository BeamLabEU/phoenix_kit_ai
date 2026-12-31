defmodule PhoenixKitAI.Web.EndpointForm do
  @moduledoc """
  LiveView for creating and editing AI endpoints.

  An endpoint combines provider credentials, model selection, and generation
  parameters into a single configuration.
  """

  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitAI.Gettext

  require Logger

  alias PhoenixKit.Integrations
  alias PhoenixKit.Integrations.Events, as: IntegrationEvents
  alias PhoenixKit.Integrations.Providers
  alias PhoenixKit.Modules.Languages
  alias PhoenixKit.Settings
  alias PhoenixKit.Utils.Number
  alias PhoenixKit.Utils.Routes
  alias PhoenixKitAI, as: AI
  alias PhoenixKitAI.AIModel
  alias PhoenixKitAI.Capabilities
  alias PhoenixKitAI.Endpoint
  alias PhoenixKitAI.Guard
  alias PhoenixKitAI.ManualPrice
  alias PhoenixKitAI.Money
  alias PhoenixKitAI.OpenRouterClient
  alias PhoenixKitAI.Providers.ElevenLabs
  alias PhoenixKitAI.Web.Access
  alias PhoenixKitAI.Web.AuthHelpers
  alias PhoenixKitAI.Web.Components.CapabilityBadges
  alias PhoenixKitAI.Web.MessageShape
  alias PhoenixKitWeb.PageHeading

  # ===========================================
  # FUNCTION COMPONENTS
  # ===========================================

  attr(:key, :string, required: true)
  attr(:definition, :map, required: true)
  attr(:form, :map, required: true)
  attr(:endpoint, :any, default: nil)
  attr(:selected_model, :map, default: nil)
  attr(:size, :string, default: "md")

  def param_input(assigns) do
    field = assigns.definition.field
    field_str = Atom.to_string(field)
    current_value = resolve_current_value(assigns, field, field_str)

    assigns =
      assigns
      |> assign(:field, field)
      |> assign(:field_str, field_str)
      |> assign(:current_value, current_value)
      |> assign(:input_class, size_class(assigns.size, "input"))
      |> assign(:textarea_class, size_class(assigns.size, "textarea"))

    ~H"""
    <div class="fieldset">
      <label class="label">
        <span class={if @size == "sm", do: "fieldset-legend", else: "fieldset-legend font-medium"}>
          {@definition.label}
        </span>
      </label>

      <%= case @definition.type do %>
        <% :float -> %>
          <input
            type="number"
            name={"endpoint[#{@field_str}]"}
            value={@current_value}
            class={@input_class}
            step={@definition[:step] || 0.01}
            min={@definition[:min]}
            max={@definition[:max]}
            placeholder={@definition[:placeholder]}
          />
        <% :integer -> %>
          <input
            type="number"
            name={"endpoint[#{@field_str}]"}
            value={@current_value}
            class={@input_class}
            min={@definition[:min]}
            max={get_max_for_field(@field_str, @definition, @selected_model)}
            placeholder={get_placeholder_for_field(@field_str, @definition, @selected_model)}
          />
        <% :string_list -> %>
          <textarea
            name={"endpoint[#{@field_str}]"}
            class={@textarea_class}
            rows="2"
            placeholder={@definition[:placeholder] || gettext("One per line")}
          >{@current_value}</textarea>
        <% _ -> %>
          <input
            type="text"
            name={"endpoint[#{@field_str}]"}
            value={@current_value}
            class={@input_class}
            placeholder={@definition[:placeholder]}
          />
      <% end %>
    </div>
    """
  end

  @doc """
  The free-text model-ID entry: shown alone when model discovery returned
  nothing, and under the model grid otherwise, for an ID the provider's
  list does not show. Locked until an integration is connected.
  """
  attr(:enabled, :boolean, required: true)

  def manual_model_entry(assigns) do
    ~H"""
    <div class="join w-full">
      <input
        type="text"
        id="manual_model_input"
        class="input join-item flex-1"
        placeholder={gettext("Enter model ID (e.g., anthropic/claude-3-haiku)")}
        disabled={!@enabled}
        phx-hook="PhoenixKitAIManualModelInput"
      />
      <button
        type="button"
        phx-click="set_manual_model"
        phx-disable-with={gettext("Setting…")}
        data-manual-model-submit
        disabled={!@enabled}
        class="btn btn-primary join-item [&.phx-click-loading]:pointer-events-none"
      >
        {gettext("Set Model")}
      </button>
    </div>
    """
  end

  attr(:model, :map, required: true)
  attr(:selected, :boolean, required: true)
  attr(:show_clear, :boolean, default: false)

  @doc """
  Renders a single model option as a clickable card with name, ID,
  context-length / max-output badges, and prompt / completion pricing.

  The same card is used in two places:

  * **Inside the model grid** — the operator's browse surface. Click
    selects. The currently-selected card is excluded from the grid
    (it's hoisted to the top — see below) so each model appears in
    exactly one location.
  * **Hoisted above the grid as the "Current Model"** — when
    `@selected_model` is set, the card moves out of the grid to the
    top of the section. `show_clear: true` adds an "X" button that
    deselects (drops the card back into the grid). Clicking the
    card body itself is a no-op (selecting an already-selected
    model has no effect).

  This keeps a single source of truth for the rich model display —
  badges + pricing — instead of duplicating the layout between a
  separate summary panel and the grid.
  """
  def model_card(assigns) do
    pricing = assigns.model.pricing || %{}

    assigns =
      assigns
      |> assign(:prompt_price, format_price(pricing["prompt"]))
      |> assign(:completion_price, format_price(pricing["completion"]))

    ~H"""
    <div class="relative" data-model-card={@model.id}>
      <button
        type="button"
        phx-click="select_model"
        phx-value-model={@model.id}
        data-search-text={String.downcase("#{@model.name || ""} #{@model.id}")}
        class={
          "relative rounded-lg border p-3 transition-colors cursor-pointer text-left w-full " <>
            "[&.phx-click-loading]:pointer-events-none [&.phx-click-loading]:opacity-60 " <>
            if(@show_clear, do: "pr-10 ", else: "") <>
            if @selected do
              "border-primary bg-primary/10 ring-2 ring-primary/20"
            else
              "border-base-300 bg-base-200 hover:border-primary hover:bg-base-100"
            end
        }
      >
        <%!-- Spinner overlay during in-flight click. Hidden by default;
             revealed when Phoenix's `.phx-click-loading` class lands on
             the parent button. Pointer-events-none on the parent stops
             repeat clicks while it's spinning. --%>
        <span class="hidden [.phx-click-loading_&]:flex absolute inset-0 items-center justify-center bg-base-100/40 rounded-lg z-10">
          <span class="loading loading-spinner loading-sm"></span>
        </span>
        <div class="min-w-0">
          <div class="font-semibold truncate">
            {@model.name || @model.id}
          </div>

          <div class="text-xs font-mono text-base-content/50 truncate">
            {@model.id}
          </div>

          <div class="flex flex-wrap gap-1 mt-2">
            <span
              :if={@model.context_length}
              class="badge badge-outline badge-xs h-auto"
              title={CapabilityBadges.explain_text(:context)}
            >
              {gettext("%{tokens} ctx", tokens: format_number(@model.context_length))}
            </span>

            <span :if={@model.architecture["max_characters"]} class="badge badge-outline badge-xs h-auto">
              {gettext("up to %{count} characters", count: format_number(@model.architecture["max_characters"]))}
            </span>

            <span :if={@model.max_completion_tokens} class="badge badge-outline badge-xs h-auto">
              {gettext("%{tokens} out", tokens: format_number(@model.max_completion_tokens))}
            </span>

            <span :if={@prompt_price} class="badge badge-success badge-outline badge-xs h-auto">
              {gettext("%{price}/M in", price: @prompt_price)}
            </span>

            <span :if={@completion_price} class="badge badge-warning badge-outline badge-xs h-auto">
              {gettext("%{price}/M out", price: @completion_price)}
            </span>

            <CapabilityBadges.badges capabilities={Map.get(@model, :capabilities)} />
          </div>
        </div>
      </button>

      <%!-- Clear button overlay — only present on the hoisted card
           at the top. The button sits outside the main click target
           (which would itself trigger `select_model` on the same
           id, a no-op). Anchored to the top-right corner; the
           `right-10` offset from the pre-drop check-icon layout is
           gone now that the check icon was removed. --%>
      <button
        :if={@show_clear}
        type="button"
        phx-click="clear_model"
        phx-disable-with={gettext("…")}
        class="btn btn-ghost btn-sm btn-square absolute top-2 right-2 [&.phx-click-loading]:pointer-events-none"
        aria-label={gettext("Clear model")}
        title={gettext("Clear model")}
      >
        <.icon name="hero-x-mark" class="w-4 h-4" />
      </button>
    </div>
    """
  end

  attr(:field, :string, required: true)
  attr(:form, :any, required: true)
  attr(:stored, :boolean, required: true)
  attr(:label, :string, required: true)
  slot(:inner_block, required: true)

  # A checkbox of the OpenRouter routing fields: as submitted, else as stored.
  defp routing_switch(assigns) do
    submitted = get_in(assigns.form.params, ["provider_settings", assigns.field])
    checked = if submitted, do: submitted == "true", else: assigns.stored
    name = "endpoint[provider_settings][#{assigns.field}]"
    assigns = assign(assigns, name: name, checked: checked)

    ~H"""
    <div>
      <input type="hidden" name={@name} value="false" />
      <label class="label cursor-pointer justify-start gap-2 mt-6">
        <input
          type="checkbox"
          class="checkbox checkbox-sm"
          name={@name}
          value="true"
          checked={@checked}
        />
        <span>{@label}</span>
      </label>
      <p class="fieldset-label text-base-content/50 mt-1">{render_slot(@inner_block)}</p>
    </div>
    """
  end

  attr(:id, :string, required: true)
  attr(:connections, :list, required: true)
  attr(:selected, :list, default: [])
  attr(:provider, :string, default: nil)
  attr(:on_select, :string, required: true)
  attr(:empty_url, :string, default: nil)

  @doc """
  Renders the provider's connections as toggle cards: `aria-pressed` and a
  radio mark say which one the endpoint uses, and the status badge
  ("Connected", "Auth failed", …) is shown apart from that, so a connected
  card no longer reads as a picked one. Clicking a card sends `on_select`
  with `"uuid"` and `"action"` (`"select"`, or `"deselect"` for the picked
  card). A selected uuid that is not among the provider's connections is
  shown as a deleted integration.
  """
  def connection_picker(assigns) do
    connections = Enum.filter(assigns.connections, &(&1.data["provider"] == assigns.provider))
    uuids = MapSet.new(connections, & &1.uuid)
    selected = Enum.reject(assigns.selected, &is_nil/1)

    assigns =
      assigns
      |> assign(:cards, Enum.map(connections, &{&1, &1.uuid in selected}))
      |> assign(:deleted, Enum.reject(selected, &MapSet.member?(uuids, &1)))
      |> assign(:icon, provider_icon(assigns.provider))

    ~H"""
    <div id={@id}>
      <div :if={length(@cards) > 6} class="mb-3">
        <input
          type="text"
          id={"#{@id}-search"}
          phx-hook="IntegrationPickerSearch"
          data-picker-id={@id}
          placeholder={gettext("Search integrations...")}
          class="input input-sm w-full"
        />
      </div>

      <div
        :if={@cards != []}
        role="group"
        aria-label={gettext("Connections")}
        class="grid grid-cols-1 gap-2"
      >
        <button
          :for={{conn, selected} <- @cards}
          type="button"
          phx-click={@on_select}
          phx-value-uuid={conn.uuid}
          phx-value-action={if selected, do: "deselect", else: "select"}
          data-connection={conn.uuid}
          data-search-text={connection_search_text(conn)}
          aria-pressed={to_string(selected)}
          class={[
            "card border text-left transition-all cursor-pointer",
            "[&.phx-click-loading]:opacity-60 [&.phx-click-loading]:pointer-events-none",
            if(selected,
              do: "border-primary bg-primary/5 ring-2 ring-primary/20",
              else: "border-base-300 bg-base-100 hover:border-primary/50 hover:shadow-md"
            )
          ]}
        >
          <div class="card-body p-3">
            <div class="flex items-center gap-3">
              <span
                data-selection-mark
                data-selected={selected}
                aria-hidden="true"
                class={[
                  "w-4 h-4 rounded-full border-2 flex items-center justify-center shrink-0",
                  if(selected, do: "border-primary", else: "border-base-content/30")
                ]}
              >
                <span :if={selected} class="w-2 h-2 rounded-full bg-primary"></span>
              </span>

              <span
                :if={@icon}
                data-provider-icon
                aria-hidden="true"
                class="w-8 h-8 flex items-center justify-center bg-base-200 rounded-lg shrink-0"
              >
                <.icon name={@icon} class="w-4 h-4" />
              </span>

              <div class="flex-1 min-w-0">
                <span class="font-medium truncate block">{conn.name}</span>
                <p
                  :if={connection_subtitle(conn) not in [nil, ""]}
                  class="text-xs text-base-content/60 truncate"
                >
                  {connection_subtitle(conn)}
                </p>
                <p :if={conn[:date_added]} class="text-xs text-base-content/40">
                  {gettext("Created")} <.time_ago datetime={conn.date_added} class="text-xs" />
                </p>
              </div>

              <span class="hidden [.phx-click-loading_&]:inline-flex">
                <span class="loading loading-spinner loading-xs"></span>
              </span>
              <% {status_label, status_class} = connection_status(conn.data) %>
              <span
                class={["badge badge-xs shrink-0 [.phx-click-loading_&]:hidden", status_class]}
                title={conn.data["validation_status"]}
              >
                {status_label}
              </span>
            </div>
          </div>
        </button>
      </div>

      <div
        :for={_uuid <- @deleted}
        data-deleted-integration
        class="card bg-error/5 border border-error/30 mt-2"
      >
        <div class="card-body p-3">
          <div class="flex items-center gap-3">
            <span class="w-8 h-8 rounded-lg bg-error/10 flex items-center justify-center shrink-0">
              <.icon name="hero-exclamation-triangle" class="w-4 h-4 text-error" />
            </span>
            <div class="flex-1 min-w-0">
              <div class="flex items-center gap-2">
                <span class="font-medium text-error">{gettext("Integration deleted")}</span>
                <span data-missing class="badge badge-error badge-xs">{gettext("Missing")}</span>
              </div>
              <p class="text-xs text-base-content/50">
                {gettext(
                  "The selected integration no longer exists. Please choose a different one."
                )}
              </p>
            </div>
          </div>
        </div>
      </div>

      <div
        :if={@cards == [] and @deleted == []}
        data-picker-empty
        class="text-center py-8 text-base-content/50"
      >
        <.icon name="hero-link" class="w-10 h-10 mx-auto mb-2 opacity-40" />
        <p class="text-sm">{gettext("No integrations configured.")}</p>
        <a :if={@empty_url} href={@empty_url} class="link link-primary text-sm">
          {gettext("Add one in Settings → Integrations")}
        </a>
      </div>
    </div>
    """
  end

  # The provider's icon from the Integrations registry, or nil.
  defp provider_icon(provider) when is_binary(provider) do
    case Providers.get(provider) do
      %{icon: icon} when is_binary(icon) -> icon
      _ -> nil
    end
  end

  defp provider_icon(_provider), do: nil

  # The connection's status as a badge — what the last check said, which is
  # not whether the endpoint uses it.
  defp connection_status(data) do
    case data["status"] do
      "connected" -> {gettext("Connected"), "badge-success"}
      "error" -> {gettext("Auth failed"), "badge-error"}
      "configured" -> {gettext("Not tested"), "badge-warning"}
      _ -> {gettext("Not connected"), "badge-ghost"}
    end
  end

  # The OAuth account, else the credential's first 8 and last 4 characters
  # (all masked when shorter than 14), else nothing.
  defp connection_subtitle(conn) do
    case conn.data["external_account_id"] do
      account when is_binary(account) and account != "" ->
        account

      _ ->
        ~w(api_key bot_token access_key)
        |> Enum.map(&conn.data[&1])
        |> Enum.find(&(is_binary(&1) and &1 != ""))
        |> mask_credential()
    end
  end

  defp mask_credential(nil), do: nil

  defp mask_credential(value) do
    if String.length(value) < 14,
      do: "•••",
      else: String.slice(value, 0, 8) <> "…" <> String.slice(value, -4..-1//1)
  end

  defp connection_search_text(conn) do
    [conn.name, conn.data["external_account_id"], conn.data["provider"]]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
    |> String.downcase()
  end

  @doc false
  # What the "Current Model" panel shows about the current model's
  # capabilities: which ones the admin may declare (those the catalogue does
  # not know), what is declared — from the form while it carries a
  # declaration for this model, else from the endpoint — which declarations
  # the catalogue contradicts, and each capability's value with its source.
  def capability_panel(model_id, selected_model, form, endpoint, provider)
      when is_binary(model_id) and model_id != "" do
    catalogue =
      case selected_model do
        %AIModel{capabilities: %Capabilities{} = caps} ->
          caps

        _ ->
          %{base_url: form[:base_url].value, provider: provider}
          |> Capabilities.resolved_base_url()
          |> Capabilities.lookup(model_id)
      end

    stored =
      Capabilities.declared(%{
        model: model_id,
        provider_settings: (endpoint && endpoint.provider_settings) || %{}
      })

    # A box the form submitted unticked overrides a stored `:yes`.
    declared =
      stored
      |> Map.merge(form_declaration(form, model_id))
      |> Map.reject(fn {_flag, value} -> value == :unknown end)

    open =
      Enum.filter(Capabilities.declarable(), fn flag ->
        catalogue == :unknown or Map.fetch!(catalogue, flag) == :unknown
      end)

    %{
      open: open,
      declared: declared,
      conflicts: Capabilities.conflicts(catalogue, declared),
      rows: capability_rows(catalogue, declared)
    }
  end

  def capability_panel(_model_id, _selected_model, _form, _endpoint, _provider),
    do: %{open: [], declared: %{}, conflicts: [], rows: []}

  # Each capability's value and where it comes from: the catalogue when it
  # knows (its answer wins over a declaration), else a declaration, else
  # nobody («?», no source).
  defp capability_rows(catalogue, declared) do
    for flag <- Capabilities.declarable() do
      from_catalogue = if catalogue == :unknown, do: :unknown, else: Map.fetch!(catalogue, flag)

      cond do
        from_catalogue != :unknown -> {flag, from_catalogue, :catalogue}
        Map.get(declared, flag) == :yes -> {flag, :yes, :manual}
        true -> {flag, :unknown, nil}
      end
    end
  end

  @doc false
  # Whether the catalogue gives the model a price — the model list's row, or
  # the capability cache. Without one the form offers the manual price.
  def catalogue_priced?(selected_model, model_id, form, provider) do
    listed? =
      match?(%AIModel{}, selected_model) and
        format_price((selected_model.pricing || %{})["prompt"]) != nil

    listed? or
      match?(
        %Capabilities{prompt_price: price} when is_number(price),
        %{base_url: form[:base_url].value, provider: provider}
        |> Capabilities.resolved_base_url()
        |> Capabilities.lookup(model_id)
      )
  end

  @doc false
  # The endpoint's stored manual price when it is for `model_id` (the form's
  # current model), else nil. A stored price is always shown, so it can be
  # removed even where the catalogue's price is the one used.
  def stored_price(%Endpoint{model: model_id} = endpoint, model_id), do: ManualPrice.get(endpoint)
  def stored_price(_endpoint, _model_id), do: nil

  @doc false
  # A manual price field's value: what was typed, else the stored price for
  # the form's current model in dollars ("0.6"), else empty.
  def price_value(form, endpoint, key, model_id) do
    case get_in(form.params || %{}, ["provider_settings", "pricing", key]) do
      value when is_binary(value) ->
        value

      _ ->
        case stored_price(endpoint, model_id) do
          %{^key => %Decimal{} = dollars} ->
            dollars |> Decimal.normalize() |> Decimal.to_string(:normal)

          _ ->
            ""
        end
    end
  end

  # The checkboxes as the form last submitted them, when they were for this
  # model (the hidden `model` input says which): ticked `:yes`, unticked
  # `:unknown`.
  defp form_declaration(form, model_id) do
    case get_in(form.params || %{}, ["provider_settings", "capabilities"]) do
      %{"model" => ^model_id} = submitted ->
        for flag <- Capabilities.declarable(),
            value = submitted[Atom.to_string(flag)],
            value != nil,
            into: %{},
            do: {flag, if(value == "true", do: :yes, else: :unknown)}

      _ ->
        %{}
    end
  end

  @doc false
  # Whether a stored boolean is on as the form now stands: a submitted value
  # (the checkbox's hidden "false" included) wins over the stored one, so
  # unticking a box stored as on reads as off.
  def flag_on?(form, endpoint, field) do
    case Map.fetch(form.params || %{}, Atom.to_string(field)) do
      {:ok, value} -> value in ["true", true]
      :error -> endpoint != nil and Map.get(endpoint, field) == true
    end
  end

  # What the form submitted wins; then the stored value, where a stored `nil`
  # ("the model's default") shows as an empty field. The definition's default
  # only fills a new endpoint: put into an edit, it would be saved back over
  # the stored `nil` the next time anything else on the form changed.
  defp resolve_current_value(assigns, field, field_str) do
    stored =
      if assigns.endpoint,
        do: Map.get(assigns.endpoint, field),
        else: assigns.definition[:default]

    value =
      case assigns.form.params do
        %{^field_str => submitted} when not is_nil(submitted) -> submitted
        _ -> if is_nil(stored), do: "", else: stored
      end

    case {assigns.definition.type, value} do
      {:string_list, list} when is_list(list) -> Enum.join(list, "\n")
      _ -> value
    end
  end

  defp size_class("sm", "input"), do: "input input-sm"
  defp size_class(_, "input"), do: "input"
  defp size_class("sm", "textarea"), do: "textarea textarea-sm"
  defp size_class(_, "textarea"), do: "textarea"

  defp get_max_for_field("max_tokens", _definition, selected_model) do
    selected_model && selected_model.max_completion_tokens
  end

  defp get_max_for_field(_field, definition, _selected_model) do
    definition[:max]
  end

  defp get_placeholder_for_field("max_tokens", _definition, selected_model) do
    if selected_model && selected_model.max_completion_tokens do
      gettext("Max: %{tokens}", tokens: format_number(selected_model.max_completion_tokens))
    else
      gettext("Model default")
    end
  end

  defp get_placeholder_for_field(_field, definition, _selected_model) do
    definition[:placeholder]
  end

  # ===========================================
  # LIFECYCLE
  # ===========================================

  @manage_endpoints "ai.manage_endpoints"

  @impl true
  def mount(params, session, socket) do
    # No tab names this page, so core's route gate admits any `ai` holder;
    # creating or editing an endpoint needs ai.manage_endpoints.
    if Access.can?(socket, @manage_endpoints) do
      do_mount(params, session, socket)
    else
      {:ok,
       socket
       |> put_flash(:error, gettext("You don't have permission to manage AI endpoints."))
       |> push_navigate(to: PhoenixKitAI.Routes.ai_path() <> "/endpoints")}
    end
  end

  @doc "Closes the form when core revokes endpoint management, and refreshes its guard rights."
  @spec phoenix_kit_scope_changed(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def phoenix_kit_scope_changed(socket) do
    if Access.can?(socket, @manage_endpoints) do
      may_manage = Access.may_manage?(socket)

      socket
      |> assign(:may_price, may_manage)
      |> assign(:may_declare, not Guard.verified_only?() or may_manage)
    else
      socket
      |> put_flash(:error, gettext("You don't have permission to manage AI endpoints."))
      |> push_navigate(to: PhoenixKitAI.Routes.ai_path() <> "/endpoints")
    end
  end

  defp do_mount(_params, session, socket) do
    # No DB queries in mount/3 — they run twice. The `enabled?` check,
    # integration listing, and endpoint load all happen in
    # `handle_params/3`.
    if connected?(socket), do: IntegrationEvents.subscribe()

    socket =
      socket
      |> Access.assign_session(session)
      |> assign(:may_declare, true)
      |> assign(:may_price, false)
      |> assign(:pricing_error, nil)
      |> assign(:project_title, nil)
      |> assign(:current_path, Routes.path("/admin/ai"))
      |> assign(:provider_connections, [])
      |> assign(:provider_options, Endpoint.provider_options())
      |> assign(:current_provider, "openrouter")
      |> reset_model_picker()
      |> assign(:model_type, :text)
      |> assign(:endpoint, nil)
      |> assign(:active_connection, nil)
      |> assign(:selected_uuids, [])
      |> assign(:integration_connected, false)
      |> assign(:form, to_form(AI.change_endpoint(%Endpoint{})))
      |> assign(:page_section, gettext("AI"))
      |> assign(:page_section_path, PhoenixKitAI.Routes.ai_path())
      |> assign(:page_crumbs, [endpoints_crumb()])
      |> assign(:page_title, gettext("New endpoint"))
      |> assign(:page_subtitle, new_endpoint_subtitle())
      |> assign(:loaded_id, :unloaded)

    {:ok, socket}
  end

  defp load_endpoint(socket, nil, params) do
    # New endpoint. Opened from a recommendation (`prefill/2`), the name, the
    # model and the operator's integration are filled in for the person to
    # look over — nothing is saved. Otherwise the form starts on a provider
    # the dropdown offers, with that provider's connection picked when it
    # has exactly one usable one; with several, the person picks.
    connections = socket.assigns.provider_connections
    {attrs, prefilled, source} = prefill(params, connections)

    provider =
      attrs["provider"] || new_endpoint_provider(socket.assigns.current_provider, connections)

    connection = prefilled || sole_usable_connection(connections, provider)
    active = connection && connection.uuid
    connected = !!active && Integrations.connected?(active)

    attrs =
      attrs
      |> Map.put("provider", provider)
      |> then(&if(active, do: Map.put(&1, "integration_uuid", active), else: &1))

    socket
    |> assign(:page_crumbs, [endpoints_crumb()])
    |> assign(:page_title, gettext("New endpoint"))
    |> assign(:page_subtitle, new_endpoint_subtitle())
    |> assign(:endpoint, nil)
    |> assign(:model_source_endpoint, source)
    |> assign(:model_type, model_type_for(attrs["model"], provider))
    |> assign(:form, to_form(AI.change_endpoint(%Endpoint{}, attrs)))
    |> assign(:active_connection, active)
    |> assign(:selected_uuids, List.wrap(active))
    |> assign(:integration_connected, connected)
    |> assign(:current_provider, provider)
    |> maybe_fetch_models_on_load(connected)
  end

  defp load_endpoint(socket, id, _params) do
    case AI.get_endpoint(id) do
      nil ->
        socket
        |> put_flash(:error, gettext("Endpoint not found"))
        |> push_navigate(to: PhoenixKitAI.Routes.ai_path())

      endpoint ->
        changeset = AI.change_endpoint(endpoint)
        connections = socket.assigns.provider_connections

        {active, orphaned_integration_uuid} = resolve_active_connection(endpoint, connections)
        connected = active && Integrations.connected?(active)
        selected_uuids = picker_selected_uuids(active, orphaned_integration_uuid)

        # The header names the endpoint (the trail stops at the list); the
        # tab keeps "Edit <name>".
        socket
        |> assign(:page_crumbs, [endpoints_crumb()])
        |> PageHeading.assign_edit(endpoint.name)
        |> assign(:page_subtitle, gettext("Update your AI endpoint configuration"))
        |> assign(:endpoint, endpoint)
        |> assign(:model_source_endpoint, nil)
        |> assign(:form, to_form(changeset))
        |> assign(:active_connection, active)
        |> assign(:selected_uuids, selected_uuids)
        |> assign(:integration_connected, connected)
        |> assign(:current_provider, endpoint.provider)
        |> assign(:model_type, model_type_for(endpoint.model, endpoint.provider))
        |> maybe_fetch_models_on_load(connected)
    end
  end

  # The provider a new endpoint starts on: the current one when the
  # dropdown offers it, else the dropdown's first. Otherwise the dropdown
  # would show a provider the form is not on, and choosing it would be no
  # change.
  defp new_endpoint_provider(current, connections) do
    case Enum.map(provider_options_for(connections, nil), &elem(&1, 1)) do
      [] -> current
      keys -> if current in keys, do: current, else: hd(keys)
    end
  end

  # The provider's only connection with credentials, or nil when it has
  # none or several.
  defp sole_usable_connection(connections, provider) do
    connections
    |> Enum.filter(&(&1.data["provider"] == provider and Integrations.connected?(&1.uuid)))
    |> case do
      [connection] -> connection
      _ -> nil
    end
  end

  # Resolve a recommendation's URL from a stored endpoint, never a query-string
  # URL: a connected integration can start a credentialed model fetch at load.
  defp prefill(params, connections) do
    source = prefill_source(params["source_endpoint_uuid"])
    connection = Enum.find(connections, &(&1.uuid == params["integration_uuid"]))

    provider =
      cond do
        connection -> connection.data["provider"]
        source && is_binary(source.provider) -> Endpoint.base_provider(source.provider)
        true -> params["provider"]
      end

    provider = Enum.find(Endpoint.valid_providers(), &(&1 == provider))

    attrs =
      %{
        "name" => params["name"],
        "model" => params["model"],
        "base_url" => source && source.base_url,
        "integration_uuid" => connection && connection.uuid,
        "provider" => provider
      }
      |> Enum.filter(fn {_key, value} -> is_binary(value) and value != "" end)
      |> Map.new()

    {attrs, connection, source}
  end

  defp prefill_source(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> AI.get_endpoint(uuid)
      :error -> nil
    end
  end

  # Core clears `page_heading` on a live patch within the page; a patch
  # that keeps the same endpoint must put it back.
  defp keep_edit_heading(%{assigns: %{endpoint: %{name: name}}} = socket),
    do: PageHeading.assign_edit(socket, name)

  defp keep_edit_heading(socket), do: socket

  defp endpoints_crumb do
    %{label: gettext("Endpoints"), path: PhoenixKitAI.Routes.ai_path() <> "/endpoints"}
  end

  # Kept as a function (not a module attribute) so `gettext/1` sees a
  # literal string at extraction time.
  defp new_endpoint_subtitle do
    gettext("Create a new AI endpoint with provider credentials, model selection, and parameters")
  end

  # Resolves the picker's `active_connection` from the endpoint's
  # `integration_uuid`. Falls back to the legacy `provider` field (which
  # carried the uuid before the dedicated column existed) so endpoints
  # that pre-date V107's backfill still light up the right picker entry.
  #
  # The picker reflects the endpoint's actual stored state — it never
  # auto-picks a connection the endpoint isn't pinned to. When
  # `integration_uuid` is set but unresolvable, the orphan uuid is
  # returned so the picker renders its "Integration deleted" warning.
  defp resolve_active_connection(endpoint, connections) do
    cond do
      endpoint.integration_uuid &&
          Enum.any?(connections, &(&1.uuid == endpoint.integration_uuid)) ->
        {endpoint.integration_uuid, nil}

      endpoint.integration_uuid ->
        # Set but unresolvable — surface the orphan.
        {nil, endpoint.integration_uuid}

      endpoint.provider && Enum.any?(connections, &(&1.uuid == endpoint.provider)) ->
        {endpoint.provider, nil}

      true ->
        {nil, nil}
    end
  end

  # `selected_uuids` is what the picker renders as selected. When
  # `active` resolves cleanly it's just `[active]`. When the original
  # integration is deleted, the orphan uuid is passed so the picker can
  # render its "Integration deleted" warning alongside the other cards.
  defp picker_selected_uuids(active, orphaned_integration_uuid) do
    cond do
      active -> [active]
      orphaned_integration_uuid -> [orphaned_integration_uuid]
      true -> []
    end
  end

  # A catalogue and its selected card and voices all belong to one
  # connection, model type and endpoint. Drop them together.
  defp reset_model_picker(socket) do
    socket
    |> stop_model_fetch_indicators()
    |> assign(:models, [])
    |> assign(:models_grouped, [])
    |> assign(:models_error, nil)
    |> assign(:selected_model, nil)
    |> assign(:selected_provider, nil)
    |> assign(:provider_models, [])
    |> assign(:voices, [])
    |> assign(:selected_speaker, nil)
    |> assign(:voice_language, "")
  end

  defp maybe_fetch_models_on_load(socket, connected) when connected in [nil, false], do: socket

  defp maybe_fetch_models_on_load(socket, _connected) do
    send(self(), :fetch_models_from_integration)
    start_model_fetch_indicators(socket)
  end

  @impl true
  def handle_params(params, _url, socket) do
    # Query parameters can prefill /new, but only the edit route selects
    # a stored endpoint. Keep unsaved changes on same-record patches.
    id = if socket.assigns.live_action == :edit, do: params["id"]

    if socket.assigns.loaded_id == id do
      {:noreply, keep_edit_heading(socket)}
    else
      handle_initial_params(id, params, socket)
    end
  end

  defp handle_initial_params(id, params, socket) do
    if AI.enabled?() do
      connections = load_all_provider_connections()

      socket =
        socket
        |> assign(:project_title, Settings.get_project_title())
        |> assign(:site_url, Settings.get_setting("site_url"))
        |> assign(:provider_connections, connections)
        |> reset_model_picker()
        |> assign(:pricing_error, nil)
        |> load_endpoint(id, params)
        |> refresh_provider_options(connections)
        |> assign(:loaded_id, id)
        # While only verified models are allowed, declaring capabilities
        # needs ai.manage (`PhoenixKitAI.update_endpoint/3` checks it again).
        |> assign(:may_declare, not Guard.verified_only?() or Access.may_manage?(socket))
        # A manual price steers the money limits: it needs ai.manage
        # (`PhoenixKitAI.update_endpoint/3` checks it again).
        |> assign(:may_price, Access.may_manage?(socket))

      {:noreply, socket}
    else
      {:noreply,
       socket
       |> put_flash(:error, gettext("AI module is not enabled"))
       |> push_navigate(to: Routes.path("/admin/modules"))}
    end
  end

  @impl true
  def handle_event("validate", %{"endpoint" => params}, socket) do
    # When the operator changes the provider dropdown, the previously
    # picked integration is for a different provider — clear it so the
    # picker doesn't render an off-provider uuid as orphaned. Also nil
    # out base_url so the changeset's `maybe_set_default_base_url`
    # picks up the new provider's default URL.
    {params, socket} = maybe_handle_provider_change(params, socket)

    # Build the changeset to keep `@form` and `@selected_model` in
    # sync with user input, but DON'T stamp `:action, :validate` —
    # that's what makes Phoenix's `<.input>` render error markup, and
    # surfacing "can't be blank" before the user clicks Save is the
    # behaviour the boss explicitly didn't want. Errors come back on
    # save-failure via the action that `Repo.insert/update` stamps
    # automatically.
    changeset =
      (socket.assigns.endpoint || %Endpoint{})
      |> AI.change_endpoint(params)

    # Update selected model when model changes
    selected_model =
      case params["model"] do
        nil -> socket.assigns.selected_model
        "" -> nil
        model_id -> find_model(socket.assigns.models, model_id)
      end

    socket =
      socket
      |> assign(:form, to_form(changeset))
      |> assign(:selected_model, selected_model)
      |> assign(:current_provider, params["provider"] || socket.assigns[:current_provider])

    {:noreply, socket}
  end

  @impl true
  def handle_event("select_provider", %{"provider" => ""}, socket) do
    # Reset provider selection
    socket =
      socket
      |> assign(:selected_provider, nil)
      |> assign(:provider_models, [])

    {:noreply, socket}
  end

  @impl true
  def handle_event("select_provider", %{"provider" => provider}, socket) do
    # Find models for this provider
    provider_models =
      case Enum.find(socket.assigns.models_grouped, fn {p, _} -> p == provider end) do
        {_, models} -> models
        nil -> []
      end

    socket =
      socket
      |> assign(:selected_provider, provider)
      |> assign(:provider_models, provider_models)

    {:noreply, socket}
  end

  @impl true
  def handle_event("select_model", %{"_target" => ["model"], "model" => ""}, socket) do
    # Ignore when reset to placeholder
    {:noreply, socket}
  end

  @impl true
  def handle_event("select_model", %{"model" => model_id}, socket) when model_id != "" do
    # Find the model details
    selected_model = find_model(socket.assigns.models, model_id)

    # Update the form with new model
    current_params = socket.assigns.form.params || %{}
    new_params = Map.put(current_params, "model", model_id)

    # No action stamp — see the comment in the `"validate"` handler.
    changeset =
      (socket.assigns.endpoint || %Endpoint{})
      |> AI.change_endpoint(new_params)

    socket =
      socket
      |> assign(:form, to_form(changeset))
      |> assign(:selected_model, selected_model)

    {:noreply, socket}
  end

  @impl true
  def handle_event("select_model", _params, socket) do
    {:noreply, socket}
  end

  @impl true
  def handle_event("clear_model", _params, socket) do
    # Clear the model selection
    current_params = socket.assigns.form.params || %{}
    new_params = Map.put(current_params, "model", "")

    # No action stamp — see the comment in the `"validate"` handler.
    changeset =
      (socket.assigns.endpoint || %Endpoint{})
      |> AI.change_endpoint(new_params)

    socket =
      socket
      |> assign(:form, to_form(changeset))
      |> assign(:selected_model, nil)

    {:noreply, socket}
  end

  @impl true
  def handle_event("set_manual_model", %{"model" => model_id}, socket) when model_id != "" do
    # Set model from the manual input (shown with or without a fetched list)
    current_params = socket.assigns.form.params || %{}
    new_params = Map.put(current_params, "model", model_id)

    # No action stamp — see the comment in the `"validate"` handler.
    changeset =
      (socket.assigns.endpoint || %Endpoint{})
      |> AI.change_endpoint(new_params)

    socket =
      socket
      |> assign(:form, to_form(changeset))
      |> assign(:selected_model, nil)

    {:noreply, socket}
  end

  @impl true
  def handle_event("set_manual_model", _params, socket) do
    {:noreply, socket}
  end

  @impl true
  def handle_event("toggle_reasoning", _params, socket) do
    # Toggle the reasoning_enabled value in form params
    current_value = flag_on?(socket.assigns.form, socket.assigns.endpoint, :reasoning_enabled)

    new_value = if current_value, do: "false", else: "true"
    updated_params = Map.put(socket.assigns.form.params, "reasoning_enabled", new_value)

    form = %{socket.assigns.form | params: updated_params}
    {:noreply, assign(socket, :form, form)}
  end

  @impl true
  def handle_event("select_provider_connection", %{"action" => "deselect"}, socket) do
    # Clicking the currently-selected card unpicks it. Round-trip
    # through the changeset so future field-level validators on
    # `:integration_uuid` (or anything else cast alongside it) run
    # for free — bypassing the changeset and mutating `form.params`
    # directly was a footgun waiting to happen.
    new_params = Map.put(socket.assigns.form.params, "integration_uuid", nil)

    # No action stamp — see the comment in the `"validate"` handler.
    changeset =
      (socket.assigns.endpoint || %Endpoint{})
      |> AI.change_endpoint(new_params)

    socket =
      socket
      |> assign(:form, to_form(changeset))
      |> assign(:active_connection, nil)
      |> assign(:selected_uuids, [])
      |> assign(:integration_connected, false)
      |> reset_model_picker()

    {:noreply, socket}
  end

  def handle_event("select_provider_connection", %{"uuid" => uuid}, socket) do
    # Pin the endpoint to the chosen integration row by uuid.
    # Clear the stored default voice because a different integration
    # (possibly a different provider) may have a wholly incompatible
    # voice catalogue.
    updated_params =
      socket.assigns.form.params
      |> Map.put("integration_uuid", uuid)
      |> update_in(["provider_settings"], fn settings ->
        Map.put(settings || %{}, "voice", "")
      end)

    form = %{socket.assigns.form | params: updated_params}

    connected = Integrations.connected?(uuid)

    # Clear stale model state from any previous integration. Without
    # this, switching A → B leaves A's model list rendered while B's
    # fetch is in flight (and if B's fetch fails, A's models stay
    # visible alongside the error pane — a misleading combination).
    # The picker is about to repopulate from B's response anyway, so
    # zeroing out is safe.
    socket =
      socket
      |> assign(:form, form)
      |> assign(:active_connection, uuid)
      |> assign(:selected_uuids, [uuid])
      |> assign(:integration_connected, connected)
      |> reset_model_picker()

    # Reload models with new connection. With nothing to fetch, a spinner
    # left by the previous connection's fetch is cleared here — that
    # fetch's result will be dropped as stale and would never clear it.
    if connected do
      send(self(), :fetch_models_from_integration)
      {:noreply, start_model_fetch_indicators(socket)}
    else
      {:noreply, stop_model_fetch_indicators(socket)}
    end
  end

  @impl true
  def handle_event("retry_model_fetch", _params, socket) do
    # Re-trigger `:fetch_models_from_integration` after a previous
    # fetch failed. Surfaced via the retry button on the model picker
    # error pane so operators don't have to re-pick the integration
    # to recover from a transient upstream failure (5xx, timeout,
    # rate-limit). The handler is a no-op if the active integration
    # isn't connected anymore — same gate as the initial fetch.
    if socket.assigns[:integration_connected] do
      send(self(), :fetch_models_from_integration)
      {:noreply, start_model_fetch_indicators(socket)}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("select_model_type", %{"model_type" => type}, socket) do
    # Switching the type re-runs the same fetch flow with a different
    # `model_type` filter. The model picker is the only thing that
    # changes shape, so clear the current model/provider selection (a
    # chat model isn't valid under the TTS filter and vice-versa) and
    # let the post-fetch block re-derive them from the filtered list.
    #
    # Also clear `form.params["model"]` so the hidden input and the
    # "Current Model" panel reflect the cleared state immediately. A
    # stale chat model id left in the form would otherwise survive save
    # as a TTS endpoint.
    current_params = socket.assigns.form.params || %{}
    cleared_params = Map.put(current_params, "model", "")
    changeset = (socket.assigns.endpoint || %Endpoint{}) |> AI.change_endpoint(cleared_params)

    socket =
      socket
      |> assign(:form, to_form(changeset))
      |> assign(:model_type, parse_model_type(type))
      |> reset_model_picker()

    if socket.assigns[:integration_connected] do
      send(self(), :fetch_models_from_integration)
      {:noreply, start_model_fetch_indicators(socket)}
    else
      {:noreply, stop_model_fetch_indicators(socket)}
    end
  end

  @impl true
  def handle_event("select_voice_speaker", %{"voice_speaker" => speaker_key}, socket) do
    # Picking a speaker defaults the voice to that speaker's Neutral mood
    # (so the stored slug stays valid) and lets the operator refine the
    # mood in the dependent dropdown. The speaker control isn't an
    # endpoint field — only the resolved slug is submitted.
    slug = default_voice_slug(socket.assigns.voices, speaker_key)

    {:noreply,
     socket
     |> assign(:selected_speaker, speaker_key)
     |> put_voice_param(slug)}
  end

  # Narrows the ElevenLabs voice list; the picked voice stays listed.
  def handle_event("filter_voices", %{"voice_language" => language}, socket),
    do: {:noreply, assign(socket, :voice_language, language)}

  @impl true
  def handle_event("save", %{"endpoint" => params}, socket) do
    if Access.can?(socket, @manage_endpoints) do
      save(params, socket)
    else
      {:noreply,
       put_flash(socket, :error, gettext("You don't have permission to manage AI endpoints."))}
    end
  end

  defp save(params, socket) do
    case submitted_pricing(params) do
      refused when refused in [:error, :half] ->
        # The typed values stay in the fields; nothing is saved.
        {:noreply,
         socket
         |> assign(:pricing_error, pricing_error(refused))
         |> assign(
           :form,
           to_form(AI.change_endpoint(socket.assigns.endpoint || %Endpoint{}, params))
         )}

      pricing ->
        save_with_pricing(params, pricing, assign(socket, :pricing_error, nil))
    end
  end

  # The manual price fields as submitted, read with the module's money
  # parser: `%{"input" => "0.60", "output" => "2.20"}`, dollars per 1M tokens
  # as decimal strings (the changeset stamps the
  # model), `%{}` when both are empty (removes the price), `:half` when only
  # one is filled, `:error` when one is not a price, `:not_submitted`
  # when the form did not show them (the stored price is left as it is).
  defp submitted_pricing(params) do
    case get_in(params, ["provider_settings", "pricing"]) do
      %{} = submitted ->
        ["input", "output"]
        |> Enum.reduce_while(%{}, &put_parsed_price(&2, &1, submitted[&1]))
        |> both_halves()

      _ ->
        :not_submitted
    end
  end

  defp put_parsed_price(acc, key, value) when is_binary(value) do
    case String.trim(value) do
      "" -> {:cont, acc}
      dollars -> put_price(acc, key, Money.parse_dollars(dollars))
    end
  end

  defp put_parsed_price(acc, _key, _missing), do: {:cont, acc}

  defp put_price(acc, key, {:ok, dollars}), do: {:cont, Map.put(acc, key, Money.to_json(dollars))}
  defp put_price(_acc, _key, :error), do: {:halt, :error}

  defp both_halves(%{"input" => _, "output" => _} = pricing), do: pricing
  defp both_halves(pricing) when pricing == %{}, do: pricing
  defp both_halves(:error), do: :error
  defp both_halves(_half), do: :half

  # OpenRouter routing: "never route to" (`provider_preferences.ignore`),
  # "only providers that take every parameter" (`require_parameters`) and the
  # data restrictions (`zdr: true`, `data_collection: "deny"`). The
  # fields are only on an OpenRouter form (`routing_submitted` marks them):
  # any other form leaves the stored preferences alone, and other keys of
  # the preferences (`order`, `sort`…) are kept.
  defp put_routing_preferences(settings, %{
         "provider_settings" => %{"routing_submitted" => "1"} = ps
       }) do
    prefs =
      case settings["provider_preferences"] do
        %{} = prefs -> prefs
        _ -> %{}
      end

    prefs =
      prefs
      |> put_or_drop("ignore", provider_list(ps["routing_ignore"]))
      |> put_or_drop(
        "require_parameters",
        if(ps["routing_require_parameters"] == "true", do: true)
      )
      |> put_restriction("zdr", true, ps["routing_zdr"])
      |> put_restriction("data_collection", "deny", ps["routing_deny_data_collection"])

    if prefs == %{},
      do: Map.delete(settings, "provider_preferences"),
      else: Map.put(settings, "provider_preferences", prefs)
  end

  defp put_routing_preferences(settings, _params), do: settings

  # A data restriction is dropped only by its own box, unticked: a form
  # without the box leaves it, and so does the box a value it does not stand
  # for (`data_collection: "allow"`).
  defp put_restriction(prefs, key, value, "true"), do: Map.put(prefs, key, value)

  defp put_restriction(prefs, key, value, "false"),
    do: if(prefs[key] == value, do: Map.delete(prefs, key), else: prefs)

  defp put_restriction(prefs, _key, _value, _not_submitted), do: prefs

  @routing_fields ~w(routing_submitted routing_ignore routing_require_parameters
                     routing_zdr routing_deny_data_collection)

  # A refused save shows the routing fields as typed: the saved settings
  # hold them merged into `provider_preferences`, which the fields do not
  # read back while the form has params.
  defp keep_routing_fields(%Ecto.Changeset{params: %{} = params} = changeset, submitted) do
    typed =
      submitted
      |> get_in(["provider_settings"])
      |> case do
        %{} = ps ->
          Map.take(ps, @routing_fields)

        _ ->
          %{}
      end

    settings = Map.merge(params["provider_settings"] || %{}, typed)
    %{changeset | params: Map.put(params, "provider_settings", settings)}
  end

  defp keep_routing_fields(changeset, _submitted), do: changeset

  defp put_or_drop(map, key, nil), do: Map.delete(map, key)
  defp put_or_drop(map, key, []), do: Map.delete(map, key)
  defp put_or_drop(map, key, value), do: Map.put(map, key, value)

  @doc false
  # The providers typed into "Never route to": split on commas and new lines.
  def provider_list(text) when is_binary(text) do
    text
    |> String.split(~r/[,\n]/)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  def provider_list(_text), do: []

  @doc false
  # The stored "never route to" list as the field shows it.
  def routing_ignore_text(endpoint) do
    case endpoint && get_in(endpoint.provider_settings || %{}, ["provider_preferences", "ignore"]) do
      list when is_list(list) -> list |> Enum.filter(&is_binary/1) |> Enum.join(", ")
      _ -> ""
    end
  end

  @doc false
  def routing_require_parameters?(endpoint),
    do:
      (endpoint &&
         get_in(endpoint.provider_settings || %{}, ["provider_preferences", "require_parameters"])) ==
        true

  @doc false
  # One stored provider preference, or nil.
  def routing_preference(%{provider_settings: %{"provider_preferences" => %{} = prefs}}, key),
    do: prefs[key]

  def routing_preference(_endpoint, _key), do: nil

  defp put_pricing(settings, :not_submitted), do: settings
  defp put_pricing(settings, pricing) when pricing == %{}, do: Map.delete(settings, "pricing")
  defp put_pricing(settings, pricing), do: Map.put(settings, "pricing", pricing)

  defp pricing_error(:half), do: gettext("Enter both prices, or leave both empty.")

  defp pricing_error(:error),
    do: gettext("Enter a price in dollars, for example 0.60 — a number from 0 up to 10 000.")

  defp save_with_pricing(params, pricing, socket) do
    submitted = params

    # Merge submitted provider_settings into the endpoint's existing
    # settings so we don't wipe keys the form doesn't render (current or
    # future). For a brand-new endpoint the existing map is empty.
    existing_settings =
      (socket.assigns.endpoint && socket.assigns.endpoint.provider_settings) || %{}

    provider_settings =
      Map.merge(existing_settings, %{
        "http_referer" => get_in(params, ["provider_settings", "http_referer"]) || "",
        "x_title" => get_in(params, ["provider_settings", "x_title"]) || "",
        # Per-endpoint default TTS voice (used by PhoenixKitAI.speak/3 when
        # the caller passes no voice). Only the TTS type renders this input,
        # so for other types it submits as "" — a harmless no-op.
        "voice" => get_in(params, ["provider_settings", "voice"]) || "",
        # xAI image-gen defaults (OpenAI/OpenRouter use image_size /
        # image_quality columns instead). Only the xAI image_gen form
        # renders these; other types submit "" and clear them.
        "aspect_ratio" => get_in(params, ["provider_settings", "aspect_ratio"]) || "",
        "resolution" => get_in(params, ["provider_settings", "resolution"]) || ""
      })
      |> put_declared_capabilities(params)
      |> put_pricing(pricing)
      |> put_routing_preferences(params)

    params = Map.put(params, "provider_settings", provider_settings)

    # Stamp integration_uuid from the picker's current state — a uuid
    # when one is selected, nil when the operator unpicked (or never
    # picked one). Always writing means an explicit deselect actually
    # clears the column on save instead of silently retaining the
    # previously-stored value. The legacy `provider` column stays at
    # whatever it was (defaults to "openrouter") — not used for
    # resolution anymore, just kept until the column is dropped.
    params = Map.put(params, "integration_uuid", socket.assigns[:active_connection])

    # Parse numeric fields and string lists
    params =
      params
      |> parse_float("temperature")
      |> parse_integer("max_tokens")
      |> parse_float("top_p")
      |> parse_integer("top_k")
      |> parse_float("frequency_penalty")
      |> parse_float("presence_penalty")
      |> parse_float("repetition_penalty")
      |> parse_integer("seed")
      |> parse_integer("dimensions")
      |> parse_string_list("stop")

    save_endpoint(socket, params, submitted)
  end

  # The declaration checkboxes submit "true"/"false" per capability plus the
  # model they were shown for. Ticked ones are stored as "yes"; none ticked
  # removes the declaration. Not rendered (the catalogue knows the model) —
  # nothing submitted, the stored declaration is left to the changeset, which
  # drops it if the model changed.
  defp put_declared_capabilities(settings, params) do
    case get_in(params, ["provider_settings", "capabilities"]) do
      %{"model" => model} = submitted when is_binary(model) and model != "" ->
        flags =
          for flag <- Capabilities.declarable(),
              key = Atom.to_string(flag),
              submitted[key] == "true",
              into: %{},
              do: {key, "yes"}

        if flags == %{},
          do: Map.delete(settings, "capabilities"),
          else: Map.put(settings, "capabilities", Map.put(flags, "model", model))

      _ ->
        settings
    end
  end

  defp maybe_handle_provider_change(params, socket) do
    new_provider = params["provider"]
    current_provider = socket.assigns[:current_provider]

    provider_changed? =
      is_binary(new_provider) and is_binary(current_provider) and new_provider != current_provider

    if provider_changed? do
      # Clear the model id too — model strings are provider-shaped
      # ("anthropic/claude-3-opus" on OpenRouter, "mistral-large-latest"
      # on Mistral) and a stale id from the previous provider would
      # silently survive into save if the operator never re-picked.
      # Use "" rather than nil — the template's `params["model"] ||
      # @endpoint.model` fallback would otherwise resurface the saved
      # model (nil is falsy in Elixir, "" is truthy).
      #
      # Also clear provider-specific defaults: voice slugs are
      # provider-specific (Mistral catalogue vs OpenRouter preset names /
      # xAI voice_id), and xAI's aspect_ratio/resolution don't apply to
      # OpenAI size/quality endpoints (and vice versa).
      provider_settings =
        (params["provider_settings"] || %{})
        |> Map.put("voice", "")
        |> Map.put("aspect_ratio", "")
        |> Map.put("resolution", "")

      connection = provider_change_connection(socket, new_provider)

      params =
        params
        |> Map.put("base_url", "")
        |> Map.put("model", "")
        |> Map.put("provider_settings", provider_settings)
        |> then(&if(connection, do: Map.put(&1, "integration_uuid", connection.uuid), else: &1))

      socket =
        socket
        |> assign(:active_connection, nil)
        |> assign(:selected_uuids, [])
        |> assign(:integration_connected, false)
        |> reset_model_picker()
        |> maybe_reset_tts_model_type(new_provider)
        |> pick_connection(connection)

      {params, socket}
    else
      {params, socket}
    end
  end

  # The connection to pick for a provider just chosen: its only usable one.
  # On an edited endpoint, only when that is the stored connection or none
  # is stored — the stored choice is not replaced by another.
  defp provider_change_connection(socket, provider) do
    stored = socket.assigns.endpoint && socket.assigns.endpoint.integration_uuid

    case sole_usable_connection(socket.assigns.provider_connections, provider) do
      %{uuid: uuid} = connection when is_nil(stored) or stored == uuid -> connection
      _ -> nil
    end
  end

  defp pick_connection(socket, nil), do: socket

  defp pick_connection(socket, %{uuid: uuid}) do
    socket
    |> assign(:active_connection, uuid)
    |> assign(:selected_uuids, [uuid])
    |> assign(:integration_connected, true)
    |> maybe_fetch_models_on_load(true)
  end

  # Switching to a provider whose current `model_type` isn't offered for
  # it (TTS isn't model-discoverable on xAI; image generation isn't
  # supported at all on e.g. Mistral/DeepSeek) would otherwise leave the
  # picker's hidden `<option>` still assigned, with the select showing
  # no visible selection at all. Reset to the always-available "Chat /
  # Completion" type instead.
  # A provider that only speaks has the one type.
  defp maybe_reset_tts_model_type(socket, new_provider) do
    if Endpoint.speech_only?(new_provider),
      do: assign(socket, :model_type, :tts),
      else: reset_unoffered_model_type(socket, new_provider)
  end

  defp reset_unoffered_model_type(socket, new_provider) do
    case socket.assigns.model_type do
      :tts ->
        if Endpoint.tts_model_picker?(new_provider),
          do: socket,
          else: assign(socket, :model_type, :text)

      :image_gen ->
        if Endpoint.image_gen_model_picker?(new_provider),
          do: socket,
          else: assign(socket, :model_type, :text)

      _ ->
        socket
    end
  end

  # The task that runs this is unlinked, so a raise or exit in it would
  # otherwise send nothing and leave the picker loading forever. Whatever
  # happens, the LiveView gets a result.
  defp validate_and_record(connection_uuid) do
    result = Integrations.validate_connection(connection_uuid)
    Integrations.record_validation(connection_uuid, result)
    result
  rescue
    _ -> {:error, :request_failed}
  catch
    _kind, _reason -> {:error, :request_failed}
  end

  defp reload_connections(socket) do
    connections = load_all_provider_connections()
    current_active = socket.assigns[:active_connection]
    endpoint_uuid = socket.assigns[:endpoint] && socket.assigns.endpoint.integration_uuid

    {active, orphaned} = resolve_reloaded_connection(connections, current_active, endpoint_uuid)
    selected_uuids = picker_selected_uuids(active, orphaned)
    connected = active && Integrations.connected?(active)

    socket
    |> settle_fetch_for_lost_connection(current_active, active)
    |> assign(:provider_connections, connections)
    |> assign(:active_connection, active)
    |> assign(:selected_uuids, selected_uuids)
    |> assign(:integration_connected, connected)
    |> refresh_provider_options(connections)
    |> follow_offered_provider(connections)
  end

  # A new endpoint starts on a provider the dropdown offers (`load_endpoint/3`),
  # but the connections can change while the form is open: the first one of
  # another provider is added, or the last one of the current provider is
  # removed. The dropdown then offers only other providers and shows one of
  # them while the form, the picker and the model fetch still mean the old
  # one — and with a single provider offered the select cannot be changed to
  # correct it. The form follows the dropdown as if the person had chosen it,
  # keeping what they typed. An edited endpoint keeps its stored provider.
  defp follow_offered_provider(%{assigns: %{endpoint: nil}} = socket, connections) do
    current = socket.assigns.current_provider

    case new_endpoint_provider(current, connections) do
      ^current ->
        socket

      provider ->
        typed = socket.assigns.form.params || %{}

        {params, socket} =
          maybe_handle_provider_change(Map.put(typed, "provider", provider), socket)

        socket
        |> assign(:form, to_form(AI.change_endpoint(%Endpoint{}, params)))
        |> assign(:current_provider, provider)
    end
  end

  defp follow_offered_provider(socket, _connections), do: socket

  # A validation or model fetch in flight for a connection that has just
  # gone away will be dropped by the uuid guards when it lands, so the
  # loading state it would have cleared is cleared here.
  defp settle_fetch_for_lost_connection(socket, was, now) when was != now,
    do: reset_model_picker(socket)

  defp settle_fetch_for_lost_connection(socket, _was, _now), do: socket

  # Re-resolves the active connection after the connection list reloads.
  # Keeps the current selection if it still exists; otherwise surfaces a
  # now-deleted pinned integration as an orphan rather than silently
  # switching the endpoint to a different connection.
  defp resolve_reloaded_connection(connections, current_active, endpoint_uuid) do
    cond do
      current_active && Enum.any?(connections, &(&1.uuid == current_active)) ->
        {current_active, nil}

      endpoint_uuid && not Enum.any?(connections, &(&1.uuid == endpoint_uuid)) ->
        {nil, endpoint_uuid}

      true ->
        {nil, nil}
    end
  end

  defp refresh_provider_options(socket, connections) do
    # The "keep current_provider in the list" branch only applies on
    # edit — preserving the endpoint's saved provider when its
    # provider has 0 connections. On `:new`, `current_provider` is
    # the mount default ("openrouter"), not a saved selection;
    # padding it in would surface a dead-end provider whose only
    # path forward is "go set up an integration first."
    editing? = socket.assigns[:endpoint] != nil

    pinned_provider = if editing?, do: socket.assigns[:current_provider]

    assign(
      socket,
      :provider_options,
      provider_options_for(connections, pinned_provider)
    )
  end

  # Loads connections for every AI provider in one shot. The picker
  # filters client-side via its `provider` attr (matches `data["provider"]`),
  # so feeding it the union lets a `provider` field change in the form
  # immediately re-filter the cards without a server round-trip — and
  # without us having to track which provider the connections are for.
  defp load_all_provider_connections do
    Endpoint.valid_providers()
    |> Enum.flat_map(&Integrations.list_connections/1)
  end

  # Provider-dropdown options filtered to providers with at least one
  # configured integration. Two special cases:
  #
  # * **No connections anywhere** → fall back to the full provider list
  #   so the dropdown is still usable while the operator follows the
  #   "Settings → Integrations" hint to set one up. Checked against the
  #   raw connection list (not the connection set + current_provider)
  #   so the mount-default `current_provider = "openrouter"` doesn't
  #   silently turn the full-fallback into "just OpenRouter".
  #
  # * **Editing an endpoint whose provider has 0 connections** → keep
  #   the endpoint's saved provider in the list so the user's
  #   selection doesn't vanish mid-flow.
  defp provider_options_for(connections, current_provider) do
    available_from_connections =
      connections
      |> Enum.map(& &1.data["provider"])
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    if MapSet.size(available_from_connections) == 0 do
      Endpoint.provider_options()
    else
      available =
        if current_provider,
          do: MapSet.put(available_from_connections, current_provider),
          else: available_from_connections

      Enum.filter(Endpoint.provider_options(), fn {_label, key} ->
        MapSet.member?(available, key)
      end)
    end
  end

  # Normalise a form field value (always a string from HTML) into the
  # shape the changeset expects. Blank strings become nil; invalid
  # numeric input is left untouched so Ecto can emit its own error.
  defp parse_field(params, key, parser) do
    case params[key] do
      nil -> params
      "" -> Map.put(params, key, nil)
      val when is_binary(val) -> Map.put(params, key, parser.(val, params[key]))
      _ -> params
    end
  end

  defp parse_float(params, key) do
    parse_field(params, key, fn val, original ->
      # Only a number with nothing after it: "1.5abc" is left for the
      # changeset to refuse, not saved as 1.5.
      case Float.parse(val) do
        {num, ""} -> num
        _ -> original
      end
    end)
  end

  defp parse_integer(params, key) do
    parse_field(params, key, fn val, original ->
      case Integer.parse(val) do
        {num, ""} -> num
        _ -> original
      end
    end)
  end

  # The form has no field showing errors on `provider_settings` (a refused
  # capability declaration or manual price): a refusal there would otherwise
  # leave the page as it was, with no word of why nothing was saved.
  defp settings_error_flash(socket, %Ecto.Changeset{errors: errors}) do
    case for({:provider_settings, error} <- errors, do: translate_error(error)) do
      [] -> socket
      messages -> put_flash(socket, :error, Enum.join(messages, " "))
    end
  end

  defp parse_string_list(params, key) do
    parse_field(params, key, fn val, _original ->
      list =
        val
        |> String.split(~r/[\r\n]+/)
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))

      if list == [], do: nil, else: list
    end)
  end

  defp save_endpoint(socket, params, submitted) do
    opts = actor_opts(socket) ++ [scope: Access.session_scope(socket)]

    result =
      if socket.assigns.endpoint do
        AI.update_endpoint(socket.assigns.endpoint, params, opts)
      else
        AI.create_endpoint(params, opts)
      end

    case result do
      {:ok, endpoint} ->
        action = if socket.assigns.endpoint, do: :updated, else: :created
        message = save_success_message(endpoint, action)

        {:noreply,
         socket
         |> put_flash(:info, message)
         |> push_navigate(to: PhoenixKitAI.Routes.ai_path())}

      {:error, changeset} ->
        {:noreply,
         socket
         |> settings_error_flash(changeset)
         |> assign(:form, to_form(keep_routing_fields(changeset, submitted)))}
    end
  rescue
    e ->
      Logger.error(
        "Endpoint save failed: " <>
          MessageShape.describe(e)
      )

      {:noreply, put_flash(socket, :error, gettext("Something went wrong. Please try again."))}
  end

  # Builds the post-save flash message, appending a soft warning when the
  # endpoint's `provider` points at an integration that is not currently
  # connected AND there is no legacy `api_key` fallback. Save still
  # succeeds — the user is free to connect the integration afterwards.
  #
  # `action` is an atom (not a raw English string) precisely so the flash
  # is fully translatable — interpolating "created"/"updated" into a
  # gettext msgid would leave that word untranslated in every non-English
  # locale. Same two-literal-calls pattern as `prompt_form.ex`.
  defp save_success_message(endpoint, action) do
    base =
      case action do
        :created -> gettext("Endpoint created successfully")
        :updated -> gettext("Endpoint updated successfully")
      end

    case integration_warning(endpoint) do
      nil -> base
      warning -> base <> ". " <> warning
    end
  end

  @doc false
  # Public for testability. Returns the soft-warning string for an
  # endpoint whose chosen integration isn't reachable AND has no legacy
  # `api_key` fallback. Returns nil when any branch of the resolution
  # ladder keeps the endpoint working at request time. Mirrors the
  # ladder in `OpenRouterClient.resolve_api_key/1` so the warning can't
  # disagree with what the next request would actually do.
  def integration_warning(endpoint) when is_map(endpoint) do
    integration_uuid = Map.get(endpoint, :integration_uuid)
    provider = Map.get(endpoint, :provider)
    api_key = Map.get(endpoint, :api_key)

    cond do
      # Endpoint pinned via integration_uuid — that specific row is
      # the source of truth, regardless of what the legacy `provider`
      # column still says.
      present?(integration_uuid) and Integrations.connected?(integration_uuid) ->
        nil

      # Legacy endpoint with a stored api_key — fallback path still works.
      present?(api_key) ->
        nil

      # Pinned to an integration that isn't reachable — surface that.
      present?(integration_uuid) ->
        gettext(
          "The selected integration is not connected — requests will fail until you connect it in Settings → Integrations."
        )

      # No integration_uuid, but the legacy `provider` column may
      # carry a uuid (pre-V107) or a `provider:name` string. The
      # dual-input shim handles both shapes.
      present?(provider) ->
        provider_connection_warning(provider)

      true ->
        gettext(
          "No integration configured for this endpoint. Set up the API key in Settings → Integrations."
        )
    end
  end

  # Soft warning for an endpoint resolved via the legacy `provider`
  # column — nil when that provider's integration is reachable.
  defp provider_connection_warning(provider) do
    if Integrations.connected?(provider) do
      nil
    else
      gettext(
        "The %{provider} integration is not connected — requests will fail until you connect it in Settings → Integrations.",
        provider: "\"#{provider}\""
      )
    end
  end

  # True when `value` is a non-empty binary.
  defp present?(value), do: is_binary(value) and value != ""

  # Captures the current admin/user's UUID so the Activity feed can
  # attribute the mutation to the right actor. Returns an empty list
  # when the scope isn't available (e.g. in isolated test sockets).
  defp actor_opts(socket), do: AuthHelpers.actor_opts(socket)

  # PubSub: reload connections when integrations change
  @impl true
  def handle_info({event, _, _}, socket)
      when event in [
             :integration_setup_saved,
             :integration_connected,
             :integration_connection_added
           ] do
    {:noreply, reload_connections(socket)}
  end

  def handle_info({event, _}, socket)
      when event in [:integration_disconnected, :integration_connection_removed] do
    {:noreply, reload_connections(socket)}
  end

  def handle_info({:integration_validated, _, _}, socket) do
    {:noreply, reload_connections(socket)}
  end

  @impl true
  def handle_info(:fetch_models_from_integration, socket) do
    # All three current providers (OpenRouter, Mistral, DeepSeek)
    # expose `<base_url>/models` with an OpenAI-compatible
    # `{"data": [{"id": ...}, ...]}` shape. The fetcher uses the
    # endpoint's `base_url` to hit the right host, and groups by
    # the endpoint's `provider` for IDs without a slash (so Mistral's
    # "mistral-large-latest" and DeepSeek's "deepseek-chat" land in
    # one group rather than each spawning a one-off group).
    #
    # Only fetch for the picker's actual selection. Falling back to
    # "any openrouter:default connection" silently misled operators
    # whose integration was named anything other than "default" (and
    # fetched for a connection the picker did not show as picked).
    active_key = socket.assigns[:active_connection]

    if connection_api_key(active_key) do
      # Validate-then-fetch. The model fetch is gated on a real
      # auth check (`Integrations.validate_connection/2` hits the
      # provider's `validation.url` — `/auth/key` for OpenRouter,
      # which actually verifies the Bearer token) so a bad key
      # can't paint a working-looking model grid.
      #
      # The validation runs in a supervised Task to keep the LV
      # responsive (Req.get is blocking; inline would freeze the LV
      # process for the round-trip). The Task records the validation
      # result (PubSub auto-broadcasts on status change → picker
      # badge updates) and sends `{:validation_done, uuid, result}`
      # back so the LV can decide whether to continue with the model
      # fetch. The message names the connection only — the key is
      # re-resolved wherever it is needed, so a credential never sits
      # in the mailbox.
      #
      # `Task.Supervisor.start_child` (not bare `Task.start`) is the
      # playbook-mandated shape for fire-and-forget LV-spawned work:
      # if the Task crashes (HTTP transport error not caught by
      # `validate_connection`, sandbox exit in tests, etc.) the
      # supervisor restarts/discards rather than orphaning the
      # process. `Task.start_link` is wrong here — a linked crash
      # would take down the LV process.
      #
      # `$callers` propagation: `Task.Supervisor.start_child`
      # doesn't carry the caller chain that `Req.Test.allow/3`
      # walks to find the stubbed plug. We copy the LV's chain
      # into the Task so tests that allow the LV pid also cover
      # this Task.
      parent = self()
      callers = [parent | Process.get(:"$callers", [])]

      Task.Supervisor.start_child(PhoenixKit.TaskSupervisor, fn ->
        Process.put(:"$callers", callers)
        send(parent, {:validation_done, active_key, validate_and_record(active_key)})
      end)

      # Loading-state assigns were already set by the caller's
      # `start_model_fetch_indicators`; leave them alone so the
      # spinner stays visible until validation resolves.
      {:noreply, socket}
    else
      socket =
        socket
        |> stop_model_fetch_indicators()
        |> assign(:models_error, gettext("No API key configured"))

      {:noreply, socket}
    end
  end

  # Validation finished. Guarded on `active_connection` matching the
  # uuid the Task ran for so a stale completion from a previously-picked
  # integration can't repopulate models after the operator switched.
  #
  # Only `{:error, reason}` is a failure: it clears loading and surfaces
  # the auth error, and no model fetch is issued so the grid stays empty
  # (no false-positive "look, models are loading!" while the key can't
  # actually auth). Every other result core returns — `:ok`,
  # `{:ok, note}`, and `:unverified` for a provider with no way to check
  # a connection — proceeds to the model fetch.
  @impl true
  def handle_info({:validation_done, uuid, result}, socket) do
    cond do
      socket.assigns[:active_connection] != uuid ->
        {:noreply, socket}

      match?({:error, _}, result) ->
        {:error, reason} = result

        socket =
          socket
          |> stop_model_fetch_indicators()
          |> assign(:models_error, format_validation_error(reason))

        {:noreply, socket}

      true ->
        {:noreply, start_model_fetch(socket, uuid)}
    end
  end

  # The integration's `/models` fetch is wedged or slow; the picker
  # spinner has been spinning for 10s. Surface a "still loading" hint
  # so the operator knows it's not the UI that's stuck — they can
  # decide to wait or cancel out. The handler is idempotent: if the
  # actual fetch already completed, models_loading is false and we
  # leave models_loading_slow false too (no UI change).
  @impl true
  def handle_info(:model_fetch_slow, socket) do
    if socket.assigns[:models_loading] do
      {:noreply, assign(socket, :models_loading_slow, true)}
    else
      {:noreply, socket}
    end
  end

  # Catch-all for unmatched messages (PubSub from other modules, late
  # replies after navigation, etc.). Log at :debug per the workspace
  # sync precedent — never silently swallow a message we didn't expect.
  @impl true
  def handle_info(msg, socket) do
    Logger.debug(fn ->
      "[PhoenixKitAI.Web.EndpointForm] unhandled handle_info: #{MessageShape.describe(msg)}"
    end)

    {:noreply, socket}
  end

  # Two endpoints may share a connection but have different base URLs.
  # Ignore stale failures as well as successes when the picker changes.
  @impl true
  def handle_async({:model_fetch, id, uuid, type}, result, socket) do
    if socket.assigns.loaded_id == id and socket.assigns.active_connection == uuid and
         socket.assigns.model_type == type do
      {:noreply, finish_model_fetch(socket, result)}
    else
      {:noreply, socket}
    end
  end

  defp finish_model_fetch(socket, {:ok, result}), do: apply_model_fetch(socket, result)

  defp finish_model_fetch(socket, {:exit, reason}) do
    Logger.warning(fn ->
      "[PhoenixKitAI.Web.EndpointForm] model fetch crashed: #{MessageShape.describe_exit(reason)}"
    end)

    socket
    |> stop_model_fetch_indicators()
    |> assign(:models_error, gettext("Something went wrong. Please try again."))
  end

  # Private helpers

  # The connection's stored API key, or nil when there is none to use.
  defp connection_api_key(uuid) when is_binary(uuid) do
    case Integrations.get_credentials(uuid) do
      {:ok, %{"api_key" => api_key}} when is_binary(api_key) and api_key != "" -> api_key
      _ -> nil
    end
  end

  defp connection_api_key(_uuid), do: nil

  # Runs the `/models` fetch (and, for TTS, the voice catalogue) off the
  # LV process: the round-trip can take the client's full 15s timeout,
  # and inline it would freeze the form and starve the 10s "still
  # loading" timer of the chance to render its hint.
  #
  # The result is tagged with the connection and model type it was
  # fetched for; `handle_async/3` drops it when the operator has moved
  # on from either.
  defp start_model_fetch(socket, uuid) do
    model_type = socket.assigns.model_type
    base_url = current_models_base_url(socket)

    fetch_opts = [
      # Always assigned in mount (defaults to :text), so no fallback needed.
      model_type: model_type,
      base_url: base_url,
      fallback_provider: socket.assigns[:current_provider]
    ]

    start_async(socket, {:model_fetch, socket.assigns.loaded_id, uuid, model_type}, fn ->
      fetch_models_and_voices(uuid, model_type, base_url, fetch_opts)
    end)
  end

  defp fetch_models_and_voices(uuid, model_type, base_url, fetch_opts) do
    case connection_api_key(uuid) do
      nil ->
        {:error, :no_api_key}

      api_key ->
        if ElevenLabs.provider?(fetch_opts[:fallback_provider]),
          do: fetch_elevenlabs(api_key, base_url),
          else: fetch_openai_shaped(api_key, model_type, base_url, fetch_opts)
    end
  rescue
    # Catch before the task terminates: OTP's crash report would include
    # the exception message and stack arguments, which may carry a key.
    _ -> {:error, :request_failed}
  catch
    _kind, _reason -> {:error, :request_failed}
  end

  defp fetch_openai_shaped(api_key, model_type, base_url, fetch_opts) do
    with {:ok, grouped} <- OpenRouterClient.fetch_models_grouped(api_key, fetch_opts) do
      {:ok, grouped, fetch_voices(api_key, model_type, base_url)}
    end
  end

  # Two lists under two permissions of the key: one refused leaves the other.
  # Without the voices the form has a text field for the voice id; without
  # the models it says what is missing and takes a typed model id.
  defp fetch_elevenlabs(api_key, base_url) do
    voices =
      case ElevenLabs.fetch_voices(api_key, base_url) do
        {:ok, voices} -> voices
        {:error, _reason} -> []
      end

    case ElevenLabs.fetch_models(api_key, base_url) do
      {:ok, models} -> {:ok, [{"elevenlabs", models}], voices}
      {:error, reason} -> {:error, reason, voices}
    end
  end

  # For TTS endpoints, also fetch the provider's voice catalogue so the
  # form can render a picker instead of a free-text field. Mistral-only
  # (`/audio/voices`); any non-200 (e.g. OpenRouter has no such endpoint)
  # falls back to an empty list, which the template renders as the
  # free-text voice input. Runs right after the model fetch, in the same
  # task, and only fires for `:tts`.
  defp fetch_voices(api_key, :tts, base_url) do
    case OpenRouterClient.fetch_voices(api_key, base_url: base_url) do
      {:ok, voices} -> voices
      {:error, _reason} -> []
    end
  end

  defp fetch_voices(_api_key, _model_type, _base_url), do: []

  defp apply_model_fetch(socket, {:ok, grouped, voices}) do
    # Intentionally NOT calling `record_validation(:ok)` here —
    # OpenRouter's `/models` endpoint is effectively public
    # (returns 200 + the model list for any / no Bearer token),
    # so fetch success doesn't prove the api_key can actually
    # authenticate a chat completion. The real auth check is the
    # provider's `validation.url` (`/auth/key` for OpenRouter),
    # which runs before this fetch is started.

    # Flatten for easy lookup
    models =
      grouped
      |> Enum.flat_map(fn {_provider, models} -> models end)

    # Discovery may finish after the operator changes or clears the model.
    # Resolve the current form value, including an explicit blank.
    selected_model = find_model(models, socket.assigns.form[:model].value)

    # When the response groups under a single provider (Mistral /
    # DeepSeek / any direct API whose model IDs don't carry a
    # `provider/model` slash), the "select provider" dropdown is a
    # one-option click that gates the grid behind needless friction.
    # Auto-select the sole group so the operator lands directly on
    # the model cards. The grid clear-button still lets them empty
    # the selection if they want to dismiss the picker.
    {selected_provider, provider_models} =
      case grouped do
        [{provider, models}] -> {provider, models}
        _ -> {socket.assigns[:selected_provider], socket.assigns[:provider_models] || []}
      end

    socket
    |> stop_model_fetch_indicators()
    |> assign(:models, models)
    |> assign(:models_grouped, grouped)
    |> assign(:models_error, nil)
    |> assign(:selected_model, selected_model)
    |> assign(:selected_provider, selected_provider)
    |> assign(:provider_models, provider_models)
    |> assign(:voices, voices)
  end

  defp apply_model_fetch(socket, {:error, reason, voices}),
    do: socket |> apply_model_fetch({:error, reason}) |> assign(:voices, voices)

  defp apply_model_fetch(socket, {:error, :no_api_key}) do
    socket
    |> stop_model_fetch_indicators()
    |> assign(:models_error, gettext("No API key configured"))
  end

  defp apply_model_fetch(socket, {:error, reason}) do
    # Log the failure with grep-able context (provider + reason shape) so
    # operators can correlate "model dropdown is empty" reports with
    # upstream API issues. Provider is the form-side selection at
    # the time of fetch.
    Logger.warning(fn ->
      "[PhoenixKitAI.Web.EndpointForm] model fetch failed: " <>
        "provider=#{inspect(socket.assigns[:current_provider])}, " <>
        "reason=#{MessageShape.describe(reason)}"
    end)

    socket
    |> stop_model_fetch_indicators()
    |> assign(:models_error, PhoenixKitAI.Errors.message(reason))
  end

  defp format_validation_error(reason) when is_binary(reason), do: reason
  defp format_validation_error(reason), do: PhoenixKitAI.Errors.message(reason)

  defp find_model(models, model_id) do
    Enum.find(models, fn m -> m.id == model_id end)
  end

  # The model-type picker drives which `model_type` filter the fetch
  # uses. Embedding models come from a curated list, not this picker;
  # anything unrecognised falls back to chat.
  defp parse_model_type("tts"), do: :tts
  defp parse_model_type("image_gen"), do: :image_gen
  defp parse_model_type(_), do: :text

  # Infer an existing endpoint's type from its saved model id so editing
  # a TTS/image-gen endpoint opens on the right filter (and shows the
  # voice / size+quality fields). Mirrors Endpoint.kind/1's heuristic.
  defp model_type_for(model, provider) do
    case Endpoint.kind(%Endpoint{model: model, provider: provider}) do
      type when type in [:tts, :image_gen] -> type
      _ -> :text
    end
  end

  # --- ElevenLabs voices ------------------------------------------------

  attr(:voices, :list, required: true)
  attr(:value, :string, required: true)
  attr(:language, :string, default: "", doc: "The language the list is narrowed to.")

  @doc """
  The default voice of an ElevenLabs endpoint: the account's voices with their
  accent, gender and age, narrowed by language, and a sample of the picked one.
  A stored voice the list lacks stays selectable, so a save never drops it.
  """
  def elevenlabs_voice_picker(assigns) do
    picked = Enum.find(assigns.voices, &(&1.voice_id == assigns.value))

    shown =
      Enum.filter(
        assigns.voices,
        &(assigns.language == "" or assigns.language in spoken_languages(&1) or &1 == picked)
      )

    # Each name once, however many voices share it.
    names =
      assigns.voices
      |> Enum.flat_map(&spoken_languages/1)
      |> Enum.uniq()
      |> Map.new(&{&1, language_label(&1)})

    options = Enum.map(shown, &{voice_label(&1, names), &1.voice_id})

    unlisted =
      if picked == nil and assigns.value != "", do: [{assigns.value, assigns.value}], else: []

    assigns =
      assign(assigns,
        picked: picked,
        options: unlisted ++ options,
        languages: names |> Enum.map(fn {code, name} -> {name, code} end) |> Enum.sort()
      )

    ~H"""
    <div id="endpoint-elevenlabs-voice" class="flex flex-wrap items-end gap-3">
      <div :if={length(@languages) > 1} class="min-w-40">
        <.select
          id="endpoint-voice-language"
          name="voice_language"
          label={gettext("Language")}
          value={@language}
          options={[{gettext("All languages"), ""} | @languages]}
          phx-change="filter_voices"
        />
      </div>
      <div class="min-w-64 flex-1 max-w-xl">
        <.select
          id="endpoint-voice"
          name="endpoint[provider_settings][voice]"
          label={gettext("Voice")}
          value={@value}
          prompt={gettext("— Select —")}
          options={@options}
        />
      </div>
      <%!-- keyed by the voice, so another one loads its own sample --%>
      <audio
        :if={@picked && @picked.preview_url}
        id={"endpoint-voice-sample-" <> @picked.voice_id}
        src={@picked.preview_url}
        controls
        preload="none"
        aria-label={gettext("Sample of the voice")}
        class="h-10"
      >
      </audio>
    </div>
    <p :if={@value == ""} class="fieldset-label text-warning mt-1">
      {gettext("Pick a voice — this provider can't generate speech without one.")}
    </p>
    <p :if={@value != ""} class="fieldset-label text-base-content/50 mt-1">
      {gettext("Used when speak/3 is called without an explicit voice.")}
    </p>
    """
  end

  # The language a voice is labelled with, and those it is verified for.
  defp spoken_languages(voice) do
    [voice.labels["language"] | Enum.map(voice.verified_languages, & &1["language"])]
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
  end

  # "Sarah - Mature, Reassuring — English, american, female"
  defp voice_label(voice, language_names) do
    [
      language_names[voice.labels["language"]],
      voice.labels["accent"],
      voice.labels["gender"]
    ]
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> case do
      [] -> voice.name
      about -> "#{voice.name} — #{Enum.join(about, ", ")}"
    end
  end

  # Core's name of the language (its region dropped: a voice's label has none).
  defp language_label(code) do
    case Languages.display_name(code) do
      name when is_binary(name) and name != "" -> name |> String.split(" (") |> hd()
      _ -> code
    end
  end

  # --- TTS voice cascade (speaker → mood) -------------------------------
  #
  # Mistral's voice catalogue is a flat list where each entry's `name` is
  # "Speaker - Mood" (e.g. "Paul - Neutral", "Jane - Sarcasm"). The form
  # presents it as Mistral Studio does — pick a speaker, then a mood —
  # while the stored value stays the full voice slug. These helpers are
  # public so the colocated HEEx can call them (same convention as
  # `format_number/1` etc.).

  @doc false
  # Groups voices by {speaker, language} into ordered speaker entries,
  # each carrying its moods (sorted). One entry per speaker the form
  # renders in the first dropdown.
  def voice_speakers(voices) do
    voices
    |> Enum.map(&decompose_voice/1)
    |> Enum.group_by(&{&1.speaker, &1.language})
    |> Enum.map(fn {{speaker, language}, moods} ->
      %{
        key: "#{language}:#{speaker}",
        speaker: speaker,
        language: language,
        label: speaker_label(speaker, language),
        voices: Enum.sort_by(moods, & &1.mood)
      }
    end)
    |> Enum.sort_by(& &1.label)
  end

  @doc false
  # The speaker-group key that owns `slug` — used to preselect the
  # speaker dropdown when editing an endpoint that already has a voice.
  def speaker_for_voice(speakers, slug) when is_binary(slug) and slug != "" do
    Enum.find_value(speakers, fn sp ->
      if Enum.any?(sp.voices, &(&1.slug == slug)), do: sp.key
    end)
  end

  def speaker_for_voice(_speakers, _slug), do: nil

  @doc false
  def humanize_language(nil), do: nil
  def humanize_language(code) when is_binary(code), do: Map.get(language_names(), code, code)

  defp decompose_voice(voice) do
    {speaker, mood} =
      case String.split(voice.name, " - ", parts: 2) do
        [speaker, mood] -> {String.trim(speaker), String.trim(mood)}
        [single] -> {String.trim(single), String.trim(single)}
      end

    %{slug: voice.slug, speaker: speaker, mood: mood, language: voice.language}
  end

  defp speaker_label(speaker, language) do
    case humanize_language(language) do
      nil -> speaker
      lang -> "#{speaker} — #{lang}"
    end
  end

  defp language_names do
    %{
      "en_us" => gettext("English (US)"),
      "en_gb" => gettext("English (UK)"),
      "fr_fr" => gettext("French"),
      "es_es" => gettext("Spanish"),
      "de_de" => gettext("German"),
      "it_it" => gettext("Italian"),
      "pt_pt" => gettext("Portuguese"),
      "nl_nl" => gettext("Dutch")
    }
  end

  # Default voice slug when the operator switches speaker: the speaker's
  # "Neutral" mood if present, else its first mood.
  defp default_voice_slug(voices, speaker_key) do
    case Enum.find(voice_speakers(voices), &(&1.key == speaker_key)) do
      %{voices: moods} ->
        neutral = Enum.find(moods, &(String.downcase(&1.mood) == "neutral"))
        (neutral || List.first(moods)).slug

      _ ->
        ""
    end
  end

  # Writes `provider_settings.voice` into the form params (merging, so
  # other in-progress edits survive) and rebuilds the form. No `:action`
  # is stamped — same as `validate`, so this doesn't surface errors.
  defp put_voice_param(socket, value) do
    params = socket.assigns.form.params || %{}
    provider_settings = Map.put(Map.get(params, "provider_settings", %{}), "voice", value)
    params = Map.put(params, "provider_settings", provider_settings)
    changeset = AI.change_endpoint(socket.assigns.endpoint || %Endpoint{}, params)
    assign(socket, :form, to_form(changeset))
  end

  # Sets the loading indicator and schedules a 10s "still loading"
  # timer. The timer ref is stashed on the socket so the completion
  # handlers can cancel it. If the fetch completes before 10s, the
  # timer fires harmlessly into the no-op branch of the slow handler.
  # If 10s passes first, the spinner gains a "still loading" hint so
  # the operator knows it's not a wedged UI.
  defp start_model_fetch_indicators(socket) do
    cancel_model_fetch_slow_timer(socket)

    timer_ref = Process.send_after(self(), :model_fetch_slow, 10_000)

    socket
    |> assign(:models_loading, true)
    |> assign(:models_loading_slow, false)
    |> assign(:models_error, nil)
    |> assign(:model_fetch_slow_timer, timer_ref)
  end

  # Reset path — fetch completed (success or error). Cancels the
  # 10s timer if still pending and clears all loading-state assigns.
  defp stop_model_fetch_indicators(socket) do
    cancel_model_fetch_slow_timer(socket)

    socket
    |> assign(:models_loading, false)
    |> assign(:models_loading_slow, false)
    |> assign(:model_fetch_slow_timer, nil)
  end

  defp cancel_model_fetch_slow_timer(socket) do
    case socket.assigns[:model_fetch_slow_timer] do
      ref when is_reference(ref) -> Process.cancel_timer(ref)
      _ -> :ok
    end
  end

  # Resolves the base URL the model fetcher should hit.
  #
  # Reuses the saved endpoint's (or recommendation source's) base URL only
  # when the selected provider matches the endpoint's saved provider. Otherwise
  # the operator switched providers in edit mode and the saved URL is
  # for a different host — falling back to it would silently misroute
  # the model fetch (e.g. fetch from openrouter.ai while the active
  # integration is a Mistral key). Falls through to the schema default
  # for the form-side provider, then to OpenRouter's URL as a last
  # resort. A new form without a recommendation takes the second branch.
  defp current_models_base_url(socket) do
    current_provider = socket.assigns[:current_provider]
    endpoint = socket.assigns[:endpoint] || socket.assigns[:model_source_endpoint]
    endpoint_url = endpoint && endpoint.base_url

    cond do
      # Use `&&` throughout: strict `and` raises BadBooleanError on
      # `nil` (which is what `endpoint && endpoint.provider == ...`
      # returns when `endpoint` is nil on the new-endpoint flow).
      endpoint && endpoint.provider == current_provider && present?(endpoint_url) ->
        endpoint_url

      is_binary(current_provider) ->
        Endpoint.default_base_url(current_provider) || OpenRouterClient.base_url()

      true ->
        OpenRouterClient.base_url()
    end
  end

  @doc """
  Parameter definitions with type, constraints, and UI metadata.
  Only parameters we support in the UI are defined here.
  """
  def parameter_definitions do
    %{
      # Basic parameters
      "temperature" => %{
        type: :float,
        label: gettext("Temperature"),
        min: 0,
        max: 2,
        step: 0.01,
        default: 0.7,
        field: :temperature,
        group: :basic,
        description: "Controls randomness in responses"
      },
      "max_tokens" => %{
        type: :integer,
        label: gettext("Max Tokens"),
        min: 1,
        field: :max_tokens,
        group: :basic,
        description: "Maximum tokens to generate"
      },
      "top_p" => %{
        type: :float,
        label: gettext("Top P"),
        min: 0,
        max: 1,
        step: 0.01,
        field: :top_p,
        group: :basic,
        description: "Nucleus sampling threshold"
      },
      "top_k" => %{
        type: :integer,
        label: gettext("Top K"),
        min: 1,
        field: :top_k,
        group: :basic,
        description: "Top-k sampling parameter"
      },
      # Advanced parameters
      "frequency_penalty" => %{
        type: :float,
        label: gettext("Frequency Penalty"),
        min: -2,
        max: 2,
        step: 0.01,
        field: :frequency_penalty,
        group: :advanced,
        description: "Penalize frequent tokens"
      },
      "presence_penalty" => %{
        type: :float,
        label: gettext("Presence Penalty"),
        min: -2,
        max: 2,
        step: 0.01,
        field: :presence_penalty,
        group: :advanced,
        description: "Penalize tokens already present"
      },
      "repetition_penalty" => %{
        type: :float,
        label: gettext("Repetition Penalty"),
        min: 0,
        max: 2,
        step: 0.01,
        field: :repetition_penalty,
        group: :advanced,
        description: "Penalize repeated sequences"
      },
      "seed" => %{
        type: :integer,
        label: gettext("Seed"),
        field: :seed,
        group: :advanced,
        placeholder: gettext("Random"),
        description: "For reproducible outputs"
      },
      "stop" => %{
        type: :string_list,
        label: gettext("Stop Sequences"),
        field: :stop,
        group: :advanced,
        placeholder: gettext("One per line"),
        description: "Sequences that stop generation"
      }
    }
  end

  # The OpenAI-compatible parameters offered for a model whose provider
  # lists none for it (a `/models` that returns plain ids).
  @standard_parameters ~w(temperature max_tokens top_p stop)

  @doc """
  Returns parameters supported by the model, filtered to ones we have UI for.
  Groups them by :basic and :advanced. A model whose `supported_parameters`
  is empty, missing, or names none the form knows gets the standard
  OpenAI-compatible ones — temperature, max tokens, top p and stop sequences.
  """
  def get_supported_params(nil) do
    # No model selected - show all parameters
    definitions = parameter_definitions()
    group_parameters(Map.keys(definitions), definitions)
  end

  def get_supported_params(%AIModel{} = model), do: supported_params(model.supported_parameters)

  def get_supported_params(model) when is_map(model),
    do: supported_params(model["supported_parameters"])

  defp supported_params(supported) do
    definitions = parameter_definitions()

    # A list naming none the form knows (only `tools`, say) is as good as
    # no list.
    keys =
      case Enum.filter(List.wrap(supported), &Map.has_key?(definitions, &1)) do
        [] -> @standard_parameters
        known -> known
      end

    group_parameters(keys, definitions)
  end

  defp group_parameters(keys, definitions) do
    keys
    |> Enum.map(fn key -> {key, definitions[key]} end)
    |> Enum.group_by(fn {_key, def} -> def.group end)
    |> Map.new(fn {group, params} ->
      {group, Enum.sort_by(params, fn {key, _} -> key end)}
    end)
  end

  @doc """
  Gets the max tokens limit for the selected model.
  """
  def model_max_tokens(nil), do: nil

  def model_max_tokens(%AIModel{} = model) do
    model.max_completion_tokens || model.context_length
  end

  def model_max_tokens(model) when is_map(model) do
    model["max_completion_tokens"] || model["context_length"]
  end

  @doc """
  Formats a number with thousands separators, as the page's language groups
  them (`PhoenixKit.Utils.Number.format/2`).
  """
  def format_number(nil), do: "0"

  def format_number(num) when is_integer(num),
    do: Number.format(num, locale: :current)

  def format_number(num) when is_float(num),
    do: num |> round() |> Number.format(locale: :current)

  def format_number(num) when is_binary(num), do: num

  @doc """
  Formats a per-token model price as a per-million-tokens display.

  OpenRouter pricing comes back in two shapes — newer rows use a JSON
  number, older rows use a stringified float. This helper accepts
  either and returns a rounded "$X.XX" string. Returns `nil` for
  empty/missing values so the template can render-or-skip cleanly.

  ## Examples

      iex> EndpointForm.format_price(0.0000015)
      "$1.50"

      iex> EndpointForm.format_price("0.0000015")
      "$1.50"

      iex> EndpointForm.format_price(nil)
      nil
  """
  @spec format_price(number() | String.t() | nil) :: String.t() | nil
  def format_price(nil), do: nil
  def format_price(""), do: nil

  def format_price(value) when is_binary(value) do
    case Float.parse(value) do
      {n, _} -> format_price(n)
      :error -> nil
    end
  end

  def format_price(value) when is_number(value) do
    # `value * 1.0` forces an integer (free-tier 0 pricing) up to float
    # before :erlang.float_to_binary/2, which raises on integer input.
    "$#{:erlang.float_to_binary(value * 1.0 * 1_000_000, decimals: 2)}"
  end

  # The model types the provider can serve; chat always, speech and image
  # generation only where the provider has a model picker for them.
  defp model_type_options(provider) do
    if Endpoint.speech_only?(provider),
      do: [{gettext("Text-to-Speech"), "tts"}],
      else: chat_model_type_options(provider)
  end

  defp chat_model_type_options(provider) do
    [{gettext("Chat / Completion"), "text"}] ++
      if(PhoenixKitAI.Endpoint.tts_model_picker?(provider),
        do: [{gettext("Text-to-Speech"), "tts"}],
        else: []
      ) ++
      if(PhoenixKitAI.Endpoint.image_gen_model_picker?(provider),
        do: [{gettext("Image Generation"), "image_gen"}],
        else: []
      )
  end

  # "Anthropic (12 models)" for each provider in the model list.
  defp provider_options(models_grouped, current_provider) do
    for {provider, models} <- models_grouped do
      {ngettext("%{name} (%{count} model)", "%{name} (%{count} models)", length(models),
         name: group_label(provider, current_provider)
       ), provider}
    end
  end

  @doc false
  # "11 models from Z.ai": how many models a group of the model list has.
  def models_from_label(count, group, current_provider) do
    ngettext("%{count} model from %{provider}", "%{count} models from %{provider}", count,
      provider: group_label(group, current_provider)
    )
  end

  # A group of the model list by name: the endpoint's own provider (a direct
  # API's models carry no vendor prefix) as the provider dropdown names it,
  # an OpenRouter vendor slug as OpenRouter's vendors are named.
  defp group_label(group, group), do: Endpoint.provider_label(group)
  defp group_label(group, _current_provider), do: OpenRouterClient.humanize_provider(group)
end
