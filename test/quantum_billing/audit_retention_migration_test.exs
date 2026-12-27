defmodule QuantumBilling.AuditRetentionMigrationTest do
  use QuantumBilling.DataCase, async: false

  alias QuantumBilling.Release
  alias QuantumBilling.Settings

  @migration QuantumBilling.Repo.TenantMigrations.RaiseAuditRetentionToOneYear

  setup do
    unless Code.ensure_loaded?(@migration) do
      Code.require_file(
        "20261226115809_raise_audit_retention_to_one_year.exs",
        Release.tenant_migrations_path()
      )
    end

    # A separate, sandboxed schema, so the test never touches business 1.
    schema = "biz_retention_test_#{System.unique_integer([:positive])}"
    Repo.query!("CREATE SCHEMA #{schema}")
    %{schema: schema}
  end

  test "a business stored with the old 90-day default keeps a year after the migration",
       %{schema: schema} do
    # The real settings table, as it stood before: 90 days by default.
    Repo.query!("""
    CREATE TABLE #{schema}.organization_settings
      (LIKE #{Repo.business_schema!()}.organization_settings INCLUDING DEFAULTS)
    """)

    Repo.query!(
      "ALTER TABLE #{schema}.organization_settings ALTER COLUMN audit_retention_days SET DEFAULT 90"
    )

    Repo.query!("""
    INSERT INTO #{schema}.organization_settings (id, inserted_at, updated_at)
    VALUES (1, now(), now())
    """)

    Repo.with_business(%{schema: schema}, fn ->
      assert Settings.get_organization().audit_retention_days == 90
    end)

    migrate(schema)

    Repo.with_business(%{schema: schema}, fn ->
      assert Settings.get_organization().audit_retention_days == 365
    end)
  end

  test "raises only periods shorter than a year, and new rows default to a year",
       %{schema: schema} do
    Repo.query!("""
    CREATE TABLE #{schema}.organization_settings (
      id bigint PRIMARY KEY, audit_retention_days integer DEFAULT 90
    )
    """)

    Repo.query!("""
    INSERT INTO #{schema}.organization_settings VALUES
      (1, 7), (2, 90), (3, NULL), (4, 365), (5, 400), (6, 3650)
    """)

    migrate(schema)

    Repo.query!("INSERT INTO #{schema}.organization_settings (id) VALUES (7)")

    assert %{rows: rows} =
             Repo.query!(
               "SELECT id, audit_retention_days FROM #{schema}.organization_settings ORDER BY id"
             )

    assert rows == [[1, 365], [2, 365], [3, 365], [4, 365], [5, 400], [6, 3650], [7, 365]]
  end

  defp migrate(schema) do
    assert :ok =
             Ecto.Migrator.up(Repo, 20_261_226_115_809, @migration,
               prefix: schema,
               migration_lock: false,
               log: false
             )
  end
end
