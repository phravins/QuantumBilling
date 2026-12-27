defmodule QuantumBillingWeb.PaymentWebhookControllerTest do
  use QuantumBillingWeb.ConnCase, async: false
  use Oban.Testing, repo: QuantumBilling.Repo

  import Ecto.Query

  alias QuantumBilling.AccountsFixtures
  alias QuantumBilling.Invoices.Invoice
  alias QuantumBilling.Payments.RazorpayClient
  alias QuantumBilling.RateLimiter
  alias QuantumBilling.Repo
  alias QuantumBilling.Webhooks
  alias QuantumBilling.Workers.{EmailWorker, WebhookDeliveryWorker}

  @secret "whsec_for_tests"
  @other_secret "whsec_firm_two_only"

  setup do
    previous = System.get_env("RAZORPAY_WEBHOOK_SECRET")
    System.put_env("RAZORPAY_WEBHOOK_SECRET", @secret)
    RateLimiter.clear_all()

    on_exit(fn ->
      case previous do
        nil -> System.delete_env("RAZORPAY_WEBHOOK_SECRET")
        value -> System.put_env("RAZORPAY_WEBHOOK_SECRET", value)
      end

      RateLimiter.clear_all()
    end)

    :ok
  end

  defp invoice_fixture(number) do
    Repo.insert!(%Invoice{
      invoice_number: number,
      invoice_date: ~D[2026-03-01],
      place_of_supply: "Maharashtra",
      company_state: "Maharashtra",
      client_name: "Acme Corp",
      grand_total: 1_180_000,
      status: "Draft"
    })
  end

  defp payload(number) do
    %{
      "event" => "payment_link.paid",
      "payload" => %{
        "payment_link" => %{
          "entity" => %{
            "reference_id" => number,
            "id" => "plink_1",
            "amount_paid" => 1_180_000,
            "currency" => "INR"
          }
        },
        "payment" => %{"entity" => %{"id" => "pay_123"}}
      }
    }
  end

  defp post_signed(conn, body, opts \\ []) do
    signature =
      Keyword.get_lazy(opts, :signature, fn -> sign(body, Keyword.get(opts, :secret, @secret)) end)

    conn
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-razorpay-signature", signature)
    |> then(fn conn ->
      case opts[:event_id] do
        nil -> conn
        id -> put_req_header(conn, "x-razorpay-event-id", id)
      end
    end)
    |> post(Keyword.get(opts, :path, ~p"/api/webhooks/razorpay"), body)
  end

  defp sign(body, secret),
    do: :hmac |> :crypto.mac(:sha256, secret, body) |> Base.encode16(case: :lower)

  defp flush_emails do
    receive do
      {:email, _email} -> flush_emails()
    after
      0 -> :ok
    end
  end

  defp endpoint_subscribed(events) do
    {:ok, endpoint, _secret} =
      Webhooks.create_endpoint(
        %{"url" => "https://erp.example.test/hooks", "events" => events},
        AccountsFixtures.owner_fixture()
      )

    endpoint
  end

  # Stores `secret` as the current business's own Razorpay webhook secret.
  defp put_webhook_secret(secret) do
    QuantumBilling.Settings.ensure_organization()
    |> Ecto.Changeset.change(razorpay_webhook_secret: secret)
    |> Repo.update!()
  end

  test "a signed delivery reconciles the invoice", %{conn: conn} do
    invoice = invoice_fixture("INV-7001")
    body = Jason.encode!(payload(invoice.invoice_number))

    conn = post_signed(conn, body, event_id: "evt_7001")

    assert json_response(conn, 200)["status"] == "success"
    assert Repo.get(Invoice, invoice.id).status == "Paid"
    assert Repo.get(Invoice, invoice.id).razorpay_payment_id == "pay_123"
  end

  test "an unsigned delivery is refused and changes nothing", %{conn: conn} do
    invoice = invoice_fixture("INV-7002")
    body = Jason.encode!(payload(invoice.invoice_number))

    conn =
      conn
      |> put_req_header("content-type", "application/json")
      |> post(~p"/api/webhooks/razorpay", body)

    assert json_response(conn, 401)["message"] =~ "signature"
    assert Repo.get(Invoice, invoice.id).status == "Draft"
  end

  test "a delivery signed with the wrong secret is refused", %{conn: conn} do
    invoice = invoice_fixture("INV-7003")
    body = Jason.encode!(payload(invoice.invoice_number))
    wrong = :hmac |> :crypto.mac(:sha256, "not-the-secret", body) |> Base.encode16(case: :lower)

    conn = post_signed(conn, body, signature: wrong)

    assert json_response(conn, 401)
    assert Repo.get(Invoice, invoice.id).status == "Draft"
  end

  test "with no secret configured the endpoint refuses everything", %{conn: conn} do
    System.delete_env("RAZORPAY_WEBHOOK_SECRET")

    invoice = invoice_fixture("INV-7004")
    body = Jason.encode!(payload(invoice.invoice_number))

    conn = post_signed(conn, body)

    # Without a secret, unverified deliveries are refused.
    assert json_response(conn, 503)
    assert Repo.get(Invoice, invoice.id).status == "Draft"
  end

  test "once the first business sets its own secret, the server-wide one stops working", %{
    conn: conn
  } do
    put_webhook_secret("whsec_first_business")
    invoice = invoice_fixture("INV-7006")
    body = Jason.encode!(payload(invoice.invoice_number))

    assert conn |> post_signed(body, event_id: "evt_7006a") |> json_response(401)
    assert Repo.get(Invoice, invoice.id).status == "Draft"

    conn =
      post_signed(build_conn(), body, event_id: "evt_7006b", secret: "whsec_first_business")

    assert json_response(conn, 200)["status"] == "success"
    assert Repo.get(Invoice, invoice.id).status == "Paid"
  end

  test "a redelivered event is acknowledged but not processed twice", %{conn: conn} do
    invoice = invoice_fixture("INV-7005")
    body = Jason.encode!(payload(invoice.invoice_number))

    assert conn |> post_signed(body, event_id: "evt_7005") |> json_response(200)

    # The provider retries. The invoice is already paid; the second delivery
    # must not run the side effects again.
    second = build_conn() |> post_signed(body, event_id: "evt_7005")

    assert json_response(second, 200)["message"] == "Already processed"
    assert Webhooks.get_event("razorpay", "evt_7005")
  end

  test "an event for an unknown invoice is rejected with 200 and recorded as rejected", %{
    conn: conn
  } do
    body = Jason.encode!(payload("INV-DOES-NOT-EXIST"))

    conn = post_signed(conn, body, event_id: "evt_missing")

    assert json_response(conn, 200)["status"] == "rejected"
    assert json_response(conn, 200)["reason"] =~ "invoice_not_found"
    assert %{status: "rejected"} = Webhooks.get_event("razorpay", "evt_missing")

    second = post_signed(build_conn(), body, event_id: "evt_missing")
    assert json_response(second, 200)["message"] == "Already processed"
  end

  test "the signature is checked against the bytes that were sent", %{conn: conn} do
    # Signing a re-encoded copy of the params produces a different signature,
    # which is exactly the bug that the raw body reader exists to avoid.
    invoice = invoice_fixture("INV-7006")

    # Spaced and ordered the way a provider happens to send it. Re-encoding the
    # parsed params would produce different bytes and a different HMAC.
    body = """
    { "event" : "payment_link.paid" ,
      "payload" : { "payment_link" : { "entity" : { "reference_id" : "INV-7006" ,
                                                  "amount_paid" : 1180000 , "currency" : "INR" } } ,
                    "payment" : { "entity" : { "id" : "pay_7006" } } } }
    """

    signature = :hmac |> :crypto.mac(:sha256, @secret, body) |> Base.encode16(case: :lower)

    conn =
      conn
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-razorpay-signature", signature)
      |> post(~p"/api/webhooks/razorpay", body)

    assert json_response(conn, 200)["status"] == "success"
    assert Repo.get(Invoice, invoice.id).status == "Paid"
  end

  test "a payment through the old link of a cancelled invoice is refused", %{conn: conn} do
    invoice = invoice_fixture("INV-7011")
    {:ok, _cancelled} = QuantumBilling.Invoices.cancel_invoice(invoice, "Duplicate order")
    body = Jason.encode!(payload(invoice.invoice_number))

    conn = post_signed(conn, body, event_id: "evt_7011")

    assert json_response(conn, 200)["status"] == "rejected"
    assert json_response(conn, 200)["reason"] == "invoice_cancelled"
    assert %{status: "rejected"} = Webhooks.get_event("razorpay", "evt_7011")
    assert Repo.get(Invoice, invoice.id).status == "Cancelled"
  end

  test "an under-payment is refused and the invoice stays unpaid", %{conn: conn} do
    invoice = invoice_fixture("INV-7010")

    body =
      invoice.invoice_number
      |> payload()
      |> put_in(["payload", "payment_link", "entity", "amount_paid"], 100)
      |> Jason.encode!()

    conn = post_signed(conn, body, event_id: "evt_7010")

    assert json_response(conn, 200)["status"] == "rejected"
    assert json_response(conn, 200)["reason"] == "amount_mismatch"
    assert %{status: "rejected"} = Webhooks.get_event("razorpay", "evt_7010")
    assert Repo.get(Invoice, invoice.id).status == "Draft"
  end

  test "a crash after the invoice update rolls back; the retry marks it paid once", %{conn: conn} do
    invoice =
      invoice_fixture("INV-7020")
      |> Ecto.Changeset.change(client_email: "buyer@example.com")
      |> Repo.update!()

    endpoint_subscribed(["invoice.paid"])

    Repo.query!(
      "CREATE OR REPLACE FUNCTION biz_1.fail_email_insert() RETURNS trigger AS $$ BEGIN RAISE EXCEPTION 'simulated crash'; END; $$ LANGUAGE plpgsql"
    )

    Repo.query!(
      "CREATE TRIGGER fail_email_insert BEFORE INSERT ON biz_1.email_deliveries FOR EACH ROW EXECUTE FUNCTION biz_1.fail_email_insert()"
    )

    body = Jason.encode!(payload(invoice.invoice_number))

    Oban.Testing.with_testing_mode(:manual, fn ->
      assert_raise Postgrex.Error, fn ->
        post_signed(conn, body, event_id: "evt_7020")
      end

      assert Repo.get(Invoice, invoice.id).status == "Draft"
      assert Webhooks.get_event("razorpay", "evt_7020") == nil
      assert Repo.aggregate(QuantumBilling.Webhooks.Delivery, :count) == 0
      assert all_enqueued() == []

      refute Repo.exists?(
               from l in QuantumBilling.Audit.AuditLog,
                 where: l.action == "payment_received"
             )

      Repo.query!("DROP TRIGGER fail_email_insert ON biz_1.email_deliveries")
      Repo.query!("DROP FUNCTION biz_1.fail_email_insert()")

      retry = post_signed(build_conn(), body, event_id: "evt_7020")
      assert json_response(retry, 200)["status"] == "success"
      assert Repo.get(Invoice, invoice.id).status == "Paid"
      assert %{status: "processed"} = Webhooks.get_event("razorpay", "evt_7020")

      assert [%{args: %{"kind" => "payment_receipt"}}] = all_enqueued(worker: EmailWorker)

      assert [%{args: %{"delivery_id" => delivery_id}}] =
               all_enqueued(worker: WebhookDeliveryWorker)

      assert Repo.get!(QuantumBilling.Webhooks.Delivery, delivery_id).event_type ==
               "invoice.paid"
    end)
  end

  test "two rejected events for the same payment both commit with one notification", %{
    conn: conn
  } do
    invoice = invoice_fixture("INV-7021")
    {:ok, _cancelled} = QuantumBilling.Invoices.cancel_invoice(invoice, "Duplicate order")

    link_body =
      invoice.invoice_number
      |> payload()
      |> put_in(["payload", "payment", "entity", "id"], "pay_same_7021")
      |> Jason.encode!()

    captured_body =
      Jason.encode!(%{
        "event" => "payment.captured",
        "payload" => %{
          "payment" => %{
            "entity" => %{
              "id" => "pay_same_7021",
              "amount" => 1_180_000,
              "currency" => "INR",
              "notes" => %{"invoice_number" => invoice.invoice_number}
            }
          }
        }
      })

    first = post_signed(conn, link_body, event_id: "evt_dup_a")
    second = post_signed(build_conn(), captured_body, event_id: "evt_dup_b")

    assert json_response(first, 200)["status"] == "rejected"
    assert json_response(first, 200)["reason"] == "invoice_cancelled"
    assert json_response(second, 200)["status"] == "rejected"
    assert json_response(second, 200)["reason"] == "invoice_cancelled"

    assert %{status: "rejected"} = Webhooks.get_event("razorpay", "evt_dup_a")
    assert %{status: "rejected"} = Webhooks.get_event("razorpay", "evt_dup_b")

    notifications =
      Repo.all(
        from n in QuantumBilling.Notifications.Notification,
          where: n.title == "Payment received for cancelled INV-7021"
      )

    assert length(notifications) == 1
  end

  test "a payment ID already recorded on another invoice is rejected with 200 and one notification",
       %{conn: conn} do
    paid = invoice_fixture("INV-7023")
    other = invoice_fixture("INV-7024")

    paid_body =
      paid.invoice_number
      |> payload()
      |> put_in(["payload", "payment", "entity", "id"], "pay_twice_7023")
      |> Jason.encode!()

    assert conn |> post_signed(paid_body, event_id: "evt_7023") |> json_response(200)

    other_body =
      other.invoice_number
      |> payload()
      |> put_in(["payload", "payment", "entity", "id"], "pay_twice_7023")
      |> Jason.encode!()

    rejected = post_signed(build_conn(), other_body, event_id: "evt_7024")

    assert json_response(rejected, 200)["status"] == "rejected"
    assert json_response(rejected, 200)["reason"] == "duplicate_payment"
    assert %{status: "rejected"} = Webhooks.get_event("razorpay", "evt_7024")
    assert Repo.get(Invoice, paid.id).status == "Paid"
    assert Repo.get(Invoice, other.id).status == "Draft"

    assert [_one] =
             Repo.all(
               from n in QuantumBilling.Notifications.Notification,
                 where: n.dedupe_key == "payment_rejected:pay_twice_7023"
             )

    again = post_signed(build_conn(), other_body, event_id: "evt_7024")
    assert json_response(again, 200)["message"] == "Already processed"
  end

  test "a captured payment with no invoice reference is ignored with 200", %{conn: conn} do
    body =
      Jason.encode!(%{
        "event" => "payment.captured",
        "payload" => %{
          "payment" => %{
            "entity" => %{"id" => "pay_other", "amount" => 5000, "currency" => "INR"}
          }
        }
      })

    conn = post_signed(conn, body, event_id: "evt_ignored")

    assert json_response(conn, 200)["status"] == "ignored"
    assert %{status: "ignored"} = Webhooks.get_event("razorpay", "evt_ignored")
  end

  test "a processed event redelivered adds no second receipt or webhook", %{conn: conn} do
    invoice =
      invoice_fixture("INV-7022")
      |> Ecto.Changeset.change(client_email: "buyer@example.com")
      |> Repo.update!()

    endpoint_subscribed(["invoice.paid"])
    body = Jason.encode!(payload(invoice.invoice_number))

    Oban.Testing.with_testing_mode(:manual, fn ->
      first = post_signed(conn, body, event_id: "evt_7022")
      assert json_response(first, 200)["status"] == "success"

      second = post_signed(build_conn(), body, event_id: "evt_7022")
      assert json_response(second, 200)["message"] == "Already processed"

      assert [%{args: %{"kind" => "payment_receipt"}}] = all_enqueued(worker: EmailWorker)
      assert [_one] = all_enqueued(worker: WebhookDeliveryWorker)
      assert Repo.aggregate(QuantumBilling.Webhooks.Delivery, :count) == 1
    end)
  end

  test "the ledger keeps no payer details, and stores the event encrypted", %{conn: conn} do
    invoice = invoice_fixture("INV-7011")

    body =
      invoice.invoice_number
      |> payload()
      |> put_in(["payload", "payment", "entity"], %{
        "id" => "pay_7011",
        "email" => "payer@example.com",
        "contact" => "+919999999999",
        "vpa" => "payer@okaxis",
        "card" => %{"last4" => "4242"}
      })
      |> Jason.encode!()

    conn = post_signed(conn, body, event_id: "evt_7011")
    assert json_response(conn, 200)["status"] == "success"

    {:duplicate, event} = Webhooks.claim("razorpay", "evt_7011")
    assert event.payload["payment"] == %{"id" => "pay_7011"}
    assert event.payload["payment_link"]["amount_paid"] == 1_180_000

    %{rows: [[raw]]} =
      Repo.query!("SELECT payload FROM biz_1.webhook_events WHERE event_id = $1", ["evt_7011"])

    refute String.contains?(raw, "pay_7011")
    refute String.contains?(raw, "payer@example.com")
  end

  describe "with several businesses" do
    setup do
      {:ok, other} =
        QuantumBilling.Businesses.create(
          QuantumBilling.AccountsFixtures.owner_fixture(),
          %{"name" => "Firm Two"}
        )

      Repo.with_business(other, fn -> put_webhook_secret(@other_secret) end)

      %{other: other}
    end

    # The forgery from the report: a business that knows another secret signs
    # a huge "payment" for a guessable invoice number at someone else's URL.
    defp forged_capture(number) do
      Jason.encode!(%{
        "event" => "payment.captured",
        "payload" => %{
          "payment" => %{
            "entity" => %{
              "id" => "pay_fake",
              "amount" => 999_999_999,
              "currency" => "INR",
              "notes" => %{"invoice_number" => number}
            }
          }
        }
      })
    end

    test "another business's URL refuses the server-wide secret", %{conn: conn, other: other} do
      import Swoosh.TestAssertions

      victim =
        Repo.with_business(other, fn ->
          invoice_fixture("INV-0001")
          |> Ecto.Changeset.change(client_email: "b@b.test")
          |> Repo.update!()
        end)

      # The owner's sign-up mail from setup; only mail from the delivery counts.
      flush_emails()

      conn =
        post_signed(conn, forged_capture("INV-0001"),
          event_id: "evt_forged_env",
          path: ~p"/api/webhooks/razorpay/#{other.slug}"
        )

      assert json_response(conn, 401)
      assert Repo.with_business(other, fn -> Repo.get(Invoice, victim.id).status end) == "Draft"
      assert_no_email_sent()
    end

    test "another business's URL refuses the first business's own secret", %{
      conn: conn,
      other: other
    } do
      put_webhook_secret("whsec_first_business")
      victim = Repo.with_business(other, fn -> invoice_fixture("INV-0001") end)

      conn =
        post_signed(conn, forged_capture("INV-0001"),
          secret: "whsec_first_business",
          path: ~p"/api/webhooks/razorpay/#{other.slug}"
        )

      assert json_response(conn, 401)
      assert Repo.with_business(other, fn -> Repo.get(Invoice, victim.id).status end) == "Draft"
    end

    test "a business with no secret of its own refuses everything", %{conn: conn} do
      {:ok, bare} =
        QuantumBilling.Businesses.create(
          QuantumBilling.AccountsFixtures.owner_fixture(),
          %{"name" => "Firm Three"}
        )

      invoice = Repo.with_business(bare, fn -> invoice_fixture("INV-7104") end)

      conn =
        post_signed(conn, Jason.encode!(payload("INV-7104")),
          path: ~p"/api/webhooks/razorpay/#{bare.slug}"
        )

      assert json_response(conn, 503)
      assert Repo.with_business(bare, fn -> Repo.get(Invoice, invoice.id).status end) == "Draft"
    end

    test "the slugged URL reconciles the invoice in the business it names", %{
      conn: conn,
      other: other
    } do
      first = invoice_fixture("INV-7101")
      second = Repo.with_business(other, fn -> invoice_fixture("INV-7101") end)
      body = Jason.encode!(payload("INV-7101"))

      conn =
        post_signed(conn, body,
          event_id: "evt_7101",
          secret: @other_secret,
          path: ~p"/api/webhooks/razorpay/#{other.slug}"
        )

      assert json_response(conn, 200)["status"] == "success"
      assert Repo.with_business(other, fn -> Repo.get(Invoice, second.id).status end) == "Paid"
      assert Repo.get(Invoice, first.id).status == "Draft"
    end

    test "the same event id is processed once in each business", %{conn: conn, other: other} do
      invoice_fixture("INV-7102")
      Repo.with_business(other, fn -> invoice_fixture("INV-7102") end)
      body = Jason.encode!(payload("INV-7102"))

      post_signed(conn, body, event_id: "evt_7102")

      conn =
        post_signed(build_conn(), body,
          event_id: "evt_7102",
          secret: @other_secret,
          path: ~p"/api/webhooks/razorpay/#{other.slug}"
        )

      assert json_response(conn, 200)["status"] == "success"

      assert Repo.with_business(other, fn ->
               Repo.get_by!(Invoice, invoice_number: "INV-7102").status
             end) == "Paid"
    end

    test "an unknown slug is a 404 and touches nothing", %{conn: conn} do
      invoice = invoice_fixture("INV-7103")
      body = Jason.encode!(payload(invoice.invoice_number))

      conn = post_signed(conn, body, path: ~p"/api/webhooks/razorpay/no-such-firm")

      assert json_response(conn, 404)["status"] == "error"
      assert Repo.get(Invoice, invoice.id).status == "Draft"
    end
  end

  test "verify_webhook_signature/3 rejects anything but an exact match" do
    body = ~s({"a":1})
    signature = :hmac |> :crypto.mac(:sha256, @secret, body) |> Base.encode16(case: :lower)

    assert RazorpayClient.verify_webhook_signature(body, signature, @secret)
    refute RazorpayClient.verify_webhook_signature(body, String.upcase(signature), @secret)
    refute RazorpayClient.verify_webhook_signature(body, signature, "other")
    refute RazorpayClient.verify_webhook_signature(body, nil, @secret)
  end
end
