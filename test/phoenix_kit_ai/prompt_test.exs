defmodule PhoenixKitAI.PromptTest do
  use ExUnit.Case, async: true

  alias PhoenixKitAI.Prompt

  # ============================================================================
  # extract_variables/1
  # ============================================================================

  describe "extract_variables/1" do
    test "extracts single variable" do
      assert Prompt.extract_variables("Hello {{Name}}!") == ["Name"]
    end

    test "extracts multiple variables" do
      assert Prompt.extract_variables("{{A}} and {{B}}") == ["A", "B"]
    end

    test "deduplicates variables" do
      assert Prompt.extract_variables("{{A}} and {{A}}") == ["A"]
    end

    test "returns empty list for no variables" do
      assert Prompt.extract_variables("No variables here") == []
    end

    test "returns empty list for nil" do
      assert Prompt.extract_variables(nil) == []
    end

    test "handles underscores in variable names" do
      assert Prompt.extract_variables("{{user_name}}") == ["user_name"]
    end

    test "handles numbers in variable names" do
      assert Prompt.extract_variables("{{item1}}") == ["item1"]
    end

    test "ignores invalid variable syntax with spaces" do
      assert Prompt.extract_variables("{{User Name}}") == []
    end
  end

  # ============================================================================
  # render/2
  # ============================================================================

  describe "render/2" do
    test "missing variables stay as strings during rendering and default lookup" do
      name = "Unbound_#{System.unique_integer([:positive])}"
      prompt = %Prompt{content: "{{#{name}}}", variables: [name]}

      assert Prompt.render(prompt, %{}) == {:ok, prompt.content}
      assert Prompt.merge_with_defaults(prompt, %{}, %{name => "value"}) == %{name => "value"}
      assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
    end

    test "defaults respect provided atom keys and false values" do
      prompt = %Prompt{variables: ["Ready", "Title", "Count"]}
      defaults = %{"Ready" => false, "Title" => "fallback", Count: 3}

      assert Prompt.merge_with_defaults(prompt, %{Title: "kept"}, defaults) ==
               %{"Ready" => false, "Count" => 3, Title: "kept"}
    end

    test "replaces variables with string key values" do
      prompt = %Prompt{content: "Hello {{Name}}!"}
      assert Prompt.render(prompt, %{"Name" => "World"}) == {:ok, "Hello World!"}
    end

    test "replaces variables with atom key values" do
      prompt = %Prompt{content: "Hello {{Name}}!"}
      assert Prompt.render(prompt, %{Name: "World"}) == {:ok, "Hello World!"}
    end

    test "leaves unmatched variables as-is" do
      prompt = %Prompt{content: "Hello {{Name}}!"}
      assert Prompt.render(prompt, %{}) == {:ok, "Hello {{Name}}!"}
    end

    test "replaces multiple variables" do
      prompt = %Prompt{content: "{{A}} + {{B}} = result"}
      assert Prompt.render(prompt, %{"A" => "1", "B" => "2"}) == {:ok, "1 + 2 = result"}
    end

    test "handles content without variables" do
      prompt = %Prompt{content: "No variables here"}
      assert Prompt.render(prompt, %{}) == {:ok, "No variables here"}
    end

    test "returns content when variables is not a map" do
      prompt = %Prompt{content: "Hello {{Name}}!"}
      assert Prompt.render(prompt, nil) == {:ok, "Hello {{Name}}!"}
    end
  end

  # ============================================================================
  # render_system_prompt/2
  # ============================================================================

  describe "render_system_prompt/2" do
    test "returns {:ok, nil} when system_prompt is nil" do
      prompt = %Prompt{system_prompt: nil, content: "test"}
      assert Prompt.render_system_prompt(prompt, %{}) == {:ok, nil}
    end

    test "returns {:ok, nil} when system_prompt is empty string" do
      prompt = %Prompt{system_prompt: "", content: "test"}
      assert Prompt.render_system_prompt(prompt, %{}) == {:ok, nil}
    end

    test "renders system prompt with variables" do
      prompt = %Prompt{system_prompt: "You are a {{Role}}", content: "test"}

      assert Prompt.render_system_prompt(prompt, %{"Role" => "translator"}) ==
               {:ok, "You are a translator"}
    end

    test "renders system prompt with atom key variables" do
      prompt = %Prompt{system_prompt: "Speak {{Language}}", content: "test"}

      assert Prompt.render_system_prompt(prompt, %{Language: "French"}) ==
               {:ok, "Speak French"}
    end

    test "leaves unmatched variables in system prompt" do
      prompt = %Prompt{system_prompt: "You are a {{Role}}", content: "test"}
      assert Prompt.render_system_prompt(prompt, %{}) == {:ok, "You are a {{Role}}"}
    end

    test "renders system prompt without variables" do
      prompt = %Prompt{system_prompt: "You are helpful", content: "test"}
      assert Prompt.render_system_prompt(prompt, %{}) == {:ok, "You are helpful"}
    end

    test "renders system prompt when variables is not a map" do
      prompt = %Prompt{system_prompt: "You are a {{Role}}", content: "test"}
      assert Prompt.render_system_prompt(prompt, nil) == {:ok, "You are a {{Role}}"}
    end
  end

  # ============================================================================
  # unbound_placeholders/1
  # ============================================================================

  describe "unbound_placeholders/1" do
    test "returns [] for text with no placeholders" do
      assert Prompt.unbound_placeholders("Hello World!") == []
    end

    test "returns [] for already-rendered text (no {{...}} left)" do
      {:ok, rendered} = Prompt.render_content("Hello {{Name}}!", %{"Name" => "World"})
      assert Prompt.unbound_placeholders(rendered) == []
    end

    test "finds a single leftover placeholder" do
      assert Prompt.unbound_placeholders("Hi {{Name}}") == ["{{Name}}"]
    end

    test "finds multiple distinct leftover placeholders in appearance order" do
      assert Prompt.unbound_placeholders("{{A}} then {{B}} then {{C}}") ==
               ["{{A}}", "{{B}}", "{{C}}"]
    end

    test "deduplicates a placeholder repeated in the text" do
      assert Prompt.unbound_placeholders("{{A}} ... later, {{A}} again") == ["{{A}}"]
    end

    test "reports only what's left after a partial render" do
      # The exact §2 shape: the caller bound `title` but not `seo_title` —
      # `render/2` leaves `seo_title` as a literal placeholder, and this
      # is the function that's supposed to catch it.
      {:ok, rendered} =
        Prompt.render_content(
          "Title: {{title}}. SEO: {{seo_title}}.",
          %{"title" => "Widget"}
        )

      assert Prompt.unbound_placeholders(rendered) == ["{{seo_title}}"]
    end

    test "a fully-bound render leaves nothing to report" do
      {:ok, rendered} =
        Prompt.render_content(
          "Title: {{title}}. SEO: {{seo_title}}.",
          %{"title" => "Widget", "seo_title" => "Widget SEO"}
        )

      assert Prompt.unbound_placeholders(rendered) == []
    end

    test "non-binary input returns [] rather than raising" do
      assert Prompt.unbound_placeholders(nil) == []
    end
  end

  describe "unbound_placeholders/2" do
    test "reports the template slots the variables leave unbound" do
      assert Prompt.unbound_placeholders("Title: {{title}}. SEO: {{seo_title}}.", %{
               "title" => "Widget"
             }) == ["{{seo_title}}"]
    end

    test "ignores {{...}} inside a bound value" do
      assert Prompt.unbound_placeholders("Body: {{body}}", %{"body" => "Use {{sku}} here"}) == []
    end

    test "follows render's lookup: atom keys bind, nil values don't" do
      assert Prompt.unbound_placeholders("{{A}} {{B}}", %{A: "a", B: nil}) == ["{{B}}"]
    end

    test "a nil template or non-map variables don't raise" do
      assert Prompt.unbound_placeholders(nil, %{}) == []
      assert Prompt.unbound_placeholders("{{A}}", nil) == ["{{A}}"]
    end
  end

  # ============================================================================
  # changeset/2 - variable extraction from both fields
  # ============================================================================

  describe "changeset/2 variable extraction" do
    test "extracts variables from content only" do
      changeset = Prompt.changeset(%Prompt{}, %{name: "Test", content: "Hello {{Name}}"})
      assert Ecto.Changeset.get_change(changeset, :variables) == ["Name"]
    end

    test "extracts variables from system_prompt only" do
      changeset =
        Prompt.changeset(%Prompt{}, %{
          name: "Test",
          content: "Hello",
          system_prompt: "You are {{Role}}"
        })

      assert Ecto.Changeset.get_change(changeset, :variables) == ["Role"]
    end

    test "extracts variables from both fields and deduplicates" do
      changeset =
        Prompt.changeset(%Prompt{}, %{
          name: "Test",
          content: "Hello {{Name}}",
          system_prompt: "You are {{Role}} speaking {{Name}}"
        })

      variables = Ecto.Changeset.get_change(changeset, :variables)
      assert "Role" in variables
      assert "Name" in variables
      assert length(variables) == 2
    end

    test "extracts variables preserving order from system_prompt first" do
      changeset =
        Prompt.changeset(%Prompt{}, %{
          name: "Test",
          content: "{{C}} and {{D}}",
          system_prompt: "{{A}} and {{B}}"
        })

      assert Ecto.Changeset.get_change(changeset, :variables) == ["A", "B", "C", "D"]
    end

    test "returns empty list when no variables in either field" do
      changeset =
        Prompt.changeset(%Prompt{}, %{
          name: "Test",
          content: "No vars",
          system_prompt: "Also no vars"
        })

      assert Ecto.Changeset.get_field(changeset, :variables) == []
    end
  end

  # ============================================================================
  # validate_variables/2
  # ============================================================================

  describe "validate_variables/2" do
    test "returns :ok when all variables provided" do
      prompt = %Prompt{variables: ["Name", "Age"]}
      assert Prompt.validate_variables(prompt, %{"Name" => "John", "Age" => "30"}) == :ok
    end

    test "returns error with missing variables" do
      prompt = %Prompt{variables: ["Name", "Age"]}
      assert Prompt.validate_variables(prompt, %{"Name" => "John"}) == {:error, ["Age"]}
    end

    test "returns :ok for empty variables list" do
      prompt = %Prompt{variables: []}
      assert Prompt.validate_variables(prompt, %{}) == :ok
    end

    test "returns :ok for empty variables list when provided is non-map" do
      # Pin the second clause `def validate_variables(%__MODULE__{variables: []}, _)`.
      # The first clause has `when is_map(provided)` guard, so a
      # non-map `provided` falls through to this empty-vars head.
      prompt = %Prompt{variables: []}
      assert Prompt.validate_variables(prompt, "not a map") == :ok
    end

    test "returns {:error, vars} for non-empty variables when provided is non-map" do
      # Pin the third clause `def validate_variables(%__MODULE__{variables: vars}, _)`.
      prompt = %Prompt{variables: ["X", "Y"]}
      assert Prompt.validate_variables(prompt, "not a map") == {:error, ["X", "Y"]}
    end
  end

  # ============================================================================
  # has_variables?/1
  # ============================================================================

  describe "has_variables?/1" do
    test "returns true when variables exist" do
      assert Prompt.has_variables?(%Prompt{variables: ["A"]})
    end

    test "returns false when variables empty" do
      refute Prompt.has_variables?(%Prompt{variables: []})
    end

    test "returns false for non-prompt" do
      refute Prompt.has_variables?(nil)
    end
  end

  # ============================================================================
  # valid_content?/1
  # ============================================================================

  describe "valid_content?/1" do
    test "returns true for valid variable syntax" do
      assert Prompt.valid_content?("Hello {{Name}}!")
    end

    test "returns true for no variables" do
      assert Prompt.valid_content?("Hello world!")
    end

    test "returns false for invalid variable with spaces" do
      refute Prompt.valid_content?("Hello {{User Name}}!")
    end

    test "returns false for nil" do
      refute Prompt.valid_content?(nil)
    end
  end

  # ============================================================================
  # content_preview/1
  # ============================================================================

  describe "content_preview/1" do
    test "returns empty string for nil" do
      assert Prompt.content_preview(nil) == ""
    end

    test "returns short content as-is" do
      assert Prompt.content_preview("Hello") == "Hello"
    end

    test "truncates long content with ellipsis" do
      long = String.duplicate("a", 150)
      preview = Prompt.content_preview(long)
      assert String.ends_with?(preview, "...")
      assert String.length(preview) <= 103
    end
  end

  # ============================================================================
  # generate_slug/1
  # ============================================================================

  describe "generate_slug/1" do
    test "generates slug from name" do
      assert Prompt.generate_slug("My Cool Prompt!") == "my-cool-prompt"
    end

    test "returns empty string for nil" do
      assert Prompt.generate_slug(nil) == ""
    end

    test "returns empty string for empty string" do
      assert Prompt.generate_slug("") == ""
    end
  end

  # ============================================================================
  # format_variables_for_display/1
  # ============================================================================

  describe "format_variables_for_display/1" do
    test "formats variables with curly braces" do
      prompt = %Prompt{variables: ["Name", "Age"]}
      assert Prompt.format_variables_for_display(prompt) == "{{Name}}, {{Age}}"
    end

    test "returns empty string for no variables" do
      prompt = %Prompt{variables: []}
      assert Prompt.format_variables_for_display(prompt) == ""
    end
  end
end
