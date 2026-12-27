defmodule QuantumBilling.Repo.TenantMigrations.PreserveComplianceTaskRepeatDay do
  use Ecto.Migration

  def up do
    alter table(:compliance_tasks) do
      add :repeat_anchor_day, :integer
    end

    execute("""
    UPDATE "#{prefix()}"."compliance_tasks"
    SET repeat_anchor_day = EXTRACT(DAY FROM due_date)::integer
    WHERE due_date IS NOT NULL
    """)

    execute("""
    ALTER TABLE "#{prefix()}"."compliance_tasks"
    ADD CONSTRAINT compliance_tasks_repeat_anchor_day_range
    CHECK (repeat_anchor_day IS NULL OR repeat_anchor_day BETWEEN 1 AND 31)
    """)
  end

  def down do
    execute("""
    ALTER TABLE "#{prefix()}"."compliance_tasks"
    DROP CONSTRAINT IF EXISTS compliance_tasks_repeat_anchor_day_range
    """)

    alter table(:compliance_tasks) do
      remove :repeat_anchor_day
    end
  end
end
