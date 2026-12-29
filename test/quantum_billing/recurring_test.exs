defmodule QuantumBilling.RecurringTest do
  use QuantumBilling.DataCase, async: true

  alias QuantumBilling.Clients
  alias QuantumBilling.Recurring
  alias QuantumBilling.Invoices.Invoice
  alias QuantumBilling.Repo

  defp create_client do
    {:ok, client} =
      Clients.create_client(%{
        client_type: "Registered Business",
        name: "Acme Corp",
        gstin: "27AAACA1234A1ZK",
        phone: "9876543210",
        billing_line1: "Main St",
        billing_city: "Mumbai",
        billing_state: "Maharashtra (27)",
        billing_pin: "400001"
      })

    client
  end

  test "create_profile/1 and list_profiles/0" do
    client = create_client()

    attrs = %{
      title: "Monthly Support Retainer",
      frequency: "Monthly",
      next_run_date: Date.utc_today(),
      client_id: client.id
    }

    assert {:ok, profile} = Recurring.create_profile(attrs)
    assert profile.title == "Monthly Support Retainer"
    assert profile.status == "Active"

    profiles = Recurring.list_profiles()
    assert Enum.any?(profiles, &(&1.id == profile.id))
  end

  test "process_due_profiles/0 generates invoices for due profiles and advances next_run_date" do
    client = create_client()
    today = Date.utc_today()

    items =
      Jason.encode!([
        %{
          "description" => "Software Subscription",
          "hsn_sac" => "998314",
          "quantity" => 1,
          "unit" => "Nos",
          "rate" => 1_000,
          "tax_rate" => 18,
          "position" => 1
        }
      ])

    {:ok, profile} =
      Recurring.create_profile(%{
        title: "Software Subscription",
        frequency: "Monthly",
        next_run_date: today,
        client_id: client.id,
        auto_send_email: false,
        items_json: items
      })

    assert [{:ok, invoice}] = Recurring.process_due_profiles()
    assert invoice.client_name == "Acme Corp"

    updated_profile = Recurring.get_profile!(profile.id)
    assert Date.compare(updated_profile.next_run_date, today) == :gt
  end

  test "reverse-charge profile generates an invoice with no GST charged" do
    client = create_client()
    today = Date.utc_today()

    {:ok, profile} =
      Recurring.create_profile(%{
        title: "Reverse charge retainer",
        frequency: "Monthly",
        next_run_date: today,
        client_id: client.id,
        reverse_charge: true
      })

    assert {:ok, invoice} = Recurring.process_profile(profile, today)

    assert invoice.reverse_charge
    assert invoice.cgst_amount == 0
    assert invoice.sgst_amount == 0
    assert invoice.igst_amount == 0

    assert invoice.rc_cgst_amount + invoice.rc_sgst_amount +
             invoice.rc_igst_amount > 0
  end

  test "reverse charge profile requires the client's GSTIN" do
    client = create_client()

    assert {:ok, _client} =
             Clients.update_client(client, %{gstin: nil, client_type: "Unregistered"})

    assert {:error, changeset} =
             Recurring.create_profile(%{
               title: "Invalid reverse charge profile",
               frequency: "Monthly",
               next_run_date: Date.utc_today(),
               client_id: client.id,
               reverse_charge: true
             })

    assert errors_on(changeset).client_id != []
  end

  test "billing fails without advancing the schedule if the client's GSTIN is removed" do
    client = create_client()
    today = Date.utc_today()

    {:ok, profile} =
      Recurring.create_profile(%{
        title: "Reverse charge retainer",
        frequency: "Monthly",
        next_run_date: today,
        client_id: client.id,
        reverse_charge: true
      })

    assert {:ok, _client} =
             Clients.update_client(client, %{gstin: nil, client_type: "Unregistered"})

    assert {:error, changeset} = Recurring.process_profile(profile, today)
    assert errors_on(changeset).client_gstin != []

    assert Repo.aggregate(Invoice, :count, :id) == 0
    assert Recurring.get_profile!(profile.id).next_run_date == today
  end
end
