defmodule PhoenixKitAI.Migrations do
  @moduledoc """
  Module-owned versioned migrations for `phoenix_kit_ai` — the protocol core's
  `mix phoenix_kit.update` discovers through `PhoenixKitAI.migration_module/0`
  (`current_version/0`, `migrated_version_runtime/1`, `up/1`, `down/1`). Same
  shape as `PhoenixKitAgent.Migrations`: two version readers, `up/1`
  re-reading the version before it changes anything, the SQL kept as data
  (`up_statements/2`, `down_statements/2`).

  This chain owns all of the module's tables. `phoenix_kit_ai_endpoints`,
  `phoenix_kit_ai_prompts` and `phoenix_kit_ai_requests` were created by core's
  chain before the module had one; V5 adopts them (below), and from there on a
  change to their shape is a new version here, never a core migration (core
  enforces that since V223; see core's
  `dev_docs/plans/2026-10-25-module-table-ownership.md`).

  ## V5: adoption of the three core-created tables

  `CREATE TABLE IF NOT EXISTS`, guarded constraints and `CREATE INDEX IF NOT
  EXISTS` for the three tables, identical to what a fresh core builds today
  (core's V135 baseline plus V164, V169, V193 and V223, `cost` included). A
  no-op on every existing install. **Emitted ahead of V2's statements**, not
  after V4: V2 puts foreign keys and an index on those tables and V4 converts
  rows in them, so on a database without core's copy they must exist first.
  A target below 5 builds the chain as it was on a database that has core's
  copy of the tables; on one without it (a fresh database under today's
  core, which no longer creates them) V2 first runs the same adoption, inside
  one `DO` block that checks the three tables exist and does nothing when they
  do. So a host's older migration file calling `up(version: 3)` still builds a
  fresh database, and its later `up(version: 5)` finds the tables in place.
  `down/1` never drops them.
  V4's guard (core's V223 `cost` column) is satisfied by this chain's own copy;
  on a database whose core copy predates V223 it still stops, as before.
  The module's core floor (3.x) is past every core version named above.

  ## Tables (V1)

    * `phoenix_kit_ai_model_capabilities` — the snapshot of what the catalogue
      says each model an endpoint uses can do (`PhoenixKitAI.Capabilities`),
      one row per resolved base URL and model; the flags are `yes`, `no` or
      `unknown`.

  ## V2: the task guard's settings and events

    * `phoenix_kit_ai_task_settings` — what an admin set for an AI task (one
      row per task key): its limits, the warn percent, and the guard mode and
      classifier fields later parts of the guard read.
    * `phoenix_kit_ai_task_user_limits` — a user's personal limits in a task
      (one row per task key and user).
    * `phoenix_kit_ai_guard_events` — what the guard noticed (`kind`, checked
      against the known kinds; a new kind is a new version). `dedupe_key` is
      unique where it is set, so a signal sent once per window is an insert
      that either happens or does not.
    * Two more flags on `phoenix_kit_ai_model_capabilities`: `file_input`
      and `image_output` (`yes`, `no` or `unknown`, default `unknown`),
      for what a later version of the capability cache reads.
    * An index on the journal (core's `phoenix_kit_ai_requests`):
      `((metadata->>'task'), inserted_at)`, with no condition on the status,
      for the task limits and the models that worked in a task. Core's
      schema check reports extra columns of its tables, not extra indexes,
      so it is not drift there; the index is dropped with V2.

  ## V3: blocks

    * `phoenix_kit_ai_guard_blocks` — a person blocked from a group of AI
      tasks (`block_group`; a task's own key unless it names a group) until
      the block is lifted. The row keeps where it came from (the task and
      the flag), whether its reason is private, who set it and when, and
      who lifted it, when and why. One active block per group and person:
      a unique index on (`block_group`, `user_uuid`) where `lifted_at` is
      NULL; lifted blocks stay as the history. The guard event kinds of V2
      already include `off_purpose`, `off_purpose_signal`, `anomaly`,
      `blocked` and `unblocked`.

  ## V4: money in dollars

  Core's V223 turned the journal's `cost_cents` (millionths of a dollar) into
  `cost`, dollars. V4 does the same for what this module stores, so every
  amount is dollars (`PhoenixKitAI.Money`). It is data, not shape, and it
  converts by shape, so a re-run converts nothing twice:

    * the spend caps `ai_daily_budget`, `ai_daily_budget_per_endpoint` and
      `ai_daily_budget_per_user` (core's `phoenix_kit_settings`, digits = millionths)
      are copied to `ai_daily_cap`, `ai_daily_cap_per_endpoint` and
      `ai_daily_cap_per_user` as dollar strings (`"5.00"`), only where the new
      key does not exist yet; the old keys are left as they were;
    * a money cell of a task's limits (`phoenix_kit_ai_task_settings.limits`,
      `phoenix_kit_ai_task_user_limits.limits`) that is a JSON number or a
      digits-only string becomes a dollar string;
    * an endpoint's manual price (`phoenix_kit_ai_endpoints.provider_settings
      -> 'pricing'`) whose halves are numbers becomes dollar strings per 1M.

  It needs core's V223 first (the `cost` column) and stops otherwise. Down to 3
  turns the task limits and prices back into integer millionths — losing what is
  finer than a millionth (`"0.0000004"` becomes `0`, and a money limit of 0
  allows nothing) — and deletes the new cap keys, also ones set after V4 (the
  old keys still hold the released values).

  ## V6: audio in

    * One more flag on `phoenix_kit_ai_model_capabilities`: `audio_input`
      (`yes`, `no` or `unknown`, default `unknown`) — whether the model
      takes audio with a chat request (`PhoenixKitAI.Capabilities`, the
      guard's `:audio_input` need). Down to 5 drops the column.

  ## V8: video in, Playground experiments

    * One more flag on `phoenix_kit_ai_model_capabilities`: `video_input`
      (`yes`, `no` or `unknown`), from OpenRouter's `input_modalities`.
    * `phoenix_kit_ai_experiments`: one row per Playground send (kind,
      label, note, starred, the experiment it was rerun from, who ran it,
      the inputs as JSON, attachments as Storage file references, the
      models asked) and `phoenix_kit_ai_experiment_results`: one row per
      model asked (status, answer, parsed JSON, error, the usage row, cost,
      time, tokens). Down to 7 drops both tables and the column.

  ## V7: visitors, one prompt key, content hashes, reviews

    * `phoenix_kit_ai_requests.subject_key` — a nullable external subject
      (`character varying(255)`) next to `user_uuid`, for a caller that is not
      a PhoenixKit user (an anonymous visitor's own id, an API client), so the
      per-user spend caps can count it (`PhoenixKitAI.Budget`, `subject_key:`).
      With it the index `phoenix_kit_ai_requests_subject_spend_idx`,
      `(subject_key, inserted_at) INCLUDE (cost)` over successful rows that
      carry one — the shape of core's user spend index. Down to 6 drops both.
    * One foreign key on `phoenix_kit_ai_requests.prompt_uuid`. Core's V135
      added it twice under two names (`fk_ai_requests_prompt_uuid` and
      `phoenix_kit_ai_requests_prompt_uuid_fkey`), and V5's adoption adds the
      second where only the first existed, so an install could carry both —
      two identical checks on every write of a usage row.
      `phoenix_kit_ai_requests_prompt_uuid_fkey` is the one kept (the name
      the installed base carries, the one V5 builds, and the one Ecto
      derives): with both present the `fk_` one is dropped, with only the
      `fk_` one it is renamed, so the column is never without its key. Both
      names are looked up in the chain's own schema only. Down to 6 leaves
      the survivor alone (re-adding a duplicate restores nothing).
    * `phoenix_kit_ai_content_hashes` — what a source (`namespace` +
      `source_key`, unique together) held when last recorded: its content
      hash, size, `changed_at` / `checked_at` and a small `metadata` map
      (`PhoenixKitAI.ContentHashes`, for "has this page changed since the
      last crawl"). `source_key` ≤ 2 048 characters (CHECK). Down to 6
      drops it.
    * `phoenix_kit_ai_reviews` — AI results waiting for a person's word
      (`PhoenixKitAI.Reviews`): `kind`, the subject (`subject_type`,
      `subject_id`, no foreign key), the `payload`, `status` (`pending`,
      `confirmed`, `rejected` — CHECK), who decided and when, a note
      (≤ 1 000). `request_uuid` references the journal `ON DELETE SET NULL`
      with an index leading with it (journal retention requires both),
      `decided_by_uuid` the users `ON DELETE SET NULL`. Down to 6 drops it.

  ## Version marker

  `COMMENT ON TABLE phoenix_kit_ai_model_capabilities IS 'ai_schema:<N>'`.
  No table, or one without an `ai_schema:` comment, reads as version 0.

  ## Idempotency and rollback

  Every statement guards itself (`IF NOT EXISTS` / `IF EXISTS`), so the chain
  can be re-run. `down/1` to version 0 drops the snapshot table; it is
  rebuilt from the providers' catalogues on the next refresh.
  """

  use Ecto.Migration

  alias PhoenixKit.Migrations.Postgres.Helpers

  @current_version 8
  @default_prefix "public"
  @marker_prefix "ai_schema:"
  @version_table "phoenix_kit_ai_model_capabilities"

  @kinds ~w(model_unfit limit_warning limit_reached limit_forgiven off_purpose off_purpose_signal anomaly blocked unblocked)
  @guard_modes ~w(off self_flag classifier self_flag+classifier)
  @v2_flags ~w(file_input image_output)

  @doc "The version this code expects the schema to be at."
  @spec current_version() :: pos_integer()
  def current_version, do: @current_version

  @doc "The table carrying the `ai_schema:<N>` marker."
  @spec version_table() :: String.t()
  def version_table, do: @version_table

  @doc """
  Applies the chain up to `opts[:version]` (default `current_version/0`).
  Migration context only. Re-reads the installed version first: a database
  already at (or past) the target is left alone.
  """
  @spec up(keyword() | map()) :: :ok
  def up(opts \\ []) do
    opts = with_defaults(opts, @current_version)

    if migrated_version(opts) < opts.version do
      Helpers.ensure_extension!("pgcrypto")
      Helpers.ensure_uuid_v7_function(opts.prefix)

      opts.prefix
      |> up_statements(opts.version)
      |> Enum.each(&execute/1)
    end

    :ok
  end

  @doc """
  Rolls back to `opts[:version]` (default `0`). Migration context only. To 0 it
  drops every table of this chain — see the moduledoc.
  """
  @spec down(keyword() | map()) :: :ok
  def down(opts \\ []) do
    opts = with_defaults(opts, 0)

    if migrated_version(opts) > opts.version do
      opts.prefix
      |> down_statements(opts.version)
      |> Enum.each(&execute/1)
    end

    :ok
  end

  @doc """
  The installed version, read inside a migration through `Ecto.Migration`'s
  `repo()`. No rescue: a version that cannot be read aborts the migration.
  """
  @spec migrated_version(keyword() | map()) :: non_neg_integer()
  def migrated_version(opts \\ []) do
    opts = with_defaults(opts, @current_version)
    read_version(repo(), opts.prefix)
  end

  @doc """
  The installed version, read outside a migration (what `mix phoenix_kit.update`
  calls) through PhoenixKit's configured repo. An invalid prefix raises; a
  database that cannot be reached reads as `0`, which only costs a redundant
  migration file because `up/1` re-reads the version before it changes
  anything.
  """
  @spec migrated_version_runtime(keyword() | map()) :: non_neg_integer()
  def migrated_version_runtime(opts \\ []) do
    opts = with_defaults(opts, @current_version)
    read_version(PhoenixKit.RepoHelper.repo(), opts.prefix)
  rescue
    e in ArgumentError -> reraise e, __STACKTRACE__
    _ -> 0
  end

  @doc """
  The SQL `up/1` runs, as data. `target` is how far to go (default
  `current_version/0`); `0` is nothing.
  """
  @spec up_statements(String.t(), non_neg_integer()) :: [String.t()]
  def up_statements(prefix \\ @default_prefix, target \\ @current_version)

  def up_statements(prefix, target) when is_integer(target) and target >= 0 do
    validate_target!(target)
    prefix = valid_prefix!(prefix)

    if target == 0 do
      []
    else
      Enum.flat_map(1..target, &version_up(&1, prefix, target)) ++
        [marker_statement(prefix, target)]
    end
  end

  @doc """
  The SQL `down/1` runs, as data: each later version undone, newest first,
  then the marker re-stamped (to `0` there is no table left to stamp).
  """
  @spec down_statements(String.t(), non_neg_integer()) :: [String.t()]
  def down_statements(prefix \\ @default_prefix, target \\ 0)

  def down_statements(prefix, target) when is_integer(target) and target >= 0 do
    validate_target!(target)
    prefix = valid_prefix!(prefix)

    later = Enum.flat_map(@current_version..(target + 1)//-1, &version_down(&1, prefix))
    if target == 0, do: later, else: later ++ [marker_statement(prefix, target)]
  end

  defp version_up(1, prefix, _target), do: v1_statements(prefix)

  # V5's adoption goes here, before the first statement that touches core's
  # tables, when the target includes V5; a target below 5 builds what it did
  # before.
  defp version_up(2, prefix, target) when target >= 5,
    do: v5_adoption_statements(prefix) ++ v2_statements(prefix)

  # Below 5 the adoption runs only on a database that lacks core's copy of
  # the tables (today's core no longer creates them): a host's old
  # `up(version: 3)` migration must still build a fresh database, while an
  # existing install below 5 gets exactly the chain it always did.
  defp version_up(2, prefix, _target),
    do: [v5_adoption_if_missing(prefix) | v2_statements(prefix)]

  defp version_up(3, prefix, _target), do: v3_statements(prefix)
  defp version_up(4, prefix, _target), do: v4_statements(prefix)
  defp version_up(5, _prefix, _target), do: []
  defp version_up(6, prefix, _target), do: v6_statements(prefix)
  defp version_up(7, prefix, _target), do: v7_statements(prefix)
  defp version_up(8, prefix, _target), do: v8_statements(prefix)

  defp version_down(1, prefix),
    do: [
      "DROP TABLE IF EXISTS #{Helpers.qualify_table("phoenix_kit_ai_model_capabilities", prefix)}"
    ]

  defp version_down(2, prefix), do: v2_down_statements(prefix)

  defp version_down(3, prefix),
    do: ["DROP TABLE IF EXISTS #{Helpers.qualify_table("phoenix_kit_ai_guard_blocks", prefix)}"]

  defp version_down(4, prefix), do: v4_down_statements(prefix)

  # V5 adopted core's tables; undoing it drops nothing (the rows are people's
  # endpoints, prompts and usage history).
  defp version_down(5, _prefix), do: []

  defp version_down(6, prefix),
    do: [
      "ALTER TABLE #{Helpers.qualify_table(@version_table, prefix)} DROP COLUMN IF EXISTS audio_input"
    ]

  defp version_down(7, prefix), do: v7_down_statements(prefix)
  defp version_down(8, prefix), do: v8_down_statements(prefix)

  # ── V8: video in, Playground experiments ─────────────────────────────
  defp v8_statements(prefix) do
    uuid7 = Helpers.uuid_v7_call(prefix)
    experiments = Helpers.qualify_table("phoenix_kit_ai_experiments", prefix)
    results = Helpers.qualify_table("phoenix_kit_ai_experiment_results", prefix)
    endpoints = Helpers.qualify_table("phoenix_kit_ai_endpoints", prefix)
    requests = Helpers.qualify_table("phoenix_kit_ai_requests", prefix)
    users = Helpers.qualify_table("phoenix_kit_users", prefix)

    [
      flag_column(Helpers.qualify_table(@version_table, prefix), "video_input"),
      """
      CREATE TABLE IF NOT EXISTS #{experiments} (
        uuid uuid DEFAULT #{uuid7} NOT NULL,
        kind character varying(32) DEFAULT 'compose' NOT NULL,
        label character varying(200),
        note text,
        starred boolean DEFAULT false NOT NULL,
        parent_uuid uuid,
        user_uuid uuid,
        input jsonb DEFAULT '{}'::jsonb NOT NULL,
        attachments jsonb DEFAULT '[]'::jsonb NOT NULL,
        targets jsonb DEFAULT '[]'::jsonb NOT NULL,
        status character varying(16) DEFAULT 'running' NOT NULL,
        total_cost numeric,
        inserted_at timestamp without time zone NOT NULL,
        updated_at timestamp without time zone NOT NULL,
        CONSTRAINT phoenix_kit_ai_experiments_pkey PRIMARY KEY (uuid),
        CONSTRAINT phoenix_kit_ai_experiments_parent_uuid_fkey
          FOREIGN KEY (parent_uuid) REFERENCES #{experiments}(uuid) ON DELETE SET NULL,
        CONSTRAINT phoenix_kit_ai_experiments_user_uuid_fkey
          FOREIGN KEY (user_uuid) REFERENCES #{users}(uuid) ON DELETE SET NULL,
        CONSTRAINT phoenix_kit_ai_experiments_values_check CHECK (
          status IN ('running', 'done') AND
          (label IS NULL OR char_length(label) <= 200) AND
          (note IS NULL OR char_length(note) <= 5000)
        )
      )
      """,
      "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_experiments_inserted_at_index ON #{experiments} (inserted_at DESC)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_experiments_user_uuid_index ON #{experiments} (user_uuid, inserted_at DESC)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_experiments_parent_uuid_index ON #{experiments} (parent_uuid) WHERE parent_uuid IS NOT NULL",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_experiments_starred_index ON #{experiments} (inserted_at DESC) WHERE starred",
      """
      CREATE TABLE IF NOT EXISTS #{results} (
        uuid uuid DEFAULT #{uuid7} NOT NULL,
        experiment_uuid uuid NOT NULL,
        position integer DEFAULT 0 NOT NULL,
        endpoint_uuid uuid,
        endpoint_name character varying(255),
        model character varying(255),
        status character varying(16) DEFAULT 'pending' NOT NULL,
        output text,
        output_json jsonb,
        error jsonb,
        request_uuid uuid,
        cost numeric,
        latency_ms integer,
        input_tokens integer,
        output_tokens integer,
        inserted_at timestamp without time zone NOT NULL,
        updated_at timestamp without time zone NOT NULL,
        CONSTRAINT phoenix_kit_ai_experiment_results_pkey PRIMARY KEY (uuid),
        CONSTRAINT phoenix_kit_ai_experiment_results_experiment_uuid_fkey
          FOREIGN KEY (experiment_uuid) REFERENCES #{experiments}(uuid) ON DELETE CASCADE,
        CONSTRAINT phoenix_kit_ai_experiment_results_endpoint_uuid_fkey
          FOREIGN KEY (endpoint_uuid) REFERENCES #{endpoints}(uuid) ON DELETE SET NULL,
        CONSTRAINT phoenix_kit_ai_experiment_results_request_uuid_fkey
          FOREIGN KEY (request_uuid) REFERENCES #{requests}(uuid) ON DELETE SET NULL,
        CONSTRAINT phoenix_kit_ai_experiment_results_status_check CHECK (
          status IN ('pending', 'running', 'ok', 'error', 'skipped')
        )
      )
      """,
      "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_experiment_results_experiment_index ON #{results} (experiment_uuid, position)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_experiment_results_request_uuid_index ON #{results} (request_uuid) WHERE request_uuid IS NOT NULL",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_experiment_results_model_index ON #{results} (model)"
    ]
  end

  defp v8_down_statements(prefix) do
    [
      "DROP TABLE IF EXISTS #{Helpers.qualify_table("phoenix_kit_ai_experiment_results", prefix)}",
      "DROP TABLE IF EXISTS #{Helpers.qualify_table("phoenix_kit_ai_experiments", prefix)}",
      "ALTER TABLE #{Helpers.qualify_table(@version_table, prefix)} DROP COLUMN IF EXISTS video_input"
    ]
  end

  # ── V7: visitors, one prompt key, content hashes, reviews ─────────────

  defp v7_statements(prefix) do
    requests = Helpers.qualify_table("phoenix_kit_ai_requests", prefix)

    [
      "ALTER TABLE #{requests} ADD COLUMN IF NOT EXISTS subject_key character varying(255)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_requests_subject_spend_idx ON #{requests} " <>
        "USING btree (subject_key, inserted_at) INCLUDE (cost) " <>
        "WHERE (((status)::text = 'success'::text) AND (subject_key IS NOT NULL))",
      prompt_fk_dedupe(prefix)
    ] ++ content_hash_statements(prefix) ++ review_statements(prefix)
  end

  defp review_statements(prefix) do
    uuid7 = Helpers.uuid_v7_call(prefix)
    reviews = Helpers.qualify_table("phoenix_kit_ai_reviews", prefix)
    requests = Helpers.qualify_table("phoenix_kit_ai_requests", prefix)
    users = Helpers.qualify_table("phoenix_kit_users", prefix)

    [
      """
      CREATE TABLE IF NOT EXISTS #{reviews} (
        uuid uuid DEFAULT #{uuid7} NOT NULL,
        kind character varying(100) NOT NULL,
        subject_type character varying(100),
        subject_id character varying(255),
        request_uuid uuid,
        payload jsonb DEFAULT '{}'::jsonb NOT NULL,
        status character varying(16) DEFAULT 'pending' NOT NULL,
        decided_by_uuid uuid,
        decided_at timestamp without time zone,
        decision_note text,
        metadata jsonb DEFAULT '{}'::jsonb NOT NULL,
        inserted_at timestamp without time zone NOT NULL,
        updated_at timestamp without time zone NOT NULL,
        CONSTRAINT phoenix_kit_ai_reviews_pkey PRIMARY KEY (uuid),
        CONSTRAINT phoenix_kit_ai_reviews_request_uuid_fkey
          FOREIGN KEY (request_uuid) REFERENCES #{requests}(uuid) ON DELETE SET NULL,
        CONSTRAINT phoenix_kit_ai_reviews_decided_by_uuid_fkey
          FOREIGN KEY (decided_by_uuid) REFERENCES #{users}(uuid) ON DELETE SET NULL,
        CONSTRAINT phoenix_kit_ai_reviews_values_check CHECK (
          status IN ('pending', 'confirmed', 'rejected') AND
          (decision_note IS NULL OR char_length(decision_note) <= 1000)
        )
      )
      """,
      "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_reviews_status_inserted_at_index ON #{reviews} (status, inserted_at)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_reviews_kind_status_index ON #{reviews} (kind, status)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_reviews_subject_index ON #{reviews} (subject_type, subject_id)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_reviews_request_uuid_index ON #{reviews} (request_uuid) WHERE request_uuid IS NOT NULL",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_reviews_decided_by_uuid_index ON #{reviews} (decided_by_uuid) WHERE decided_by_uuid IS NOT NULL"
    ]
  end

  defp content_hash_statements(prefix) do
    uuid7 = Helpers.uuid_v7_call(prefix)
    hashes = Helpers.qualify_table("phoenix_kit_ai_content_hashes", prefix)

    [
      """
      CREATE TABLE IF NOT EXISTS #{hashes} (
        uuid uuid DEFAULT #{uuid7} NOT NULL,
        namespace character varying(255) NOT NULL,
        source_key text NOT NULL,
        content_hash character varying(100) NOT NULL,
        content_bytes integer,
        metadata jsonb DEFAULT '{}'::jsonb NOT NULL,
        changed_at timestamp without time zone NOT NULL,
        checked_at timestamp without time zone NOT NULL,
        inserted_at timestamp without time zone NOT NULL,
        updated_at timestamp without time zone NOT NULL,
        CONSTRAINT phoenix_kit_ai_content_hashes_pkey PRIMARY KEY (uuid),
        CONSTRAINT phoenix_kit_ai_content_hashes_source_key_check
          CHECK (char_length(source_key) <= 2048)
      )
      """,
      "CREATE UNIQUE INDEX IF NOT EXISTS phoenix_kit_ai_content_hashes_namespace_source_key_index ON #{hashes} (namespace, source_key)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_content_hashes_namespace_checked_at_index ON #{hashes} (namespace, checked_at)"
    ]
  end

  @prompt_fk "phoenix_kit_ai_requests_prompt_uuid_fkey"
  @prompt_fk_duplicate "fk_ai_requests_prompt_uuid"

  @doc "The name of the one foreign key on `phoenix_kit_ai_requests.prompt_uuid` (V7 on)."
  @spec prompt_fk() :: String.t()
  def prompt_fk, do: @prompt_fk

  # Both names checked in this schema only, so a sibling schema's constraints
  # never decide what happens here.
  defp prompt_fk_dedupe(prefix) do
    requests = Helpers.qualify_table("phoenix_kit_ai_requests", prefix)

    exists = fn name ->
      "EXISTS (SELECT 1 FROM pg_constraint c " <>
        "JOIN pg_class t ON t.oid = c.conrelid " <>
        "JOIN pg_namespace n ON n.oid = t.relnamespace " <>
        "WHERE c.conname = '#{name}' AND t.relname = 'phoenix_kit_ai_requests' " <>
        "AND n.nspname = '#{prefix}')"
    end

    """
    DO $$
    BEGIN
      IF #{exists.(@prompt_fk_duplicate)} THEN
        IF #{exists.(@prompt_fk)} THEN
          ALTER TABLE #{requests} DROP CONSTRAINT #{@prompt_fk_duplicate};
        ELSE
          ALTER TABLE #{requests} RENAME CONSTRAINT #{@prompt_fk_duplicate} TO #{@prompt_fk};
        END IF;
      END IF;
    END
    $$
    """
  end

  defp v7_down_statements(prefix) do
    requests = Helpers.qualify_table("phoenix_kit_ai_requests", prefix)
    index = Helpers.qualify_table("phoenix_kit_ai_requests_subject_spend_idx", prefix)

    [
      "DROP TABLE IF EXISTS #{Helpers.qualify_table("phoenix_kit_ai_reviews", prefix)}",
      "DROP TABLE IF EXISTS #{Helpers.qualify_table("phoenix_kit_ai_content_hashes", prefix)}",
      "DROP INDEX IF EXISTS #{index}",
      "ALTER TABLE #{requests} DROP COLUMN IF EXISTS subject_key"
    ]
  end

  # ── V6: audio in ──────────────────────────────────────────────────────

  defp v6_statements(prefix),
    do: [flag_column(Helpers.qualify_table(@version_table, prefix), "audio_input")]

  # ── V5: adoption of core's tables ─────────────────────────────────────
  #
  # The three tables core's chain created for this module, re-stated as a fresh
  # core builds them today (core's V135 baseline plus V164, V169, V193, V223),
  # with core's object names. On every existing install each statement finds
  # its target and does nothing.
  #
  # Emitted AHEAD of V2 (see `version_up/3`), not as the last version: V2's
  # foreign keys and its index on the journal, and V4's conversions, touch
  # these tables, and on a database without core's copy only this step creates
  # them. The number is still the next one, so hosts at V4 run it once.

  defp v5_adoption_statements(prefix) do
    p = "#{prefix}."
    uuid7 = Helpers.uuid_v7_call(prefix)

    adoption_tables(p, uuid7) ++ adoption_constraints(p, prefix) ++ adoption_indexes(p)
  end

  # V5's adoption as one statement that does nothing unless one of the three
  # tables is missing — for a target below 5 (see `version_up/3`). Each
  # adoption statement is run as it is (all of them guard themselves), so
  # where it does run it builds exactly what a target of 5 builds.
  defp v5_adoption_if_missing(prefix) do
    missing =
      Enum.map_join(
        ~w(phoenix_kit_ai_endpoints phoenix_kit_ai_prompts phoenix_kit_ai_requests),
        "\n     OR ",
        &"to_regclass('#{prefix}.#{&1}') IS NULL"
      )

    executes =
      prefix
      |> v5_adoption_statements()
      |> Enum.map_join("\n", &"    EXECUTE $ai_adopt_stmt$#{String.trim(&1)}$ai_adopt_stmt$;")

    """
    DO $ai_adopt$
    BEGIN
      IF #{missing} THEN
    #{executes}
      END IF;
    END
    $ai_adopt$
    """
  end

  defp adoption_tables(p, uuid7) do
    [
      """
      CREATE TABLE IF NOT EXISTS #{p}phoenix_kit_ai_endpoints (
        "name" character varying(100) NOT NULL,
        "description" character varying(500),
        "provider" character varying(50) DEFAULT 'openrouter'::character varying NOT NULL,
        "api_key" text NOT NULL,
        "base_url" character varying(255),
        "provider_settings" jsonb DEFAULT '{}'::jsonb,
        "model" character varying(150) NOT NULL,
        "temperature" double precision DEFAULT 0.7,
        "max_tokens" integer,
        "top_p" double precision,
        "top_k" integer,
        "frequency_penalty" double precision,
        "presence_penalty" double precision,
        "repetition_penalty" double precision,
        "stop" character varying(255)[],
        "seed" integer,
        "image_size" character varying(20),
        "image_quality" character varying(20),
        "dimensions" integer,
        "enabled" boolean DEFAULT true NOT NULL,
        "sort_order" integer DEFAULT 0 NOT NULL,
        "last_validated_at" timestamp with time zone,
        "inserted_at" timestamp with time zone NOT NULL,
        "updated_at" timestamp with time zone NOT NULL,
        "uuid" uuid DEFAULT #{uuid7} NOT NULL,
        "reasoning_enabled" boolean,
        "reasoning_effort" character varying(20),
        "reasoning_max_tokens" integer,
        "reasoning_exclude" boolean,
        "integration_uuid" uuid
      )
      """,
      """
      CREATE TABLE IF NOT EXISTS #{p}phoenix_kit_ai_prompts (
        "name" character varying(255) NOT NULL,
        "slug" character varying(255) NOT NULL,
        "description" text,
        "content" text NOT NULL,
        "variables" character varying(255)[] DEFAULT ARRAY[]::character varying[] NOT NULL,
        "enabled" boolean DEFAULT true NOT NULL,
        "sort_order" integer DEFAULT 0 NOT NULL,
        "usage_count" integer DEFAULT 0 NOT NULL,
        "last_used_at" timestamp with time zone,
        "metadata" jsonb DEFAULT '{}'::jsonb NOT NULL,
        "inserted_at" timestamp with time zone NOT NULL,
        "updated_at" timestamp with time zone NOT NULL,
        "uuid" uuid DEFAULT #{uuid7} NOT NULL,
        "system_prompt" text
      )
      """,
      """
      CREATE TABLE IF NOT EXISTS #{p}phoenix_kit_ai_requests (
        "slot_index" integer,
        "model" character varying(150),
        "request_type" character varying(50) DEFAULT 'text_completion'::character varying NOT NULL,
        "input_tokens" integer DEFAULT 0 NOT NULL,
        "output_tokens" integer DEFAULT 0 NOT NULL,
        "total_tokens" integer DEFAULT 0 NOT NULL,
        "cost" numeric(28,18),
        "latency_ms" integer,
        "status" character varying(20) DEFAULT 'success'::character varying NOT NULL,
        "error_message" text,
        "metadata" jsonb DEFAULT '{}'::jsonb,
        "inserted_at" timestamp with time zone NOT NULL,
        "updated_at" timestamp with time zone NOT NULL,
        "endpoint_name" character varying(100),
        "uuid" uuid DEFAULT #{uuid7} NOT NULL,
        "prompt_name" character varying(255),
        "user_uuid" uuid,
        "endpoint_uuid" uuid,
        "prompt_uuid" uuid
      )
      """
    ]
  end

  defp adoption_constraints(p, prefix) do
    [
      guarded_constraint(
        prefix,
        "phoenix_kit_ai_endpoints",
        "phoenix_kit_ai_endpoints_pkey",
        "ALTER TABLE #{p}phoenix_kit_ai_endpoints ADD CONSTRAINT phoenix_kit_ai_endpoints_pkey PRIMARY KEY (uuid)"
      ),
      guarded_constraint(
        prefix,
        "phoenix_kit_ai_prompts",
        "phoenix_kit_ai_prompts_pkey",
        "ALTER TABLE #{p}phoenix_kit_ai_prompts ADD CONSTRAINT phoenix_kit_ai_prompts_pkey PRIMARY KEY (uuid)"
      ),
      guarded_constraint(
        prefix,
        "phoenix_kit_ai_requests",
        "phoenix_kit_ai_requests_pkey",
        "ALTER TABLE #{p}phoenix_kit_ai_requests ADD CONSTRAINT phoenix_kit_ai_requests_pkey PRIMARY KEY (uuid)"
      ),
      guarded_constraint(
        prefix,
        "phoenix_kit_ai_requests",
        "fk_ai_requests_endpoint_uuid",
        "ALTER TABLE #{p}phoenix_kit_ai_requests ADD CONSTRAINT fk_ai_requests_endpoint_uuid FOREIGN KEY (endpoint_uuid) REFERENCES #{p}phoenix_kit_ai_endpoints(uuid) ON DELETE SET NULL"
      ),
      guarded_constraint(
        prefix,
        "phoenix_kit_ai_requests",
        "fk_ai_requests_user_uuid",
        "ALTER TABLE #{p}phoenix_kit_ai_requests ADD CONSTRAINT fk_ai_requests_user_uuid FOREIGN KEY (user_uuid) REFERENCES #{p}phoenix_kit_users(uuid) ON DELETE SET NULL"
      ),
      guarded_constraint(
        prefix,
        "phoenix_kit_ai_requests",
        "phoenix_kit_ai_requests_prompt_uuid_fkey",
        "ALTER TABLE #{p}phoenix_kit_ai_requests ADD CONSTRAINT phoenix_kit_ai_requests_prompt_uuid_fkey FOREIGN KEY (prompt_uuid) REFERENCES #{p}phoenix_kit_ai_prompts(uuid) ON DELETE SET NULL"
      )
    ]
  end

  defp adoption_indexes(p) do
    [
      "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_endpoints_enabled_idx ON #{p}phoenix_kit_ai_endpoints USING btree (enabled)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_endpoints_integration_uuid_index ON #{p}phoenix_kit_ai_endpoints USING btree (integration_uuid)",
      "CREATE UNIQUE INDEX IF NOT EXISTS phoenix_kit_ai_endpoints_name_index ON #{p}phoenix_kit_ai_endpoints USING btree (lower((name)::text))",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_endpoints_sort_order_idx ON #{p}phoenix_kit_ai_endpoints USING btree (sort_order)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_prompts_enabled_idx ON #{p}phoenix_kit_ai_prompts USING btree (enabled)",
      "CREATE UNIQUE INDEX IF NOT EXISTS phoenix_kit_ai_prompts_name_uidx ON #{p}phoenix_kit_ai_prompts USING btree (name)",
      "CREATE UNIQUE INDEX IF NOT EXISTS phoenix_kit_ai_prompts_slug_uidx ON #{p}phoenix_kit_ai_prompts USING btree (slug)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_prompts_sort_order_idx ON #{p}phoenix_kit_ai_prompts USING btree (sort_order)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_prompts_usage_count_idx ON #{p}phoenix_kit_ai_prompts USING btree (usage_count)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_requests_endpoint_spend_idx ON #{p}phoenix_kit_ai_requests USING btree (endpoint_uuid, inserted_at) INCLUDE (cost) WHERE ((status)::text = 'success'::text)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_requests_endpoint_uuid_idx ON #{p}phoenix_kit_ai_requests USING btree (endpoint_uuid)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_requests_inserted_at_idx ON #{p}phoenix_kit_ai_requests USING btree (inserted_at)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_requests_model_idx ON #{p}phoenix_kit_ai_requests USING btree (model)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_requests_prompt_uuid_idx ON #{p}phoenix_kit_ai_requests USING btree (prompt_uuid)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_requests_status_idx ON #{p}phoenix_kit_ai_requests USING btree (status)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_requests_user_spend_idx ON #{p}phoenix_kit_ai_requests USING btree (user_uuid, inserted_at) INCLUDE (cost) WHERE ((status)::text = 'success'::text)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_requests_user_uuid_idx ON #{p}phoenix_kit_ai_requests USING btree (user_uuid)"
    ]
  end

  defp guarded_constraint(prefix, table, constraint_name, add_sql) do
    """
    DO $$
    BEGIN
      IF NOT EXISTS (
        SELECT 1
        FROM pg_constraint c
        JOIN pg_class t ON t.oid = c.conrelid
        JOIN pg_namespace n ON n.oid = t.relnamespace
        WHERE c.conname = '#{constraint_name}'
          AND t.relname = '#{table}'
          AND n.nspname = '#{prefix}'
      ) THEN
        #{add_sql};
      END IF;
    END
    $$
    """
  end

  # ── V1 ────────────────────────────────────────────────────────────────

  defp v1_statements(prefix) do
    uuid7 = Helpers.uuid_v7_call(prefix)
    caps = Helpers.qualify_table("phoenix_kit_ai_model_capabilities", prefix)

    [
      """
      CREATE TABLE IF NOT EXISTS #{caps} (
        uuid uuid DEFAULT #{uuid7} NOT NULL,
        base_url text NOT NULL,
        model text NOT NULL,
        vision character varying(8) DEFAULT 'unknown' NOT NULL,
        tools character varying(8) DEFAULT 'unknown' NOT NULL,
        json_schema character varying(8) DEFAULT 'unknown' NOT NULL,
        json character varying(8) DEFAULT 'unknown' NOT NULL,
        context_length integer,
        lifecycle character varying(16),
        fetched_at timestamp without time zone NOT NULL,
        inserted_at timestamp without time zone DEFAULT now() NOT NULL,
        updated_at timestamp without time zone DEFAULT now() NOT NULL,
        CONSTRAINT phoenix_kit_ai_model_capabilities_pkey PRIMARY KEY (uuid),
        CONSTRAINT phoenix_kit_ai_model_capabilities_flags_check CHECK (
          vision IN ('yes', 'no', 'unknown') AND
          tools IN ('yes', 'no', 'unknown') AND
          json_schema IN ('yes', 'no', 'unknown') AND
          json IN ('yes', 'no', 'unknown')
        )
      )
      """,
      "CREATE UNIQUE INDEX IF NOT EXISTS phoenix_kit_ai_model_capabilities_base_url_model_index ON #{caps} (base_url, model)"
    ]
  end

  # ── V2 ────────────────────────────────────────────────────────────────

  defp v2_statements(prefix) do
    uuid7 = Helpers.uuid_v7_call(prefix)
    users = Helpers.qualify_table("phoenix_kit_users", prefix)
    endpoints = Helpers.qualify_table("phoenix_kit_ai_endpoints", prefix)
    requests = Helpers.qualify_table("phoenix_kit_ai_requests", prefix)
    settings = Helpers.qualify_table("phoenix_kit_ai_task_settings", prefix)
    user_limits = Helpers.qualify_table("phoenix_kit_ai_task_user_limits", prefix)
    events = Helpers.qualify_table("phoenix_kit_ai_guard_events", prefix)
    caps = Helpers.qualify_table("phoenix_kit_ai_model_capabilities", prefix)

    Enum.map(@v2_flags, &flag_column(caps, &1)) ++
      [
        """
        CREATE TABLE IF NOT EXISTS #{settings} (
          uuid uuid DEFAULT #{uuid7} NOT NULL,
          task_key character varying(255) NOT NULL,
          purpose_override text,
          guard_mode character varying(32),
          classifier_endpoint_uuid uuid,
          classifier_sample_percent integer,
          auto_block_threshold integer,
          limits jsonb DEFAULT '{}'::jsonb NOT NULL,
          warn_percent integer,
          updated_by_uuid uuid,
          inserted_at timestamp without time zone DEFAULT now() NOT NULL,
          updated_at timestamp without time zone DEFAULT now() NOT NULL,
          CONSTRAINT phoenix_kit_ai_task_settings_pkey PRIMARY KEY (uuid),
          CONSTRAINT phoenix_kit_ai_task_settings_classifier_endpoint_uuid_fkey
            FOREIGN KEY (classifier_endpoint_uuid) REFERENCES #{endpoints}(uuid) ON DELETE SET NULL,
          CONSTRAINT phoenix_kit_ai_task_settings_updated_by_uuid_fkey
            FOREIGN KEY (updated_by_uuid) REFERENCES #{users}(uuid) ON DELETE SET NULL,
          CONSTRAINT phoenix_kit_ai_task_settings_values_check CHECK (
            (guard_mode IS NULL OR guard_mode IN (#{sql_list(@guard_modes)})) AND
            (warn_percent IS NULL OR warn_percent BETWEEN 1 AND 100) AND
            (classifier_sample_percent IS NULL OR classifier_sample_percent BETWEEN 0 AND 100) AND
            (auto_block_threshold IS NULL OR auto_block_threshold > 0)
          )
        )
        """,
        "CREATE UNIQUE INDEX IF NOT EXISTS phoenix_kit_ai_task_settings_task_key_index ON #{settings} (task_key)",
        "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_task_settings_classifier_endpoint_uuid_index ON #{settings} (classifier_endpoint_uuid) WHERE classifier_endpoint_uuid IS NOT NULL",
        "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_task_settings_updated_by_uuid_index ON #{settings} (updated_by_uuid) WHERE updated_by_uuid IS NOT NULL",
        """
        CREATE TABLE IF NOT EXISTS #{user_limits} (
          uuid uuid DEFAULT #{uuid7} NOT NULL,
          task_key character varying(255) NOT NULL,
          user_uuid uuid NOT NULL,
          limits jsonb DEFAULT '{}'::jsonb NOT NULL,
          inserted_at timestamp without time zone DEFAULT now() NOT NULL,
          updated_at timestamp without time zone DEFAULT now() NOT NULL,
          CONSTRAINT phoenix_kit_ai_task_user_limits_pkey PRIMARY KEY (uuid),
          CONSTRAINT phoenix_kit_ai_task_user_limits_user_uuid_fkey
            FOREIGN KEY (user_uuid) REFERENCES #{users}(uuid) ON DELETE CASCADE
        )
        """,
        "CREATE UNIQUE INDEX IF NOT EXISTS phoenix_kit_ai_task_user_limits_task_key_user_uuid_index ON #{user_limits} (task_key, user_uuid)",
        "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_task_user_limits_user_uuid_index ON #{user_limits} (user_uuid)",
        """
        CREATE TABLE IF NOT EXISTS #{events} (
          uuid uuid DEFAULT #{uuid7} NOT NULL,
          kind character varying(32) NOT NULL,
          task_key character varying(255),
          user_uuid uuid,
          endpoint_uuid uuid,
          request_uuid uuid,
          ref jsonb,
          reason text,
          dedupe_key text,
          actor_uuid uuid,
          inserted_at timestamp without time zone DEFAULT now() NOT NULL,
          CONSTRAINT phoenix_kit_ai_guard_events_pkey PRIMARY KEY (uuid),
          CONSTRAINT phoenix_kit_ai_guard_events_user_uuid_fkey
            FOREIGN KEY (user_uuid) REFERENCES #{users}(uuid) ON DELETE CASCADE,
          CONSTRAINT phoenix_kit_ai_guard_events_endpoint_uuid_fkey
            FOREIGN KEY (endpoint_uuid) REFERENCES #{endpoints}(uuid) ON DELETE SET NULL,
          CONSTRAINT phoenix_kit_ai_guard_events_request_uuid_fkey
            FOREIGN KEY (request_uuid) REFERENCES #{requests}(uuid) ON DELETE SET NULL,
          CONSTRAINT phoenix_kit_ai_guard_events_actor_uuid_fkey
            FOREIGN KEY (actor_uuid) REFERENCES #{users}(uuid) ON DELETE SET NULL,
          CONSTRAINT phoenix_kit_ai_guard_events_kind_check CHECK (kind IN (#{sql_list(@kinds)})),
          CONSTRAINT phoenix_kit_ai_guard_events_reason_check
            CHECK (reason IS NULL OR char_length(reason) <= 500)
        )
        """,
        "CREATE UNIQUE INDEX IF NOT EXISTS phoenix_kit_ai_guard_events_dedupe_key_index ON #{events} (dedupe_key) WHERE dedupe_key IS NOT NULL",
        "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_guard_events_task_kind_inserted_at_index ON #{events} (task_key, kind, inserted_at)",
        "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_guard_events_user_uuid_index ON #{events} (user_uuid) WHERE user_uuid IS NOT NULL",
        "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_guard_events_endpoint_uuid_index ON #{events} (endpoint_uuid) WHERE endpoint_uuid IS NOT NULL",
        "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_guard_events_request_uuid_index ON #{events} (request_uuid) WHERE request_uuid IS NOT NULL",
        "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_guard_events_actor_uuid_index ON #{events} (actor_uuid) WHERE actor_uuid IS NOT NULL",
        # On core's journal: an object of this chain, not of core's (see the moduledoc).
        "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_requests_task_inserted_at_index ON #{requests} ((metadata->>'task'), inserted_at)"
      ]
  end

  # The column's CHECK rides on ADD COLUMN, so a re-run skips both.
  defp flag_column(table, flag) do
    "ALTER TABLE #{table} ADD COLUMN IF NOT EXISTS #{flag} character varying(8) DEFAULT 'unknown' NOT NULL " <>
      "CONSTRAINT phoenix_kit_ai_model_capabilities_#{flag}_check CHECK (#{flag} IN ('yes', 'no', 'unknown'))"
  end

  defp v2_down_statements(prefix) do
    index = Helpers.qualify_table("phoenix_kit_ai_requests_task_inserted_at_index", prefix)
    caps = Helpers.qualify_table("phoenix_kit_ai_model_capabilities", prefix)

    ["DROP INDEX IF EXISTS #{index}"] ++
      Enum.map(@v2_flags, &"ALTER TABLE #{caps} DROP COLUMN IF EXISTS #{&1}") ++
      Enum.map(
        ~w(phoenix_kit_ai_guard_events phoenix_kit_ai_task_user_limits phoenix_kit_ai_task_settings),
        &"DROP TABLE IF EXISTS #{Helpers.qualify_table(&1, prefix)}"
      )
  end

  # ── V3 ────────────────────────────────────────────────────────────────

  defp v3_statements(prefix) do
    uuid7 = Helpers.uuid_v7_call(prefix)
    users = Helpers.qualify_table("phoenix_kit_users", prefix)
    events = Helpers.qualify_table("phoenix_kit_ai_guard_events", prefix)
    blocks = Helpers.qualify_table("phoenix_kit_ai_guard_blocks", prefix)

    [
      """
      CREATE TABLE IF NOT EXISTS #{blocks} (
        uuid uuid DEFAULT #{uuid7} NOT NULL,
        block_group character varying(255) NOT NULL,
        user_uuid uuid NOT NULL,
        origin_task_key character varying(255),
        origin_event_uuid uuid,
        private boolean DEFAULT false NOT NULL,
        reason text,
        blocked_by_uuid uuid,
        blocked_at timestamp without time zone DEFAULT now() NOT NULL,
        lifted_at timestamp without time zone,
        lifted_by_uuid uuid,
        lift_note text,
        CONSTRAINT phoenix_kit_ai_guard_blocks_pkey PRIMARY KEY (uuid),
        CONSTRAINT phoenix_kit_ai_guard_blocks_user_uuid_fkey
          FOREIGN KEY (user_uuid) REFERENCES #{users}(uuid) ON DELETE CASCADE,
        CONSTRAINT phoenix_kit_ai_guard_blocks_origin_event_uuid_fkey
          FOREIGN KEY (origin_event_uuid) REFERENCES #{events}(uuid) ON DELETE SET NULL,
        CONSTRAINT phoenix_kit_ai_guard_blocks_blocked_by_uuid_fkey
          FOREIGN KEY (blocked_by_uuid) REFERENCES #{users}(uuid) ON DELETE SET NULL,
        CONSTRAINT phoenix_kit_ai_guard_blocks_lifted_by_uuid_fkey
          FOREIGN KEY (lifted_by_uuid) REFERENCES #{users}(uuid) ON DELETE SET NULL,
        CONSTRAINT phoenix_kit_ai_guard_blocks_text_check CHECK (
          (reason IS NULL OR char_length(reason) <= 500) AND
          (lift_note IS NULL OR char_length(lift_note) <= 500)
        )
      )
      """,
      "CREATE UNIQUE INDEX IF NOT EXISTS phoenix_kit_ai_guard_blocks_active_index ON #{blocks} (block_group, user_uuid) WHERE lifted_at IS NULL",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_guard_blocks_user_uuid_index ON #{blocks} (user_uuid)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_guard_blocks_origin_event_uuid_index ON #{blocks} (origin_event_uuid) WHERE origin_event_uuid IS NOT NULL",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_guard_blocks_blocked_by_uuid_index ON #{blocks} (blocked_by_uuid) WHERE blocked_by_uuid IS NOT NULL",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_ai_guard_blocks_lifted_by_uuid_index ON #{blocks} (lifted_by_uuid) WHERE lifted_by_uuid IS NOT NULL"
    ]
  end

  defp sql_list(values), do: Enum.map_join(values, ", ", &"'#{&1}'")

  # ── V4 ────────────────────────────────────────────────────────────────

  @cap_keys [
    {"ai_daily_budget", "ai_daily_cap"},
    {"ai_daily_budget_per_endpoint", "ai_daily_cap_per_endpoint"},
    {"ai_daily_budget_per_user", "ai_daily_cap_per_user"}
  ]

  defp v4_statements(prefix) do
    settings = Helpers.qualify_table("phoenix_kit_settings", prefix)
    task_settings = Helpers.qualify_table("phoenix_kit_ai_task_settings", prefix)
    user_limits = Helpers.qualify_table("phoenix_kit_ai_task_user_limits", prefix)
    endpoints = Helpers.qualify_table("phoenix_kit_ai_endpoints", prefix)

    [
      """
      DO $$
      BEGIN
        IF NOT EXISTS (
          SELECT 1 FROM information_schema.columns
          WHERE table_schema = '#{prefix}' AND table_name = 'phoenix_kit_ai_requests'
            AND column_name = 'cost'
        ) THEN
          RAISE EXCEPTION 'phoenix_kit_ai V4 needs core''s V223 (phoenix_kit_ai_requests.cost); run core''s migrations first. A database stamped 223 by an unreleased V223 (it has cost_nanodollars) is converted by running PhoenixKit.Migrations.Postgres.V223.up_statements/1 once';
        END IF;
      END
      $$
      """
    ] ++
      Enum.map(@cap_keys, fn {old, new} ->
        # The released parser read the leading digits of the trimmed value.
        """
        INSERT INTO #{settings} (key, value, module, date_added, date_updated)
        SELECT '#{new}', #{dollars_sql("substring(trim(value) from '^[0-9]+')::numeric / 1000000")},
               'ai', now(), now()
        FROM #{settings}
        WHERE key = '#{old}' AND trim(value) ~ '^[0-9]+'
        ON CONFLICT (key) DO NOTHING
        """
      end) ++
      [
        """
        DO $$
        DECLARE
          r record;
          scope text;
          period text;
          cell jsonb;
          converted jsonb;
        BEGIN
          FOR r IN SELECT uuid, limits FROM #{task_settings}
                   WHERE jsonb_typeof(limits) = 'object' LOOP
            converted := r.limits;
            FOR scope IN SELECT jsonb_object_keys(r.limits) LOOP
              IF jsonb_typeof(r.limits -> scope -> 'money') = 'object' THEN
                FOR period IN SELECT jsonb_object_keys(r.limits -> scope -> 'money') LOOP
                  cell := r.limits -> scope -> 'money' -> period;
                  IF #{legacy_cell_sql("cell")} THEN
                    converted := jsonb_set(converted, ARRAY[scope, 'money', period],
                      to_jsonb(#{dollars_sql(cell_numeric_sql("cell") <> " / 1000000")}));
                  END IF;
                END LOOP;
              END IF;
            END LOOP;
            IF converted IS DISTINCT FROM r.limits THEN
              UPDATE #{task_settings} SET limits = converted WHERE uuid = r.uuid;
            END IF;
          END LOOP;

          FOR r IN SELECT uuid, limits FROM #{user_limits}
                   WHERE jsonb_typeof(limits -> 'money') = 'object' LOOP
            converted := r.limits;
            FOR period IN SELECT jsonb_object_keys(r.limits -> 'money') LOOP
              cell := r.limits -> 'money' -> period;
              IF #{legacy_cell_sql("cell")} THEN
                converted := jsonb_set(converted, ARRAY['money', period],
                  to_jsonb(#{dollars_sql(cell_numeric_sql("cell") <> " / 1000000")}));
              END IF;
            END LOOP;
            IF converted IS DISTINCT FROM r.limits THEN
              UPDATE #{user_limits} SET limits = converted WHERE uuid = r.uuid;
            END IF;
          END LOOP;

          FOR r IN SELECT uuid, provider_settings FROM #{endpoints}
                   WHERE jsonb_typeof(provider_settings -> 'pricing') = 'object' LOOP
            converted := r.provider_settings;
            FOR period IN SELECT unnest(ARRAY['input', 'output']) LOOP
              cell := r.provider_settings -> 'pricing' -> period;
              IF jsonb_typeof(cell) = 'number' THEN
                converted := jsonb_set(converted, ARRAY['pricing', period],
                  to_jsonb(#{dollars_sql("(cell::text)::numeric / 1000000")}));
              END IF;
            END LOOP;
            IF converted IS DISTINCT FROM r.provider_settings THEN
              UPDATE #{endpoints} SET provider_settings = converted WHERE uuid = r.uuid;
            END IF;
          END LOOP;
        END
        $$
        """
      ]
  end

  defp v4_down_statements(prefix) do
    settings = Helpers.qualify_table("phoenix_kit_settings", prefix)
    task_settings = Helpers.qualify_table("phoenix_kit_ai_task_settings", prefix)
    user_limits = Helpers.qualify_table("phoenix_kit_ai_task_user_limits", prefix)
    endpoints = Helpers.qualify_table("phoenix_kit_ai_endpoints", prefix)
    new_keys = Enum.map_join(@cap_keys, ", ", fn {_old, new} -> "'#{new}'" end)

    [
      "DELETE FROM #{settings} WHERE key IN (#{new_keys})",
      """
      DO $$
      DECLARE
        r record;
        scope text;
        period text;
        cell jsonb;
        converted jsonb;
      BEGIN
        FOR r IN SELECT uuid, limits FROM #{task_settings}
                 WHERE jsonb_typeof(limits) = 'object' LOOP
          converted := r.limits;
          FOR scope IN SELECT jsonb_object_keys(r.limits) LOOP
            IF jsonb_typeof(r.limits -> scope -> 'money') = 'object' THEN
              FOR period IN SELECT jsonb_object_keys(r.limits -> scope -> 'money') LOOP
                cell := r.limits -> scope -> 'money' -> period;
                IF #{dollar_cell_sql("cell")} THEN
                  converted := jsonb_set(converted, ARRAY[scope, 'money', period],
                    to_jsonb(round((cell #>> '{}')::numeric * 1000000)::bigint));
                END IF;
              END LOOP;
            END IF;
          END LOOP;
          IF converted IS DISTINCT FROM r.limits THEN
            UPDATE #{task_settings} SET limits = converted WHERE uuid = r.uuid;
          END IF;
        END LOOP;

        FOR r IN SELECT uuid, limits FROM #{user_limits}
                 WHERE jsonb_typeof(limits -> 'money') = 'object' LOOP
          converted := r.limits;
          FOR period IN SELECT jsonb_object_keys(r.limits -> 'money') LOOP
            cell := r.limits -> 'money' -> period;
            IF #{dollar_cell_sql("cell")} THEN
              converted := jsonb_set(converted, ARRAY['money', period],
                to_jsonb(round((cell #>> '{}')::numeric * 1000000)::bigint));
            END IF;
          END LOOP;
          IF converted IS DISTINCT FROM r.limits THEN
            UPDATE #{user_limits} SET limits = converted WHERE uuid = r.uuid;
          END IF;
        END LOOP;

        FOR r IN SELECT uuid, provider_settings FROM #{endpoints}
                 WHERE jsonb_typeof(provider_settings -> 'pricing') = 'object' LOOP
          converted := r.provider_settings;
          FOR period IN SELECT unnest(ARRAY['input', 'output']) LOOP
            cell := r.provider_settings -> 'pricing' -> period;
            IF #{dollar_cell_sql("cell")} THEN
              converted := jsonb_set(converted, ARRAY['pricing', period],
                to_jsonb(round((cell #>> '{}')::numeric * 1000000)::bigint));
            END IF;
          END LOOP;
          IF converted IS DISTINCT FROM r.provider_settings THEN
            UPDATE #{endpoints} SET provider_settings = converted WHERE uuid = r.uuid;
          END IF;
        END LOOP;
      END
      $$
      """
    ]
  end

  # A money cell in the released shape: a JSON number, or a string of digits
  # only (`PhoenixKitAI.Money.legacy_amount?/1`).
  defp legacy_cell_sql(cell) do
    "(jsonb_typeof(#{cell}) = 'number' OR " <>
      "(jsonb_typeof(#{cell}) = 'string' AND trim(#{cell} #>> '{}') ~ '^[0-9]+$'))"
  end

  # A money cell written by this version: a string holding a decimal number.
  defp dollar_cell_sql(cell) do
    "(jsonb_typeof(#{cell}) = 'string' AND trim(#{cell} #>> '{}') ~ '^[0-9]*[.][0-9]+$')"
  end

  defp cell_numeric_sql(cell), do: "trim(#{cell} #>> '{}')::numeric"

  # A numeric expression as a dollar string with at least two places and no
  # trailing zeros beyond them: 5 → '5.00', 0.25 → '0.25', 0.0000004 →
  # '0.0000004' (the shape of `PhoenixKitAI.Money.to_json/1`).
  defp dollars_sql(expr) do
    trimmed = "rtrim(rtrim((#{expr})::text, '0'), '.')"

    "(CASE WHEN (#{expr}) = 0 THEN '0.00' " <>
      "WHEN position('.' in #{trimmed}) = 0 THEN #{trimmed} || '.00' " <>
      "WHEN length(split_part(#{trimmed}, '.', 2)) = 1 THEN #{trimmed} || '0' " <>
      "ELSE #{trimmed} END)"
  end

  defp marker_statement(prefix, version) do
    "COMMENT ON TABLE #{Helpers.qualify_table(@version_table, prefix)} IS '#{@marker_prefix}#{version}'"
  end

  # ── internals ─────────────────────────────────────────────────────────

  defp with_defaults(opts, version) do
    opts = Enum.into(opts, %{})
    prefix = valid_prefix!(Map.get(opts, :prefix) || @default_prefix)

    opts
    |> Map.put(:prefix, prefix)
    |> Map.put_new(:version, version)
  end

  # Core's rules: the prefix is interpolated into the SQL.
  defp valid_prefix!(prefix) do
    :ok = Helpers.validate_prefix!(prefix)
    prefix
  end

  defp read_version(repo, prefix) do
    query = """
    SELECT pg_catalog.obj_description(c.oid, 'pg_class')
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE c.relname = $1 AND n.nspname = $2 AND c.relkind = 'r'
    """

    case repo.query(query, [@version_table, prefix], log: false) do
      {:ok, %{rows: [[comment]]}} -> parse_version(comment)
      {:ok, %{rows: []}} -> 0
      {:error, error} -> raise error
    end
  end

  defp parse_version(@marker_prefix <> n) do
    case Integer.parse(n) do
      {version, ""} when version >= 0 -> version
      _ -> 0
    end
  end

  defp parse_version(_), do: 0

  # Stamping a version the chain does not have would make every later version
  # look applied, so it is refused.
  defp validate_target!(target) when target > @current_version do
    raise ArgumentError,
          "PhoenixKitAI.Migrations has no version #{target} " <>
            "(current_version/0 is #{@current_version})"
  end

  defp validate_target!(_target), do: :ok
end
