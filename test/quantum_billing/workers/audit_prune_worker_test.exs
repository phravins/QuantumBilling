defmodule QuantumBilling.Workers.AuditPruneWorkerTest do
  use QuantumBilling.DataCase, async: true

  alias QuantumBilling.Audit
  alias QuantumBilling.Audit.AuditLog
  alias QuantumBilling.Mail
  alias QuantumBilling.Notifications
  alias QuantumBilling.Notifications.Notification
  alias QuantumBilling.Settings
  alias QuantumBilling.Webhooks
  alias QuantumBilling.Webhooks.WebhookEvent
  alias QuantumBilling.Workers.AuditPruneWorker

  defp age(schema, id, days) do
    stamp =
      DateTime.utc_now()
      |> DateTime.add(-days * 24 * 60 * 60, :second)
      |> DateTime.truncate(:second)

    Repo.update_all(
      from(row in schema, where: row.id == ^id),
      set: [inserted_at: stamp]
    )
  end

  # Stands in for an older stored setting written before the one-year floor.
  defp raw_retention(days) do
    {:ok, organization} =
      Settings.update_section(
        Settings.get_organization(),
        %{"audit_retention_days" => 365},
        :security,
        audit: false
      )

    organization
    |> Ecto.Changeset.change(audit_retention_days: days)
    |> Repo.update!()
  end

  test "keeps a 364-day-old audit log and deletes a 366-day-old one even when settings ask for less" do
    raw_retention(90)

    {:ok, old} = Audit.log_event(:payment_received, "Invoice", 1)
    {:ok, recent} = Audit.log_event(:payment_received, "Invoice", 2)
    age(AuditLog, old.id, 366)
    age(AuditLog, recent.id, 364)

    assert {:ok, result} = AuditPruneWorker.perform(%Oban.Job{args: %{"business_id" => 1}})

    assert result.audit_logs == 1
    assert Repo.get(AuditLog, old.id) == nil
    assert Repo.get(AuditLog, recent.id)
  end

  test "a job argument below one year cannot lower the floor" do
    {:ok, log} = Audit.log_event(:login, "User", 1)
    age(AuditLog, log.id, 364)

    assert {:ok, %{audit_logs: 0}} =
             AuditPruneWorker.perform(%Oban.Job{
               args: %{"business_id" => 1, "audit_retention_days" => 7}
             })

    assert Repo.get(AuditLog, log.id)
  end

  test "a longer retention window still applies above the floor" do
    raw_retention(400)

    {:ok, old} = Audit.log_event(:login, "User", 1)
    {:ok, recent} = Audit.log_event(:login, "User", 2)
    age(AuditLog, old.id, 410)
    age(AuditLog, recent.id, 390)

    assert {:ok, %{audit_logs: 1}} =
             AuditPruneWorker.perform(%Oban.Job{args: %{"business_id" => 1}})

    assert Repo.get(AuditLog, old.id) == nil
    assert Repo.get(AuditLog, recent.id)
  end

  test "mail and webhook ledgers keep one year, while read notifications keep 90 days" do
    {:ok, delivery_old} = Mail.record_queued(%{to_email: "old@example.com"})
    {:ok, delivery_recent} = Mail.record_queued(%{to_email: "recent@example.com"})
    age(QuantumBilling.Mail.Delivery, delivery_old.id, 366)
    age(QuantumBilling.Mail.Delivery, delivery_recent.id, 364)

    {:ok, event_old} = Webhooks.claim("razorpay", "evt_old_366", %{})
    {:ok, event_recent} = Webhooks.claim("razorpay", "evt_recent_364", %{})
    age(WebhookEvent, event_old.id, 366)
    age(WebhookEvent, event_recent.id, 364)

    {:ok, read_notification} =
      Notifications.notify(%{kind: "invoice", title: "Old read notification"})

    {:ok, _} = Notifications.mark_read(read_notification.id)
    age(Notification, read_notification.id, 91)

    {:ok, unread_notification} =
      Notifications.notify(%{kind: "invoice", title: "Old unread notification"})

    age(Notification, unread_notification.id, 91)

    assert {:ok, result} = AuditPruneWorker.perform(%Oban.Job{args: %{"business_id" => 1}})

    assert result.email_deliveries == 1
    assert result.webhook_events == 1
    assert result.notifications == 1
    assert Mail.get_delivery(delivery_old.id) == nil
    assert Mail.get_delivery(delivery_recent.id)
    assert Repo.get(WebhookEvent, event_old.id) == nil
    assert Repo.get(WebhookEvent, event_recent.id)
    assert Repo.get(Notification, read_notification.id) == nil
    assert Repo.get(Notification, unread_notification.id)
  end

  test "deletes nothing when everything is inside the window" do
    {:ok, _log} = Audit.log_event(:login, "User", 1)

    assert {:ok, %{audit_logs: 0, email_deliveries: 0, webhook_events: 0, notifications: 0}} =
             AuditPruneWorker.perform(%Oban.Job{args: %{"business_id" => 1}})
  end
end
