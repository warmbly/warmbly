defmodule RealtimeWeb.AdminChannel do
  @moduledoc """
  Platform-wide operational feed for the internal admin dashboard.

  Every event the broadcaster routes (org, user, and entity scoped) is
  mirrored onto the `admin:platform` PubSub topic. This channel pushes the
  families the admin's role covers, reduced to the identifiers and states
  `Realtime.AdminEvent` defines, so the admin app can render a live event feed
  and invalidate its queries without polling. The role is re-read every 30
  seconds; an account that is no longer an admin loses the channel.

  Join is gated hard: JWT sockets only (no API keys), from a session that
  verified a second factor, and the user must have
  `users.admin_permissions > 0`. There is no presence tracking here — this
  is an internal operations surface, not a collaboration space.
  """

  use Phoenix.Channel

  require Logger

  alias Realtime.AdminEvent
  alias Realtime.Auth
  alias Realtime.RateLimiter
  alias RealtimeWeb.ChannelGuard

  # Admins drink from the platform firehose, so the per-minute outbound
  # budget is far above the org-channel default. It still exists as a
  # backstop against a runaway event storm saturating one socket.
  @admin_message_limit 3_000

  @impl true
  def join("admin:platform", _params, socket) do
    case ChannelGuard.check_join(socket) do
      {:error, payload} -> {:error, payload}
      :ok -> authorize_join(socket)
    end
  end

  defp authorize_join(socket) do
    user_id = socket.assigns.user_id

    cond do
      Map.get(socket.assigns, :auth_type) != :jwt ->
        ChannelGuard.join_error("jwt_required")

      # Same rule as the admin API: only a session that verified a second factor.
      Map.get(socket.assigns, :mfa_verified) != true ->
        ChannelGuard.join_error("admin_mfa_required")

      # A session signed in on an agency portal never reaches the operator surface.
      not is_nil(Map.get(socket.assigns, :portal_agency_id)) ->
        ChannelGuard.join_error("portal_session_restricted")

      true ->
        authorize_admin(socket, user_id)
    end
  end

  defp authorize_admin(socket, user_id) do
    checked_at = System.monotonic_time(:millisecond)

    case Auth.check_admin(user_id) do
      {:ok, admin} ->
        Logger.debug("Admin #{user_id} joined the platform event channel")

        socket = ChannelGuard.remember_authorization(socket, admin, checked_at)
        ChannelGuard.schedule_authorization_refresh(socket)

        {:ok,
         %{
           heartbeat_interval_ms: 25_000,
           server_timeout_ms: 60_000
         }, socket}

      {:error, :not_an_admin} ->
        Logger.warning("Admin channel join rejected for #{user_id}: :not_an_admin")
        ChannelGuard.join_error("not_an_admin")

      # The panel stops for good on not_an_admin, so a failed lookup must not say it.
      {:error, reason} ->
        Logger.warning("Admin channel join failed for #{user_id}: #{inspect(reason)}")
        ChannelGuard.join_error(reason)
    end
  end

  @impl true
  def handle_info({:pubsub_event, event}, socket) do
    case refresh_admin(socket) do
      {:ok, socket} ->
        case AdminEvent.project(event, socket.assigns.permissions) do
          {type, payload} -> deliver(socket, type, payload)
          nil -> {:noreply, socket}
        end

      {:error, _reason} ->
        {:stop, :normal, socket}
    end
  end

  def handle_info(:refresh_authorization, socket) do
    case refresh_admin(socket, true) do
      {:ok, socket} ->
        ChannelGuard.schedule_authorization_refresh(socket)
        {:noreply, socket}

      {:error, _reason} ->
        {:stop, :normal, socket}
    end
  end

  # Socket control broadcasts are handled by Phoenix, not forwarded as events.
  def handle_info(%Phoenix.Socket.Broadcast{}, socket), do: {:noreply, socket}

  def handle_info(_msg, socket), do: {:noreply, socket}

  defp refresh_admin(socket, force \\ false) do
    ChannelGuard.refresh_authorization(
      socket,
      fn -> Auth.check_admin(socket.assigns.user_id) end,
      force
    )
  end

  defp deliver(socket, type, payload) do
    case RateLimiter.check(socket.assigns.user_id, :ws_message, @admin_message_limit) do
      {:ok, _remaining} ->
        push(socket, type, payload)

      {:error, :rate_limited, retry_after_ms} ->
        push(socket, "rate_limited", %{
          category: "ws_message",
          retry_after_ms: retry_after_ms
        })
    end

    {:noreply, socket}
  end
end
