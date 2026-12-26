defmodule PhoenixKitAI.Web.PromptForm do
  @moduledoc """
  LiveView for creating and editing AI prompts.

  A prompt is a reusable text template with variable substitution support.
  Variables use the `{{VariableName}}` syntax.
  """

  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitAI.Gettext

  require Logger

  alias PhoenixKit.Settings
  alias PhoenixKit.Utils.Routes
  alias PhoenixKitAI, as: AI
  alias PhoenixKitAI.Prompt
  alias PhoenixKitAI.Web.AuthHelpers
  alias PhoenixKitAI.Web.MessageShape
  alias PhoenixKitWeb.PageHeading

  # ===========================================
  # LIFECYCLE
  # ===========================================

  @impl true
  def mount(_params, _session, socket) do
    # No DB queries in mount/3 — they run twice. The `enabled?` check
    # and the prompt load both happen in `handle_params/3`.
    socket =
      socket
      |> assign(:project_title, nil)
      |> assign(:current_path, Routes.path("/admin/ai"))
      |> assign(:prompt, nil)
      |> assign_form(AI.change_prompt(%Prompt{}))
      |> assign(:page_section, gettext("AI"))
      |> assign(:page_section_path, PhoenixKitAI.Routes.ai_path())
      |> assign(:page_crumbs, [prompts_crumb()])
      |> assign(:page_title, gettext("New prompt"))
      |> assign(
        :page_subtitle,
        gettext("Create reusable prompts with variable substitution")
      )
      |> assign(:loaded_id, :unloaded)

    {:ok, socket}
  end

  defp load_prompt(socket, nil) do
    changeset = AI.change_prompt(%Prompt{})

    socket
    |> assign(:page_crumbs, [prompts_crumb()])
    |> assign(:page_title, gettext("New prompt"))
    |> assign(:prompt, nil)
    |> assign_form(changeset)
  end

  defp load_prompt(socket, id) do
    case AI.get_prompt(id) do
      nil ->
        socket
        |> put_flash(:error, gettext("Prompt not found"))
        |> push_navigate(to: PhoenixKitAI.Routes.ai_path() <> "/prompts")

      prompt ->
        changeset = AI.change_prompt(prompt)

        # The header names the prompt (the trail stops at the list); the
        # tab keeps "Edit <name>".
        socket
        |> assign(:page_crumbs, [prompts_crumb()])
        |> PageHeading.assign_edit(prompt.name)
        |> assign(:prompt, prompt)
        |> assign_form(changeset)
    end
  end

  # Core clears `page_heading` on a live patch within the page; a patch
  # that keeps the same prompt must put it back.
  defp keep_edit_heading(%{assigns: %{prompt: %{name: name}}} = socket),
    do: PageHeading.assign_edit(socket, name)

  defp keep_edit_heading(socket), do: socket

  defp prompts_crumb do
    %{label: gettext("Prompts"), path: PhoenixKitAI.Routes.ai_path() <> "/prompts"}
  end

  @impl true
  def handle_params(params, _url, socket) do
    # Only the edit route has a path id. Query parameters on /new must
    # never select an existing record for the next save.
    id = if socket.assigns.live_action == :edit, do: params["id"]

    if socket.assigns.loaded_id == id do
      {:noreply, keep_edit_heading(socket)}
    else
      handle_initial_params(id, socket)
    end
  end

  defp handle_initial_params(id, socket) do
    if AI.enabled?() do
      socket =
        socket
        |> assign(:project_title, Settings.get_project_title())
        |> load_prompt(id)
        |> assign(:loaded_id, id)

      {:noreply, socket}
    else
      {:noreply,
       socket
       |> put_flash(:error, gettext("AI module is not enabled"))
       |> push_navigate(to: Routes.path("/admin/modules"))}
    end
  end

  # ===========================================
  # EVENT HANDLERS
  # ===========================================

  @impl true
  def handle_event("validate", %{"prompt" => params}, socket) do
    changeset =
      (socket.assigns.prompt || %Prompt{})
      |> AI.change_prompt(params)

    {:noreply, assign_form(socket, changeset)}
  end

  @impl true
  def handle_event("save", %{"prompt" => params}, socket) do
    save_prompt(socket, params)
  end

  # ===========================================
  # PRIVATE HELPERS
  # ===========================================

  # Use the same variables the changeset will persist, including those
  # present only in the system prompt.
  defp assign_form(socket, changeset) do
    socket
    |> assign(:form, to_form(changeset))
    |> assign(:extracted_variables, Ecto.Changeset.get_field(changeset, :variables, []))
    |> assign(:invalid_variables, invalid_variables(changeset))
  end

  # `{{Target Language}}` is not a variable (a name is letters, digits and
  # underscores) and goes to the model as written: said under the fields,
  # without blocking the save — a prompt may mean the braces literally.
  defp invalid_variables(changeset) do
    [:content, :system_prompt]
    |> Enum.flat_map(&Prompt.invalid_variables(Ecto.Changeset.get_field(changeset, &1)))
    |> Enum.uniq()
  end

  defp save_prompt(socket, params) do
    opts = actor_opts(socket)

    result =
      if socket.assigns.prompt do
        AI.update_prompt(socket.assigns.prompt, params, opts)
      else
        AI.create_prompt(params, opts)
      end

    case result do
      {:ok, _prompt} ->
        message =
          if socket.assigns.prompt,
            do: gettext("Prompt updated successfully"),
            else: gettext("Prompt created successfully")

        {:noreply,
         socket
         |> put_flash(:info, message)
         |> push_navigate(to: PhoenixKitAI.Routes.ai_path() <> "/prompts")}

      {:error, changeset} ->
        {:noreply, assign_form(socket, changeset)}
    end
  rescue
    e ->
      Logger.error(
        "Prompt save failed: " <>
          MessageShape.describe_exit({e, __STACKTRACE__})
      )

      {:noreply, put_flash(socket, :error, gettext("Something went wrong. Please try again."))}
  end

  defp actor_opts(socket), do: AuthHelpers.actor_opts(socket)

  # Catch-all so an unexpected PubSub message or deferred-task reply
  # from a future code path can't crash the form. The LV doesn't
  # subscribe today; the message is logged by shape at :debug, as the
  # other admin LVs do.
  @impl true
  def handle_info(msg, socket) do
    Logger.debug(fn ->
      "[PhoenixKitAI.Web.PromptForm] unhandled handle_info: #{MessageShape.describe(msg)}"
    end)

    {:noreply, socket}
  end
end
