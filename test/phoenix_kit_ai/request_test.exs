defmodule PhoenixKitAI.RequestTest do
  # async: false — see comment in prompt_changeset_test.exs
  use PhoenixKitAI.DataCase, async: false

  alias PhoenixKitAI.GuardEvents
  alias PhoenixKitAI.Request
  alias PhoenixKitAI.Web.{EndpointForm, Lab}

  describe "format_cost/1 in the page's language" do
    # Core's Number.format_money/3 comes with the core release after 3.15.0.
    @describetag :needs_unreleased_core

    test "separators and the sign's place follow the locale" do
      Gettext.with_locale(PhoenixKitWeb.Gettext, "et", fn ->
        assert Request.format_cost(Decimal.new("1234.5")) == "1\u00A0234,50\u00A0$"
        assert Request.format_cost(Decimal.new("0.00003")) == "0,000030\u00A0$"
        assert Request.format_cost(0) == "0,00\u00A0$"
      end)

      Gettext.with_locale(PhoenixKitWeb.Gettext, "en", fn ->
        assert Request.format_cost(Decimal.new("1234.5")) == "$1,234.50"
      end)
    end

    test "every other dollar label follows it too" do
      Gettext.with_locale(PhoenixKitWeb.Gettext, "et", fn ->
        assert Lab.money(Decimal.new("0.50")) == "0,5\u00A0$"
        assert Lab.money(Decimal.new("0")) == "0\u00A0$"
        assert Lab.money(Decimal.new("0.000001")) == "< 0,00001\u00A0$"
        assert GuardEvents.format_amount(:money, Decimal.new("1234.5")) == "1\u00A0234,50\u00A0$"
        assert GuardEvents.format_amount(:money, Decimal.new("0.0000004")) == "0,0000004\u00A0$"
        assert GuardEvents.format_amount(:tokens, 128_000) == "128\u00A0000"
        assert EndpointForm.format_price(0.0000015) == "1,50\u00A0$"
      end)
    end

    test "a form field keeps the plain decimal string" do
      Gettext.with_locale(PhoenixKitWeb.Gettext, "et", fn ->
        assert GuardEvents.format_usd(Decimal.new("1234.5")) == "1234.50"
      end)
    end
  end

  describe "format_cost/1" do
    defp cost(dollars), do: Request.format_cost(Decimal.new(dollars))

    test "returns a dash for nil cost" do
      assert Request.format_cost(nil) == "-"
    end

    test "returns $0.00 for zero" do
      assert cost("0") == "$0.00"
      assert cost("0.0000000000") == "$0.00"
    end

    test "uses 2 decimals for amounts >= $0.01" do
      assert cost("1") == "$1.00"
      assert cost("1.5") == "$1.50"
      assert cost("0.01") == "$0.01"
    end

    test "uses 4 decimals for amounts between $0.0001 and $0.01" do
      assert cost("0.001") == "$0.0010"
      assert cost("0.0017") == "$0.0017"
    end

    test "uses 6 decimals for amounts between $0.000001 and $0.0001" do
      assert cost("0.00003") == "$0.000030"
    end

    test "uses at least 10 decimals below a millionth, more for three significant digits" do
      # a 2-token embedding at $0.00000004
      assert cost("0.00000004") == "$0.0000000400"
      assert cost("0.0000000001") == "$0.000000000100"
      # one cached token at $0.0014 per 1M, and smaller: never shown as $0.0000000000
      assert cost("0.0000000014") == "$0.00000000140"
      assert cost("0.000000000001414") == "$0.00000000000141"
      assert cost("0.000000000000000001") == "$0.000000000000000001"
    end
  end

  describe "changeset/2 validation" do
    test "allows a minimal valid request" do
      {:ok, endpoint} =
        PhoenixKitAI.create_endpoint(%{
          name: "Req test endpoint #{System.unique_integer([:positive])}",
          provider: "openrouter",
          model: "a/b",
          api_key: "sk-test-key"
        })

      attrs = %{
        endpoint_uuid: endpoint.uuid,
        endpoint_name: endpoint.name,
        model: endpoint.model,
        status: "success",
        input_tokens: 5,
        output_tokens: 10,
        total_tokens: 15
      }

      changeset = Request.changeset(%Request{}, attrs)
      assert changeset.valid?
    end

    test "a cost is dollars, not negative, at most 18 decimal places" do
      valid? = fn cost ->
        Request.changeset(%Request{}, %{status: "success", cost: cost}).valid?
      end

      assert valid?.(Decimal.new("0.000000000000000001"))
      assert valid?.(Decimal.new("0.00003"))
      assert valid?.("1.50")
      assert valid?.(nil)
      refute valid?.(Decimal.new("-0.01"))
      # past the column's scale: refused, not silently rounded
      refute valid?.(Decimal.new("0.0000000000000000001"))
      # a bare number is ambiguous: the released API took integer millionths
      refute valid?.(5_000_000)
      refute valid?.(0.00003)
      assert valid?.(0)
      assert valid?.("0")
    end

    test "create_request/1 refuses a cost given as integer millionths" do
      assert {:error, %Ecto.Changeset{errors: errors}} =
               PhoenixKitAI.create_request(%{status: "success", cost: 5_000_000})

      assert Keyword.has_key?(errors, :cost)
    end

    test "rejects unknown status values" do
      changeset =
        Request.changeset(%Request{}, %{
          model: "a/b",
          status: "weird"
        })

      refute changeset.valid?
    end
  end

  describe "create_request/1 (integration)" do
    test "persists a request row" do
      {:ok, endpoint} =
        PhoenixKitAI.create_endpoint(%{
          name: "Persist endpoint #{System.unique_integer([:positive])}",
          provider: "openrouter",
          model: "a/b",
          api_key: "sk-test-key"
        })

      {:ok, request} =
        PhoenixKitAI.create_request(%{
          endpoint_uuid: endpoint.uuid,
          endpoint_name: endpoint.name,
          model: endpoint.model,
          status: "success",
          input_tokens: 1,
          output_tokens: 2,
          total_tokens: 3,
          latency_ms: 50
        })

      assert request.uuid
      assert request.status == "success"
      assert request.total_tokens == 3
    end
  end
end
