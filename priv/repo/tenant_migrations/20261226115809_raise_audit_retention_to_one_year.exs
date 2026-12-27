defmodule QuantumBilling.Repo.TenantMigrations.RaiseAuditRetentionToOneYear do
  use Ecto.Migration

  @moduledoc """
  Security and processing logs are kept for at least a year (DPDP Rules 2025,
  Rule 6). The prune worker already never goes below 365 days, but businesses
  created before that still store the old 90-day default, or whatever shorter
  period was chosen. Settings → Security showed that value under a 365 minimum,
  so the browser refused to save the form at all. Stored values below a year
  become 365, and so does the column default.

  `down` restores the 90-day default only: the raised values stay, as the
  worker would keep a year of logs either way.
  """

  def up do
    execute("""
    ALTER TABLE "#{prefix()}"."organization_settings"
    ALTER COLUMN audit_retention_days SET DEFAULT 365
    """)

    execute("""
    UPDATE "#{prefix()}"."organization_settings"
    SET audit_retention_days = 365
    WHERE audit_retention_days IS NULL OR audit_retention_days < 365
    """)
  end

  def down do
    execute("""
    ALTER TABLE "#{prefix()}"."organization_settings"
    ALTER COLUMN audit_retention_days SET DEFAULT 90
    """)
  end
end
