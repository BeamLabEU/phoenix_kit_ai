defmodule PhoenixKitAI.Routes do
  @moduledoc """
  Route module for PhoenixKit AI admin routes.

  Defines all admin LiveView routes for the AI module. Both `admin_locale_routes/0`
  and `admin_routes/0` define the same routes — one for localized paths (with
  `/:locale` prefix) and one for non-localized paths.

  Called by PhoenixKit's integration via the `route_module/0` callback.
  """

  alias PhoenixKit.Utils.Routes

  @doc """
  Admin routes for localized paths (with /:locale prefix).
  """
  def admin_locale_routes do
    quote do
      live("/admin/ai", PhoenixKitAI.Web.Endpoints, :index, as: :ai_index_localized)

      live("/admin/ai/endpoints", PhoenixKitAI.Web.Endpoints, :endpoints,
        as: :ai_endpoints_localized
      )

      live("/admin/ai/endpoints/new", PhoenixKitAI.Web.EndpointForm, :new,
        as: :ai_endpoint_new_localized
      )

      live("/admin/ai/endpoints/:id/edit", PhoenixKitAI.Web.EndpointForm, :edit,
        as: :ai_endpoint_edit_localized
      )

      live("/admin/ai/prompts", PhoenixKitAI.Web.Prompts, :index, as: :ai_prompts_localized)

      live("/admin/ai/prompts/new", PhoenixKitAI.Web.PromptForm, :new,
        as: :ai_prompt_new_localized
      )

      live("/admin/ai/prompts/:id/edit", PhoenixKitAI.Web.PromptForm, :edit,
        as: :ai_prompt_edit_localized
      )

      # The Lab: One-shot (runs) and Conversation (turn by turn, and Live).
      # /lab/voice, /playground and /experiments are old addresses.
      live("/admin/ai/lab", PhoenixKitAI.Web.Experiments, :index, as: :ai_lab_localized)

      live("/admin/ai/lab/chat", PhoenixKitAI.Web.LabChat, :index, as: :ai_lab_chat_localized)

      live("/admin/ai/lab/chat/:uuid", PhoenixKitAI.Web.LabChat, :show,
        as: :ai_lab_chat_show_localized
      )

      live("/admin/ai/lab/live", PhoenixKitAI.Web.LabLive, :index, as: :ai_lab_live_localized)

      live("/admin/ai/lab/live/:uuid", PhoenixKitAI.Web.LabLive, :show,
        as: :ai_lab_live_show_localized
      )

      live("/admin/ai/lab/voice", PhoenixKitAI.Web.LabLive, :index, as: :ai_lab_voice_localized)

      live("/admin/ai/lab/:uuid", PhoenixKitAI.Web.Experiments, :show, as: :ai_lab_run_localized)

      live("/admin/ai/playground", PhoenixKitAI.Web.Experiments, :index,
        as: :ai_playground_localized
      )

      live("/admin/ai/playground/:uuid", PhoenixKitAI.Web.Experiments, :show,
        as: :ai_experiment_localized
      )

      live("/admin/ai/experiments", PhoenixKitAI.Web.Experiments, :index,
        as: :ai_experiments_localized
      )

      live("/admin/ai/experiments/:uuid", PhoenixKitAI.Web.Experiments, :show,
        as: :ai_experiment_old_localized
      )

      live("/admin/ai/usage", PhoenixKitAI.Web.Endpoints, :usage, as: :ai_usage_localized)
      live("/admin/ai/tasks", PhoenixKitAI.Web.Tasks, :index, as: :ai_tasks_localized)
      live("/admin/ai/reviews", PhoenixKitAI.Web.Reviews, :index, as: :ai_reviews_localized)
    end
  end

  @doc """
  Admin routes for non-localized paths.
  """
  def admin_routes do
    quote do
      live("/admin/ai", PhoenixKitAI.Web.Endpoints, :index, as: :ai_index)
      live("/admin/ai/endpoints", PhoenixKitAI.Web.Endpoints, :endpoints, as: :ai_endpoints)
      live("/admin/ai/endpoints/new", PhoenixKitAI.Web.EndpointForm, :new, as: :ai_endpoint_new)

      live("/admin/ai/endpoints/:id/edit", PhoenixKitAI.Web.EndpointForm, :edit,
        as: :ai_endpoint_edit
      )

      live("/admin/ai/prompts", PhoenixKitAI.Web.Prompts, :index, as: :ai_prompts)
      live("/admin/ai/prompts/new", PhoenixKitAI.Web.PromptForm, :new, as: :ai_prompt_new)
      live("/admin/ai/prompts/:id/edit", PhoenixKitAI.Web.PromptForm, :edit, as: :ai_prompt_edit)

      # The Lab: One-shot (runs) and Conversation (turn by turn, and Live).
      # /lab/voice, /playground and /experiments are old addresses.
      live("/admin/ai/lab", PhoenixKitAI.Web.Experiments, :index, as: :ai_lab)

      live("/admin/ai/lab/chat", PhoenixKitAI.Web.LabChat, :index, as: :ai_lab_chat)

      live("/admin/ai/lab/chat/:uuid", PhoenixKitAI.Web.LabChat, :show, as: :ai_lab_chat_show)

      live("/admin/ai/lab/live", PhoenixKitAI.Web.LabLive, :index, as: :ai_lab_live)
      live("/admin/ai/lab/live/:uuid", PhoenixKitAI.Web.LabLive, :show, as: :ai_lab_live_show)
      live("/admin/ai/lab/voice", PhoenixKitAI.Web.LabLive, :index, as: :ai_lab_voice)

      live("/admin/ai/lab/:uuid", PhoenixKitAI.Web.Experiments, :show, as: :ai_lab_run)

      live("/admin/ai/playground", PhoenixKitAI.Web.Experiments, :index, as: :ai_playground)

      live("/admin/ai/playground/:uuid", PhoenixKitAI.Web.Experiments, :show, as: :ai_experiment)

      live("/admin/ai/experiments", PhoenixKitAI.Web.Experiments, :index, as: :ai_experiments)

      live("/admin/ai/experiments/:uuid", PhoenixKitAI.Web.Experiments, :show,
        as: :ai_experiment_old
      )

      live("/admin/ai/usage", PhoenixKitAI.Web.Endpoints, :usage, as: :ai_usage)
      live("/admin/ai/tasks", PhoenixKitAI.Web.Tasks, :index, as: :ai_tasks)
      live("/admin/ai/reviews", PhoenixKitAI.Web.Reviews, :index, as: :ai_reviews)
    end
  end

  @doc """
  Prefix-aware path to the AI admin section (`/admin/ai`).

  Wraps core's generic `PhoenixKit.Utils.Routes.path/1` so the plugin owns its
  own admin URL instead of a module-specific helper living in core's Routes util.
  Used by the AI admin LiveViews to build sort/navigation links.
  """
  @spec ai_path() :: String.t()
  def ai_path, do: Routes.path("/admin/ai")
end
