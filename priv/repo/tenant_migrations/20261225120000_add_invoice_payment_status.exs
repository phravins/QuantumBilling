defmodule QuantumBilling.Repo.TenantMigrations.AddInvoicePaymentStatus do
  use Ecto.Migration

  def up do
    alter table(:invoices) do
      add :payment_status, :string, default: "unpaid", null: false
    end

    # Backfill from existing payment state. Paid invoices (legacy) become paid;
    # invoices with recorded payments become paid or partly_paid by their balance.
    execute("""
    UPDATE "#{prefix()}".invoices AS i
    SET payment_status = CASE
      WHEN i.status = 'Paid' THEN 'paid'
      WHEN COALESCE((SELECT SUM(p.amount) FROM "#{prefix()}".invoice_payments AS p WHERE p.invoice_id = i.id), 0) >= COALESCE(i.grand_total, 0)
           AND COALESCE((SELECT SUM(p.amount) FROM "#{prefix()}".invoice_payments AS p WHERE p.invoice_id = i.id), 0) > 0
        THEN 'paid'
      WHEN COALESCE((SELECT SUM(p.amount) FROM "#{prefix()}".invoice_payments AS p WHERE p.invoice_id = i.id), 0) > 0
        THEN 'partly_paid'
      ELSE 'unpaid'
    END
    """)

    create index(:invoices, [:payment_status])
  end

  def down do
    drop_if_exists index(:invoices, [:payment_status])
    alter table(:invoices) do
      remove :payment_status
    end
  end
end
