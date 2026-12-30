"""Business metrics exposed on the Prometheus endpoint.

Labels must stay low-cardinality: never put phone numbers or request ids here.
"""

from collections.abc import Iterator
from contextlib import contextmanager

from prometheus_client import Counter, Gauge

location_requests_created = Counter(
    "location_requests_created",
    "New location share requests created",
)
location_requests_resent = Counter(
    "location_requests_resent",
    "Notifications resent for a still active location share request",
)
location_requests_rejected = Counter(
    "location_requests_rejected",
    "Location share requests rejected",
    ["reason"],  # cooldown | daily_limit
)
messages_sent = Counter(
    "messages_sent",
    "Location share links sent to callers",
    ["channel", "status"],  # sms | whatsapp; ok | error
)
location_records = Counter(
    "location_records",
    "Location records submitted by callers",
)
photos_uploaded = Counter(
    "photos_uploaded",
    "Photos uploaded by callers",
)
websocket_connections = Gauge(
    "websocket_connections",
    "Open operator WebSocket connections in this process",
    ["channel"],  # location | photo
)


@contextmanager
def track_message_sent(channel: str) -> Iterator[None]:
    """Count a send attempt as ok or error; exceptions propagate."""
    try:
        yield
    except Exception:
        messages_sent.labels(channel=channel, status="error").inc()
        raise

    messages_sent.labels(channel=channel, status="ok").inc()