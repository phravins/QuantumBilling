defmodule QuantumBilling.Repo.TenantMigrations.AddReverseChargeToRecurringProfiles do
  use Ecto.Migration

  def change do
    alter table(:recurring_profiles) do
      add :reverse_charge, :boolean, null: false, default: false
    end
  end
end