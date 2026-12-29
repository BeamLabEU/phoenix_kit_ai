defmodule PhoenixKitAI.Web.SweepUITest do
  @moduledoc """
  Admin-page fixes from the whole-module sweep: the endpoint form showing
  what is stored (and what was just unticked), and the Lab letting a person
  who may only read everyone's history change nobody else's items.
  """
  use PhoenixKitAI.LiveCase

  alias PhoenixKit.Test.Fixtures
  alias PhoenixKit.Users.Auth.Scope
  alias PhoenixKit.Users.{Permissions, Roles}
  alias PhoenixKitAI.Experiments

  describe "the endpoint form" do
    alias PhoenixKitAI.Web.EndpointForm

    defp temperature_input(endpoint, params) do
      definition = EndpointForm.parameter_definitions()["temperature"]

      render_component(&EndpointForm.param_input/1,
        key: "temperature",
        definition: definition,
        form: Phoenix.Component.to_form(params, as: :endpoint),
        endpoint: endpoint
      )
    end

    test "a stored empty temperature stays empty instead of showing the default" do
      html = temperature_input(%PhoenixKitAI.Endpoint{temperature: nil}, %{})
      refute html =~ ~s(value="0.7")
      assert html =~ ~s(step="0.01")

      # A new endpoint still starts from the default.
      assert temperature_input(nil, %{}) =~ ~s(value="0.7")
    end

    test "unticking a stored Enable Thinking reads as off" do
      endpoint = %PhoenixKitAI.Endpoint{reasoning_enabled: true}
      form = Phoenix.Component.to_form(%{"reasoning_enabled" => "false"}, as: :endpoint)

      refute EndpointForm.flag_on?(form, endpoint, :reasoning_enabled)
      assert EndpointForm.flag_on?(Phoenix.Component.to_form(%{}), endpoint, :reasoning_enabled)
    end
  end

  describe "the Lab" do
    # A reader of everyone's history, who may not manage AI.
    defp reader_conn do
      # Its permission keys are known only while the module is registered
      # (another test unregisters it when it ends).
      :ok = PhoenixKit.ModuleRegistry.register(PhoenixKitAI)
      user = Fixtures.user_fixture()
      {:ok, role} = Roles.create_role(%{name: "Reader #{System.unique_integer([:positive])}"})
      {:ok, _} = Roles.assign_role(user, role.name)
      :ok = Permissions.set_permissions(role.uuid, ["ai", "ai.view_usage"])
      put_test_scope(build_conn(), Scope.for_user(user))
    end

    defp someone_elses_run do
      Fixtures.user_fixture()
      owner = Fixtures.user_fixture()
      e = fixture_endpoint(%{name: "Rater"})

      {:ok, exp} =
        Experiments.run(
          %{input: %{"message" => "Rate this"}, targets: [%{endpoint_uuid: e.uuid}]},
          user_uuid: owner.uuid,
          sync: true,
          call: fn _exp, _r, _media -> {:ok, %{output: "ok"}} end
        )

      exp
    end

    test "a reader of everyone's history may not star or delete another's run" do
      exp = someone_elses_run()
      {:ok, view, html} = live(reader_conn(), "/en/admin/ai/lab/#{exp.uuid}")
      assert html =~ "Rate this"

      render_click(view, "star", %{"uuid" => exp.uuid})
      render_click(view, "delete", %{"uuid" => exp.uuid})

      assert %{starred: false} = Experiments.get(exp.uuid)
    end
  end
end
