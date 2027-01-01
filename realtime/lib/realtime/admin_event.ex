defmodule Realtime.AdminEvent do
  @moduledoc """
  The operational event the `admin:platform` feed carries.

  An event reaches an admin when their role covers its family, and always as
  this fixed set of identifiers and states: no mail content, addresses, names,
  messages or balances for any role. A family not listed here is not delivered,
  so a new publisher event is added to `required/1` before the panel shows it.
  """

  alias Realtime.EventType

  # Bit values of models.AdminPermission in the backend.
  @view_users 1
  @view_workers 16
  @view_warmup_pool 64
  @view_campaigns 512
  @view_audit_logs 4096
  @view_organizations 1_048_576

  @ids ~w(user_id campaign_id email_account_id task_id operation_id import_id
          test_id batch_id worker_id entity_id id)
  @states ~w(action entity_type status provider health_state previous_state error_code connect_state)
  @counts ~w(progress processed_items total_items failed_items)

  @nil_uuid "00000000-0000-0000-0000-000000000000"

  @doc """
  The `{type, payload}` to push to an admin holding `permissions`, or nil when
  their role does not cover the event.
  """
  def project(event, permissions) when is_map(event) and is_integer(permissions) do
    type = EventType.normalize(event["event_type"] || "")

    if Enum.any?(required(type), &(Bitwise.band(permissions, &1) != 0)),
      do: {type, payload(type, event)}
  end

  def project(_event, _permissions), do: nil

  # Any one of these covers the family, matching the admin pages it refreshes.
  defp required("AUDIT_CREATED"), do: [@view_audit_logs]
  defp required("CUSTOM_EVENT"), do: [@view_organizations]
  defp required("PAGE_HIT"), do: [@view_organizations]
  defp required(type) when type in ["ERROR", "WARNING"], do: [@view_users]

  defp required(type) when type in ["EMAIL_RECEIVED", "EMAIL_UPDATED", "EMAIL_DELETED"],
    do: [@view_users]

  defp required(type) do
    cond do
      String.starts_with?(type, ["ACCOUNT_", "WARMUP_", "SYNC_"]) ->
        [@view_users, @view_warmup_pool]

      String.starts_with?(type, "PLACEMENT_") ->
        [@view_warmup_pool]

      String.starts_with?(type, ["MEMBER_", "INVITATION_", "SUBSCRIPTION_", "BILLING_"]) ->
        [@view_users, @view_organizations]

      String.starts_with?(type, [
        "USER_",
        "NOTIFICATION_",
        "MAILBOX_",
        "INBOX_",
        "AI_DRAFT_",
        "DIRECT_EMAIL_"
      ]) ->
        [@view_users]

      String.starts_with?(type, "WORKER_") ->
        [@view_workers]

      String.starts_with?(type, ["CAMPAIGN_", "TASK_", "EMAIL_"]) ->
        [@view_campaigns]

      String.starts_with?(type, [
        "CONTACT_",
        "CONTACTS_",
        "CRM_",
        "FORM_",
        "AI_RESEARCH_",
        "AUTOMATION_",
        "MEETING_",
        "BULK_",
        "STORE_",
        "SOCIAL_",
        "PRESENCE_POLICY_"
      ]) ->
        [@view_organizations]

      true ->
        []
    end
  end

  defp payload(type, event) do
    %{"event_type" => type}
    |> put("org_id", org_id(event), &id/1)
    |> put("email_account_id", mailbox_id(type, event), &id/1)
    |> put("timestamp", event["timestamp"], &timestamp/1)
    |> take(event, @ids, &id/1)
    |> take(event, @states, &state/1)
    |> take(event, @counts, &count/1)
  end

  defp org_id(event),
    do: event["org_id"] || event["organization_id"] || event["authorization_org_id"]

  # Mailbox error and warning events name their mailbox in email_id.
  defp mailbox_id(type, event) when type in ["ERROR", "WARNING"], do: event["email_id"]
  defp mailbox_id(_type, event), do: event["email_account_id"]

  defp take(payload, event, keys, check),
    do: Enum.reduce(keys, payload, &put(&2, &1, event[&1], check))

  defp put(payload, key, value, check),
    do: if(check.(value), do: Map.put(payload, key, value), else: payload)

  defp id(@nil_uuid), do: false
  defp id(value) when is_binary(value), do: match?({:ok, ^value}, Ecto.UUID.cast(value))
  defp id(_), do: false

  # Machine tokens only, so free text in a state field never travels.
  defp state(value) when is_binary(value), do: value =~ ~r/\A[A-Za-z0-9_.:-]{1,64}\z/
  defp state(_), do: false

  defp count(value), do: is_number(value)

  defp timestamp(value) when is_binary(value),
    do: match?({:ok, _, _}, DateTime.from_iso8601(value))

  defp timestamp(_), do: false
end
