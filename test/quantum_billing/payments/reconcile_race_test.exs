defmodule QuantumBilling.Payments.ReconcileRaceTest do
  @moduledoc """
  Two payment events for one invoice must send the receipt, webhook,
  notification and audit entry once.
  """
  use QuantumBilling.DataCase, async: false
  use Oban.Testing, repo: QuantumBilling.Repo

  import QuantumBilling.AccountsFixtures

  alias QuantumBilling.Audit.AuditLog
  alias QuantumBilling.Invoices.Invoice
  alias QuantumBilling.Mail.Delivery, as: MailDelivery
  alias QuantumBilling.Notifications.Notification
  alias QuantumBilling.Payments
  alias QuantumBilling.Payments.InvoicePayment
  alias QuantumBilling.Webhooks
  alias QuantumBilling.Webhooks.Delivery, as: WebhookDelivery

  defp invoice_fixture do
    Repo.insert!(%Invoice{
      invoice_number: "INV-#{System.unique_integer([:positive])}",
      invoice_date: ~D[2026-03-01],
      place_of_supply: "Maharashtra",
      company_state: "Maharashtra",
      client_name: "Race Co",
      client_email: "buyer@example.com",
      grand_total: 118_000,
      status: "Draft"
    })
  end

  defp endpoint_fixture(events) do
    {:ok, endpoint, _secret} =
      Webhooks.create_endpoint(
        %{"url" => "https://erp.example.test/hooks", "events" => events},
        owner_fixture()
      )

    endpoint
  end

  defp captured(number, payment_id) do
    %{
      "event" => "payment.captured",
      "payload" => %{
        "payment" => %{
          "entity" => %{
            "id" => payment_id,
            "amount" => 118_000,
            "currency" => "INR",
            "notes" => %{"invoice_number" => number}
          }
        }
      }
    }
  end

  defp link_paid(number, payment_id) do
    %{
      "event" => "payment_link.paid",
      "payload" => %{
        "payment_link" => %{
          "entity" => %{
            "id" => "plink_race",
            "reference_id" => number,
            "amount_paid" => 118_000,
            "currency" => "INR"
          }
        },
        "payment" => %{"entity" => %{"id" => payment_id}}
      }
    }
  end

  defp receipt_count(invoice) do
    Repo.aggregate(
      from(d in MailDelivery,
        where: d.invoice_id == ^invoice.id and d.kind == "payment_receipt"
      ),
      :count
    )
  end

  defp paid_webhook_count(endpoint, _invoice) do
    Repo.aggregate(
      from(d in WebhookDelivery,
        where: d.endpoint_id == ^endpoint.id and d.event_type == "invoice.paid"
      ),
      :count
    )
  end

  defp audit_count(invoice) do
    Repo.aggregate(
      from(l in AuditLog,
        where: l.action == "payment_received" and l.resource_id == ^to_string(invoice.id)
      ),
      :count
    )
  end

  defp notification_count(dedupe_key) do
    Repo.aggregate(from(n in Notification, where: n.dedupe_key == ^dedupe_key), :count)
  end

  test "calling reconcile_payment twice with the same unpaid copy sends side effects once" do
    invoice = invoice_fixture()
    endpoint = endpoint_fixture(["invoice.paid"])

    Oban.Testing.with_testing_mode(:manual, fn ->
      assert {:ok, first} = Payments.reconcile_payment(invoice, "pay_race_1")
      assert {:ok, second} = Payments.reconcile_payment(invoice, "pay_race_1")

      assert first.status == "Paid"
      assert second.status == "Paid"

      assert receipt_count(invoice) == 1
      assert paid_webhook_count(endpoint, invoice) == 1
      assert audit_count(invoice) == 1
      assert notification_count("payment:pay_race_1") == 1
    end)
  end

  test "both Razorpay events for one payment send side effects once" do
    invoice = invoice_fixture()
    endpoint = endpoint_fixture(["invoice.paid"])

    Oban.Testing.with_testing_mode(:manual, fn ->
      assert {:ok, _} =
               Payments.process_razorpay_webhook(link_paid(invoice.invoice_number, "pay_race_2"))

      assert {:ok, _} =
               Payments.process_razorpay_webhook(captured(invoice.invoice_number, "pay_race_2"))

      paid = Repo.get!(Invoice, invoice.id)
      assert paid.status == "Paid"
      assert paid.razorpay_payment_id == "pay_race_2"

      assert receipt_count(invoice) == 1
      assert paid_webhook_count(endpoint, invoice) == 1
      assert audit_count(invoice) == 1
      assert notification_count("payment:pay_race_2") == 1
    end)
  end

  test "an already-Paid invoice sends nothing when reconciled again" do
    invoice = invoice_fixture()
    endpoint = endpoint_fixture(["invoice.paid"])

    Oban.Testing.with_testing_mode(:manual, fn ->
      assert {:ok, paid} = Payments.reconcile_payment(invoice, "pay_race_3")

      assert {:ok, ^paid} = Payments.reconcile_payment(paid, "pay_race_3")

      assert receipt_count(invoice) == 1
      assert paid_webhook_count(endpoint, invoice) == 1
      assert audit_count(invoice) == 1
      assert notification_count("payment:pay_race_3") == 1
    end)
  end

  test "record_payment that loses to a webhook returns already_paid and keeps the payment id" do
    invoice = invoice_fixture()
    endpoint_fixture(["invoice.paid"])

    Oban.Testing.with_testing_mode(:manual, fn ->
      assert {:ok, _} =
               Payments.process_razorpay_webhook(
                 captured(invoice.invoice_number, "pay_race_winner")
               )

      assert {:error, :already_paid} =
               Payments.record_payment(invoice, "NEFT-RACE", 118_000)

      paid = Repo.get!(Invoice, invoice.id)
      assert paid.status == "Paid"
      assert paid.razorpay_payment_id == "pay_race_winner"
      assert Repo.aggregate(InvoicePayment, :count) == 1
      assert receipt_count(invoice) == 1
      assert audit_count(invoice) == 1
    end)
  end
end
