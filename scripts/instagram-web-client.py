#!/usr/bin/env python3

"""Probe Instagram's web APIs using cookies captured by the app login flow.

The script is intentionally dependency-free so it can run with system Python.
It supports credentials from either a JSON file/stdin or the simulator UserDefaults
fallback used by this project during development.
"""

from __future__ import annotations

import argparse
import base64
import http.cookiejar
import json
import os
import random
import re
from pathlib import Path
import socket
import ssl
import string
import struct
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from dataclasses import dataclass
from html import unescape
from http.cookiejar import Cookie
from typing import Any


BASE_URL = "https://www.instagram.com"
DEFAULT_CACHE_FILE = "logs/instagram-web-client-cache.json"
DEFAULT_CACHE_TTL_SECONDS = 60 * 60

WEB_APP_ID_MOBILE = "1217981644879628"
ASBD_ID = "359341"
IPHONE_SAFARI_UA = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.5 Mobile/15E148 Safari/604.1"

OPERATION_NAMES = {
    "activity": "PolarisActivityFeedStoriesViewQuery",
    "stories-tray": "PolarisStoriesV3TrayContainerQuery",
    "like-media": "usePolarisLikeMediaXIGLikeMutation",
    "unlike-media": "usePolarisLikeMediaXIGUnlikeMutation",
    "story-seen": "PolarisStoriesV3SeenMutation",
    "api-reel-seen": "PolarisAPIReelSeenMutation",
    "force-story-seen": "PolarisAPIForceStorySeenMutation",
    "like-story": "usePolarisStoriesV4LikeMutationLikeMutation",
    "unlike-story": "usePolarisStoriesV4LikeMutationUnlikeMutation",
    "follow": "usePolarisFollowUserFollowMutation",
    "unfollow": "usePolarisFollowUserUnfollowMutation",
}

OPERATION_RE = re.compile(
    r'__d\("([^"]+?)_instagramRelayOperation",\[\],\(function\([^)]*\)\{.*?\.exports="(\d+)"',
    re.DOTALL,
)

DEFAULT_VARIABLES = {
    "activity": {
        "inbox_request_data": {},
        "pending_request_data": {},
    },
    "stories-tray": {
        "data": {
            "is_following_feed": False,
            "reason": "web_home",
        },
        "suggestedUsersData": {
            "max_id": "",
            "max_number_to_display": 0,
            "module": "discover_people",
            "paginate": False,
        },
    },
}


def profile_pic_freshness(url: str | None, *, user_agent: str) -> dict[str, Any] | None:
    """When a signed CDN avatar URL expires and whether it still loads (a cookie-less CDN GET), without printing it."""
    if not url:
        return None
    expiry = re.search(r"[?&]oe=([0-9A-Fa-f]+)", url)
    status: int | str
    try:
        with urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": user_agent}), timeout=20) as response:
            status = response.status
    except urllib.error.HTTPError as error:
        status = error.code
    except Exception as error:  # noqa: BLE001
        status = type(error).__name__
    return {
        "host": urllib.parse.urlparse(url).hostname,
        "expires": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(int(expiry.group(1), 16))) if expiry else None,
        "status": status,
    }


@dataclass
class WebState:
    html: str
    csrf_token: str | None = None
    lsd: str | None = None
    fb_dtsg: str | None = None
    user_id: str | None = None
    # Raw page USER_ID ("0" for Instagram-only accounts), sent as __user like the web client.
    page_user_id: str | None = None
    # Instagram actor FBID (`actorID`), sent as `av`; mutations are rejected without it.
    actor_id: str | None = None
    revision: str | None = None
    hsi: str | None = None
    haste_session: str | None = None
    spin_t: str | None = None
    device_id: str | None = None
    machine_id: str | None = None
    bloks_version_id: str | None = None


@dataclass
class LocalCache:
    expires_at: float
    doc_ids: dict[str, str]
    csrf_token: str | None = None

    @property
    def is_valid(self) -> bool:
        return self.expires_at > time.time()


class InstagramWebClient:
    def __init__(self, credentials: dict[str, Any], user_agent: str, cache_path: str | None, cache_ttl_seconds: int) -> None:
        self.credentials = credentials
        self.user_agent = user_agent
        self.cache_path = cache_path
        self.cache_ttl_seconds = cache_ttl_seconds
        self.cookie_jar = http.cookiejar.CookieJar()
        self.opener = urllib.request.build_opener(SessionExpiryRedirectHandler(), urllib.request.HTTPCookieProcessor(self.cookie_jar))
        self.request_count = 0
        self.web_session_id = random_base36(6)
        self.www_claim: str | None = None
        self.state: WebState | None = None
        self.doc_ids: dict[str, str] = {}
        self.cached_csrf_token: str | None = None
        self.direct_device_id: str | None = None
        self.direct_sources: list[str] = []
        self.bootload_sources: list[str] = []
        self._seed_cookies(credentials)
        self._load_cache()

    def bootstrap(self) -> WebState:
        return self.refresh_state()

    def refresh_state(self) -> WebState:
        html = self.request_text("GET", BASE_URL + "/", headers=self._base_page_headers())
        state = parse_web_state(html)
        state.csrf_token = cookie_value(self.cookie_jar, "csrftoken") or state.csrf_token or self.cached_csrf_token
        if not state.user_id or state.user_id == "0":
            state.user_id = cookie_value(self.cookie_jar, "ds_user_id") or self.credentials.get("dsUserId")
        state.device_id = state.device_id or cookie_value(self.cookie_jar, "ig_did") or self.credentials.get("igDid")
        state.machine_id = state.machine_id or cookie_value(self.cookie_jar, "mid") or self.credentials.get("mid")
        self.state = state
        if state.csrf_token:
            self.cached_csrf_token = state.csrf_token
            self._save_cache()
        return state

    def discover_doc_ids(self, extra_pages: list[str] | None = None) -> dict[str, str]:
        self._ensure_bootstrapped()
        state = self._state()
        sources = [state.html]
        for page_url in extra_pages or []:
            try:
                sources.append(self.request_text("GET", page_url, headers=self._base_page_headers()))
            except InstagramHTTPError:
                continue

        doc_ids: dict[str, str] = {}
        script_sources: list[str] = []
        seen_script_sources: set[str] = set()
        for source in sources:
            doc_ids.update(parse_doc_ids(source))
            for script_url in script_urls(source):
                if script_url in seen_script_sources:
                    continue
                seen_script_sources.add(script_url)
                script_sources.append(script_url)

        for script_url in script_sources:
            try:
                source = self.request_text("GET", script_url, headers=self._base_asset_headers())
            except InstagramHTTPError:
                continue
            doc_ids.update(parse_doc_ids(source))

        self.doc_ids = doc_ids
        self._save_cache()
        return doc_ids

    def doc_id(self, command_name: str) -> str:
        operation_name = OPERATION_NAMES[command_name]
        if not self.doc_ids:
            self.discover_doc_ids()
        if doc_id := self.doc_ids.get(operation_name):
            return doc_id
        raise SystemExit(
            f"Could not discover doc ID for {operation_name}. "
            "Try `docids --story-username <username>` for story-only operations."
        )

    def refresh_story_doc_ids(self, username: str) -> None:
        username = username.strip().lstrip("@")
        if not username:
            return
        self.discover_doc_ids([BASE_URL + f"/stories/{urllib.parse.quote(username)}/"])

    def story_page(self, username: str) -> dict[str, Any]:
        self._ensure_bootstrapped()
        username = username.strip().lstrip("@")
        html = self.request_text("GET", BASE_URL + f"/stories/{urllib.parse.quote(username)}/", headers=self._base_page_headers())
        doc_ids = parse_doc_ids(html)
        for script_url in script_urls(html):
            try:
                source = self.request_text("GET", script_url, headers=self._base_asset_headers())
            except InstagramHTTPError:
                continue
            doc_ids.update(parse_doc_ids(source))
        if doc_ids:
            self.doc_ids.update(doc_ids)
            self._save_cache()
        return {
            "status": "ok",
            "username": username,
            "doc_ids": len(doc_ids),
            "payload": extract_story_payload(html),
        }

    def graphql_get(self, doc_id: str, variables: dict[str, Any]) -> dict[str, Any]:
        self._ensure_bootstrapped()
        params = {
            "doc_id": doc_id,
            "variables": json.dumps(variables, separators=(",", ":")),
        }
        url = BASE_URL + "/graphql/query/?" + urllib.parse.urlencode(params)
        return self.request_json_with_refresh("GET", url, headers=self.web_headers())

    def graphql_post(
        self,
        doc_id: str,
        variables: dict[str, Any],
        friendly_name: str | None = None,
        root_field_name: str | None = None,
        endpoint: str = "/api/graphql",
    ) -> dict[str, Any]:
        self._ensure_bootstrapped()
        state = self._state()
        fields: dict[str, str] = {
            "doc_id": doc_id,
            "variables": json.dumps(variables, separators=(",", ":")),
            "server_timestamps": "true",
            "__user": state.page_user_id or "0",
            "__a": "1",
            "__req": request_id(self.request_count),
        }
        if state.revision:
            fields["__rev"] = state.revision
        if state.hsi:
            fields["__hsi"] = state.hsi
        if state.haste_session:
            fields["__hs"] = state.haste_session
        if state.lsd:
            fields["lsd"] = state.lsd
        if state.fb_dtsg:
            fields["fb_dtsg"] = state.fb_dtsg
        if state.actor_id:
            fields["av"] = state.actor_id
        if state.csrf_token:
            fields["jazoest"] = jazoest(state.csrf_token)
        if friendly_name:
            fields["fb_api_caller_class"] = "RelayModern"
            fields["fb_api_req_friendly_name"] = friendly_name

        self.request_count += 1
        headers = {**self.web_headers(), "Content-Type": "application/x-www-form-urlencoded"}
        if friendly_name:
            headers["X-FB-Friendly-Name"] = friendly_name
        if root_field_name:
            headers["X-Root-Field-Name"] = root_field_name
        return self.request_json_with_refresh(
            "POST",
            BASE_URL + endpoint,
            headers=headers,
            body=urllib.parse.urlencode(fields).encode(),
        )

    def rest_news_inbox(self) -> dict[str, Any]:
        self._ensure_bootstrapped()
        state = self._state()
        fields = {"selected_filters": "", "max_id": ""}
        if state.csrf_token:
            fields["jazoest"] = jazoest(state.csrf_token)
        return self.request_json_with_refresh(
            "POST",
            BASE_URL + "/api/v1/news/inbox/",
            headers={**self.web_headers(), "Content-Type": "application/x-www-form-urlencoded"},
            body=urllib.parse.urlencode(fields).encode(),
        )

    def rest_direct_inbox(self) -> dict[str, Any]:
        self._ensure_bootstrapped()
        params = urllib.parse.urlencode(
            {
                "visual_message_return_type": "unseen",
                "thread_message_limit": "10",
                "persistentBadging": "true",
                "limit": "20",
            }
        )
        url = BASE_URL + "/api/v1/direct_v2/inbox/?" + params
        return self.request_json_with_refresh("GET", url, headers=self.web_headers())

    def session_check(self) -> dict[str, Any]:
        """Whether the session can call the API. The homepage still renders signed in under a checkpoint, so the
        login WebView checks this endpoint, which answers `checkpoint_required` JSON with the challenge URL."""
        self._ensure_bootstrapped()
        url = BASE_URL + "/api/v1/accounts/edit/web_form_data/"
        try:
            self.request_json(url=url, method="GET", headers=self.web_headers())
            return {"status": "ok"}
        except InstagramHTTPError as exc:
            return {"status": "fail", "http_status": exc.status_code, "body": exc.body[:300]}

    # Direct moved off `direct_v2` REST for accounts on the new web inbox ("IGD Off-Msys"): `direct_v2/inbox/`
    # answers 404 with a logged-out page while the GraphQL operations below work. Their doc IDs are only in the
    # scripts of a real thread page (`/direct/t/<thread_fbid>/`); the inbox page carries the inbox and thread
    # detail queries only. Both pages carry the MQTT web device id the inbox query needs.
    DIRECT_PROVIDED_VARIABLES = {
        "__relay_internal__pv__IGDIsProfessionalAccountGKrelayprovider": False,
        "__relay_internal__pv__IGDPinnedThreadsRenderEnabledGKrelayprovider": True,
        "__relay_internal__pv__IGDMaxUnreadMessagesCountrelayprovider": 5,
        "__relay_internal__pv__IGDThreadListActionsEnabledGKrelayprovider": True,
        "__relay_internal__pv__IGDEnableOffMsysChatThemesQErelayprovider": False,
        "__relay_internal__pv__IGDInitialMessagePageCountrelayprovider": 20,
        # Without it IGDThreadDetailQuery fails with missing_required_variable_value (observed 2026-11-20).
        "__relay_internal__pv__IGDSafetyNoticesWebEnabledrelayprovider": False,
        "__relay_internal__pv__IGDHideSeenWhenReadReceiptsOffGKrelayprovider": False,
        # Same for IGDThreadDetailQuery and IGDMessageListOffMsysQuery since 2026-12-15.
        "__relay_internal__pv__IGDStoryReplyGroupingEnabledrelayprovider": False,
    }

    def direct_page(self, path: str) -> str:
        """Loads a Direct page, records its scripts' doc IDs, and returns the MQTT web device id."""
        self._ensure_bootstrapped()
        html = self.request_text("GET", BASE_URL + path, headers=self._base_page_headers())
        doc_ids = parse_doc_ids(html)
        for script_url in script_urls(html):
            try:
                source = self.request_text("GET", script_url, headers=self._base_asset_headers())
            except InstagramHTTPError:
                continue
            doc_ids.update(parse_doc_ids(source))
            self.direct_sources.append(source)
        self.doc_ids.update(doc_ids)
        self._save_cache()
        match = re.search(r'"IGDMqttWebDeviceID",\[\],\{"clientId":"([^"]+)"', html)
        if not match:
            raise SystemExit(f"{path} did not include IGDMqttWebDeviceID")
        self.direct_device_id = match.group(1)
        return match.group(1)

    def direct_bundles(self, thread_fbid: str, directory: str, modules: list[str]) -> dict[str, Any]:
        """Saves a thread page's scripts (and those of modules the web client bootloads, such as a dialog's) to
        `directory`, so operation names, variables and payload shapes can be searched offline without loading the
        page again. Prints the Direct operations found and their doc ids."""
        os.makedirs(directory, exist_ok=True)
        self.direct_page(f"/direct/t/{urllib.parse.quote(thread_fbid)}/")
        sources = list(self.direct_sources)
        if modules:
            before = len(self.bootload_sources)
            self.bootload_doc_ids(modules)
            sources += self.bootload_sources[before:]
        for index, source in enumerate(sources):
            with open(os.path.join(directory, f"{index:03d}.js"), "w", encoding="utf-8") as handle:
                handle.write(source)
        operations = {name: doc for name, doc in sorted(self.doc_ids.items()) if name.startswith(("IGD", "useIGD", "IGDirect"))}
        return {"scripts": len(sources), "directory": directory, "operations": operations}

    def direct_doc_id(self, operation: str, page_path: str) -> str:
        if operation not in self.doc_ids or not any(f'__d("{operation}.graphql"' in source for source in self.direct_sources):
            self.direct_page(page_path)
        if doc_id := self.doc_ids.get(operation):
            return doc_id
        raise SystemExit(f"Could not discover doc ID for {operation} from {page_path}")

    def direct_live(self, seconds: float, doc_id: str | None = None) -> dict[str, Any]:
        """Listens for Direct changes the way the web client does: gateway.instagram.com/ws/lightspeed with the
        page's cookies, then a sync request from the inbox's iris_inactive_subscription_uq_seq_id for
        IGDSlideDeltaProcessorQuery. Prints each delta's type, thread and seq id, never message text."""
        inbox = self.direct_inbox()
        mailbox = (inbox.get("data") or {}).get("get_slide_mailbox_for_iris_subscription") or {}
        seq_id = int(mailbox["iris_inactive_subscription_uq_seq_id"])
        viewer_fbid = mailbox.get("id")
        if not doc_id:
            # The iPhone pages don't carry it; the bootloader's IGDMqttSetupWithSlideMailbox.react scripts do.
            doc_id = self.doc_ids.get("IGDSlideDeltaProcessorQuery") or self.bootload_doc_ids(["IGDMqttSetupWithSlideMailbox.react"]).get("IGDSlideDeltaProcessorQuery")
        if not doc_id:
            raise SystemExit("Could not discover IGDSlideDeltaProcessorQuery")
        state = self._state()
        device_id = self.direct_device_id
        if not (state.actor_id and device_id):
            raise SystemExit("missing actorID or Direct device id")
        query = urllib.parse.urlencode(
            {
                "x-dgw-appid": INSTAGRAM_DGW_APP_ID,
                "x-dgw-appversion": "0",
                "x-dgw-authtype": "6:0",
                "x-dgw-version": "5",
                "x-dgw-uuid": state.actor_id,
                "x-dgw-tier": "prod",
                "x-dgw-deviceid": device_id,
            },
            safe=":",
        )
        cookies = "; ".join(f"{c.name}={c.value}" for c in self.cookie_jar if c.domain.endswith("instagram.com"))
        socket_ = WebSocket(
            f"wss://gateway.instagram.com/ws/lightspeed?{query}",
            {"Origin": BASE_URL, "User-Agent": self.user_agent, "Cookie": cookies, "Cache-Control": "no-cache", "Pragma": "no-cache"},
        )
        request = {
            "app_id": INSTAGRAM_DGW_APP_ID,
            "device_id": device_id,
            "payload": json.dumps(
                {
                    "database": DIRECT_SYNC_DATABASE,
                    "epoch_id": 0,
                    "failure_count": 0,
                    "last_applied_cursor": json.dumps({"seq_id": seq_id}, separators=(",", ":")),
                    "sync_params": json.dumps(
                        {"user_agent": "WMI Web", "snapshot_at_ms": int(time.time() * 1000), "prevalidated_graphql_doc_id": doc_id},
                        separators=(",", ":"),
                    ),
                    "version": -3,
                },
                separators=(",", ":"),
            ),
            "request_id": 1,
            "type": 2,
        }
        socket_.send(dgw_frame(DGW_ESTABLISH, b"{}") + dgw_frame(DGW_DATA, (0x8000).to_bytes(2, "little") + json.dumps(request, separators=(",", ":")).encode()))
        events: list[dict[str, Any]] = [{"connected": True, "seq_id": seq_id}]
        print(json.dumps(events[0]), flush=True)
        deadline = time.time() + seconds
        next_ping = time.time() + 10
        socket_.sock.settimeout(1)
        while time.time() < deadline:
            if time.time() >= next_ping:
                socket_.send(bytes([DGW_PING]))
                next_ping = time.time() + 10
            try:
                message = socket_.receive()
            except (socket.timeout, TimeoutError):
                continue
            for kind, _, payload in dgw_frames(message):
                if kind == DGW_DATA:
                    ack = int.from_bytes(payload[:2], "little")
                    if ack & 0x8000:
                        socket_.send(dgw_frame(DGW_ACK, (ack & 0x7FFF).to_bytes(2, "little")))
                    body = json.loads(payload[2:])
                    if "payload" not in body:
                        event = {"data": {k: v for k, v in body.items() if k != "payload"}}
                    else:
                        deltas, newest = direct_sync_deltas(base64.b64decode(body["payload"]))
                        event = {
                            "request_id": body.get("request_id"),
                            "seq_id": newest,
                            "deltas": [
                                {
                                    "type": delta.get("__typename"),
                                    "thread_fbid": delta.get("thread_fbid") or (delta.get("message") or {}).get("thread_fbid"),
                                    "uq_seq_id": delta.get("uq_seq_id"),
                                    "from_viewer": (delta.get("message") or {}).get("sender_fbid") == viewer_fbid if delta.get("message") else None,
                                }
                                for delta in deltas
                            ],
                        }
                elif kind == DGW_PONG:
                    continue
                else:
                    event = {"frame": kind, "payload": payload[:200].decode(errors="replace")}
                events.append(event)
                print(json.dumps(event), flush=True)
        return {"events": len(events)}

    def direct_graphql(self, operation: str, page_path: str, root_field: str, variables: dict[str, Any]) -> dict[str, Any]:
        doc_id = self.direct_doc_id(operation, page_path)
        # Providers Instagram has added since, with the web client's own values, as the app sends them.
        providers = relay_providers(self.direct_sources)
        for name in query_providers(self.direct_sources, operation):
            key = f"__relay_internal__pv__{name}relayprovider"
            if key not in self.DIRECT_PROVIDED_VARIABLES:
                if name not in providers:
                    raise SystemExit(f"{operation}: no definition for provider {name}")
                variables = {**variables, key: provider_value(page_objects(self._state().html), *providers[name])}
                print(f"{operation} takes new provider {name}: {variables[key]}", file=sys.stderr)
        result = self.graphql_post(doc_id, variables, friendly_name=operation, root_field_name=root_field)
        if result.get("errors"):
            raise SystemExit(f"{operation} failed: {json.dumps(result['errors'])[:800]}")
        return result

    def direct_inbox(self, pages: int = 1) -> dict[str, Any]:
        """The primary inbox's newest threads (15 on the first page, then 20 per extra page), with each
        thread's latest message and read receipts."""
        device_id = self.direct_device_id or self.direct_page("/direct/inbox/")
        variables = {"device_id_for_iris_subscription": device_id, **self.DIRECT_PROVIDED_VARIABLES}
        result = self.direct_graphql("PolarisDirectInboxMobileQuery", "/direct/inbox/", "get_slide_mailbox_for_iris_subscription", variables)
        mailbox = result["data"]["get_slide_mailbox_for_iris_subscription"]
        if mailbox is None:
            raise SystemExit("Direct inbox returned no mailbox (wrong device id?)")
        connection = mailbox["threads_by_folder"]
        for _ in range(pages - 1):
            if not connection["page_info"]["has_next_page"]:
                break
            page = self.direct_graphql(
                "IGDThreadListOffMsysPaginationQuery",
                "/direct/inbox/",
                "fetch__SlideMailbox",
                {
                    "id": mailbox["id"],
                    "count": 20,
                    "cursor": connection["page_info"]["end_cursor"],
                    "folder": "INBOX",
                    "newer_than_timestamp_ms": None,
                    **self.DIRECT_PROVIDED_VARIABLES,
                },
            )["data"]["fetch__SlideMailbox"]["threads_by_folder"]
            connection = {"edges": connection["edges"] + page["edges"], "page_info": page["page_info"]}
        mailbox["threads_by_folder"] = connection
        return result

    def direct_thread(self, thread_fbid: str, cursor: str | None = None) -> dict[str, Any]:
        """One thread with its newest 20 messages (newest first), or the 20 before `cursor`, which is
        `slide_messages.page_info.end_cursor` of the previous page."""
        page_path = f"/direct/t/{urllib.parse.quote(thread_fbid)}/"
        if cursor is None:
            return self.direct_graphql(
                "IGDThreadDetailQuery",
                page_path,
                "get_slide_thread_nullable",
                {"thread_fbid": thread_fbid, "min_uq_seq_id": None, **self.DIRECT_PROVIDED_VARIABLES},
            )
        return self.direct_graphql(
            "IGDMessageListOffMsysQuery",
            page_path,
            "fetch__SlideThread",
            {
                "id": thread_fbid,
                "after": cursor,
                "before": None,
                "first": 20,
                "last": None,
                "newer_than_message_id": None,
                "older_than_message_id": None,
                **self.DIRECT_PROVIDED_VARIABLES,
            },
        )

    def direct_receipts(self, thread_fbid: str) -> dict[str, Any]:
        """Who has read how far: each participant's `slide_read_receipts` watermark, and whether the viewer's
        newest messages are at or before someone else's. No ids or text, only times and flags."""
        thread = self.direct_thread(thread_fbid)["data"]["get_slide_thread_nullable"]["as_ig_direct_thread"]
        viewer = (thread.get("viewer") or {}).get("interop_messaging_user_fbid")
        receipts = thread.get("slide_read_receipts") or []
        others = [int(r.get("watermark_timestamp_ms") or 0) for r in receipts if r.get("participant_fbid") != viewer]
        seen_until = max(others, default=0)
        own = [m for m in (thread.get("slide_messages") or {}).get("edges", []) if m["node"].get("sender_fbid") == viewer]
        return {
            "is_group": thread.get("is_group"),
            "receipts": [
                {"is_viewer": r.get("participant_fbid") == viewer, "watermark_timestamp_ms": r.get("watermark_timestamp_ms")}
                for r in receipts
            ],
            "own_messages": [
                {"timestamp_ms": m["node"].get("timestamp_ms"), "seen": int(m["node"].get("timestamp_ms") or 0) <= seen_until}
                for m in own[:5]
            ],
        }

    def direct_seen(self, thread_fbid: str, message_id: str) -> dict[str, Any]:
        """Marks the viewer's read receipt at `message_id`. The mutation takes the legacy `thread_id`
        (`340282366841710...`), so the thread is loaded first to find it."""
        thread = self.direct_thread(thread_fbid)["data"]["get_slide_thread_nullable"]["as_ig_direct_thread"]
        result = self.direct_graphql(
            "useIGDMarkThreadAsReadMutation",
            f"/direct/t/{urllib.parse.quote(thread_fbid)}/",
            "xig_direct_item_seen_mutation_with_slide_messaging_response",
            {"data": {"item_id": "", "message_id": message_id}, "metadata": {"ig_thread_igid": thread["thread_id"]}},
        )
        if not (result.get("data") or {}).get("xig_direct_item_seen_mutation_with_slide_messaging_response"):
            raise SystemExit(f"direct seen was not applied: {json.dumps(result)[:500]}")
        return result

    def direct_react(self, thread_fbid: str, message_id: str, emoji: str, remove: bool = False) -> dict[str, Any]:
        """Sets (or with `remove`, deletes) the viewer's reaction on a message. Instagram keeps one reaction per
        person per message, so a new emoji replaces the previous one. Notifies the message's sender."""
        result = self.direct_graphql(
            "IGDirectReactionSendMutation",
            f"/direct/t/{urllib.parse.quote(thread_fbid)}/",
            "xig_direct_reaction_send_with_slide_messaging_response",
            {
                "input": {
                    "emoji": emoji,
                    "item_id": "",
                    "message_id": message_id,
                    "reaction_status": "deleted" if remove else "created",
                    "thread_id": thread_fbid,
                }
            },
        )
        if not (result.get("data") or {}).get("xig_direct_reaction_send_with_slide_messaging_response"):
            raise SystemExit(f"direct reaction was not applied: {json.dumps(result)[:500]}")
        return result

    def direct_send_text(self, thread_fbid: str, text: str, reply_to_message_id: str | None = None) -> dict[str, Any]:
        """Sends a text message to an existing thread. Sends a real DM."""
        result = self.direct_graphql(
            "IGDirectTextSendMutation",
            f"/direct/t/{urllib.parse.quote(thread_fbid)}/",
            "xig_direct_text_send_with_slide_messaging_response",
            {
                # The web client's variables (observed 2026-11-20): without `replied_to_client_context`, `sampled`
                # and `send_attribution` the send fails with field_exception (1675030).
                "ig_thread_igid": thread_fbid,
                "offline_threading_id": offline_threading_id(),
                "recipient_igids": None,
                "replied_to_client_context": None,
                "replied_to_item_id": None,
                "reply_to_message_id": reply_to_message_id,
                "sampled": None,
                "text": {"sensitive_string_value": text},
                "mentions": [],
                "mentioned_user_ids": [],
                "commands": None,
                "forwarded_from_thread_id": None,
                "is_forwarded_from_own_message": None,
                "send_attribution": "igd_web_chat_tab:in_thread",
            },
        )
        if not (result.get("data") or {}).get("xig_direct_text_send_with_slide_messaging_response"):
            raise SystemExit(f"direct send was not applied: {json.dumps(result)[:500]}")
        return result

    def bootload_doc_ids(self, modules: list[str]) -> dict[str, str]:
        """Doc IDs from modules the web client loads on demand, such as a dialog's mutation. The bootloader
        endpoint answers a GET with error 1357004; a POST with the page's ajax fields in the body returns the
        modules' script URLs (observed 2026-11-07)."""
        self._ensure_bootstrapped()
        state = self._state()
        fields = {"__a": "1", "__user": state.page_user_id or "0", "__comet_req": "7", "__req": request_id(self.request_count), "dpr": "3"}
        for key, value in {"__rev": state.revision, "__spin_r": state.revision, "__hs": state.haste_session, "__hsi": state.hsi, "lsd": state.lsd, "fb_dtsg": state.fb_dtsg}.items():
            if value:
                fields[key] = value
        if state.csrf_token:
            fields["jazoest"] = jazoest(state.csrf_token)
        self.request_count += 1
        text = self.request_text(
            "POST",
            BASE_URL + "/ajax/bootloader-endpoint/?" + urllib.parse.urlencode({"modules": ",".join(modules)}),
            headers={**self.web_headers(), "Content-Type": "application/x-www-form-urlencoded"},
            body=urllib.parse.urlencode(fields).encode(),
        )
        doc_ids: dict[str, str] = {}
        for url in sorted({u.replace("\\/", "/") for u in re.findall(r'https:\\?/\\?/[^"]+?\.js[^"]*', text)}):
            try:
                source = self.request_text("GET", url, headers=self._base_asset_headers())
            except InstagramHTTPError:
                continue
            doc_ids.update(parse_doc_ids(source))
            self.bootload_sources.append(source)
        self.doc_ids.update(doc_ids)
        self._save_cache()
        return doc_ids

    def direct_thread_info(self, thread_fbid: str) -> dict[str, Any]:
        return self.direct_thread(thread_fbid)["data"]["get_slide_thread_nullable"]["as_ig_direct_thread"]

    def guard_participant(self, thread: dict[str, Any], expected: str) -> None:
        """Stops unless the thread's title or one of its other members' names contains `expected`, so a
        mutation only reaches the thread agreed for testing."""
        names = [thread.get("thread_title") or ""]
        for user in thread.get("usersWithoutViewer") or thread.get("users") or []:
            names += [user.get("username") or "", user.get("full_name") or ""]
        if not any(expected.lower() in name.lower() for name in names if name):
            raise SystemExit("Thread does not match --expect-participant; nothing sent.")

    def direct_forward(self, target_thread_fbid: str, source_thread_fbid: str, message_id: str) -> dict[str, Any]:
        """Forwards a message the way the web client's Forward menu item does (useIGDForwardMessageViaIGDMAPIOffMsys):
        text is sent again with the source thread as `forwarded_from_thread_id`; a single photo or video goes
        through IGDMediaForwardPublisherMutation with its `attachment_fbid`; anything else (voice clips, shares)
        through the REST broadcast forward, which takes the legacy thread ids."""
        source = self.direct_thread_info(source_thread_fbid)
        viewer = (source.get("viewer") or {}).get("interop_messaging_user_fbid")
        node = next((e["node"] for e in source["slide_messages"]["edges"] if message_id in (e["node"].get("message_id"), e["node"].get("id"))), None)
        if node is None:
            raise SystemExit("Message not among the source thread's newest 20.")
        own = node.get("sender_fbid") == viewer
        content = node.get("content") or {}
        typename = content.get("__typename")
        page_path = f"/direct/t/{urllib.parse.quote(target_thread_fbid)}/"
        if typename == "SlideMessageText":
            result = self.direct_graphql(
                "IGDirectTextSendMutation",
                page_path,
                "xig_direct_text_send_with_slide_messaging_response",
                {
                    "ig_thread_igid": target_thread_fbid,
                    "offline_threading_id": offline_threading_id(),
                    "recipient_igids": None,
                    "replied_to_client_context": None,
                    "replied_to_item_id": None,
                    "reply_to_message_id": None,
                    "sampled": None,
                    "mentions": [],
                    "mentioned_user_ids": [],
                    "commands": None,
                    "forwarded_from_thread_id": source_thread_fbid,
                    "is_forwarded_from_own_message": own,
                    "send_attribution": "igd_web_chat_tab:in_thread",
                    "text": {"sensitive_string_value": node.get("text_body") or ""},
                },
            )
            return {"path": "text", "own": own, "result": result}
        attachments = content.get("attachments") or content.get("videos") or content.get("audio_attachments") or []
        if typename in ("SlideMessageImageContent", "SlideMessageVideosContent", "SlideMessageAudiosContent") and len(attachments) == 1:
            result = self.direct_graphql(
                "IGDMediaForwardPublisherMutation",
                page_path,
                "xig_direct_media_send_with_slide_messaging_response",
                {
                    "attachment_fbid": attachments[0].get("attachment_fbid"),
                    "forwarded_from_thread_id": source_thread_fbid,
                    "forwarded_from_thread_item_id": node.get("id"),
                    "is_forwarded_from_own_message": own,
                    "offline_threading_id": offline_threading_id(),
                    "recipient_users": None,
                    "thread_id": target_thread_fbid,
                },
            )
            return {"path": "media", "own": own, "result": result}
        target = self.direct_thread_info(target_thread_fbid)
        client_context = offline_threading_id()
        fields = {
            "action": "forward_item",
            "client_context": client_context,
            "forwarded_from_thread_id": source["thread_id"],
            "forwarded_from_thread_item_id": node.get("id"),
            "item_type": "generic_xma",
            "mutation_token": client_context,
            "send_attribution": "thread_view",
            "thread_id": target["thread_id"],
        }
        result = self.request_json_with_refresh(
            "POST",
            BASE_URL + "/api/v1/direct_v2/threads/broadcast/forward/",
            headers={**self.web_headers(), "Content-Type": "application/x-www-form-urlencoded"},
            body=urllib.parse.urlencode(fields).encode(),
        )
        return {"path": "broadcast", "own": own, "typename": typename, "result": result}

    def upload_voice_clip(self, path: str, duration: float, levels: list[float]) -> str:
        """Uploads an Ogg Opus voice clip as the desktop web composer does (WmiStartRuploadAndGetMercuryFallback):
        a POST of the file to rupload's `messenger_audio` consumer with `audio_type: fb_voice_message` and the
        waveform as 64 levels of 0-100 with `sampling_freq` levels per second. Returns the attachment fbid."""
        with open(path, "rb") as handle:
            data = handle.read()
        thread_viewer = self.viewer_fbid()
        name = f"audioclip-{int(time.time() * 1000)}-{round(duration * 1000)}.ogg"
        headers = {
            "User-Agent": self.user_agent,
            "Accept": "*/*",
            "Origin": BASE_URL,
            "Referer": BASE_URL + "/",
            "X-Entity-Name": name,
            "X-Entity-Type": "audio/ogg",
            "X-Entity-Length": str(len(data)),
            "Offset": "0",
            "ig-u-ds-user-id": thread_viewer,
            "audio_type": "fb_voice_message",
            "waveform_data": json.dumps({"amplitudes": [round(level, 3) for level in levels], "sampling_freq": round(len(levels) / duration)}, separators=(",", ":")),
            "Content-Type": "audio/ogg",
        }
        text = self.request_text("POST", f"https://rupload.instagram.com/messenger_audio/{uuid.uuid4()}", headers=headers, body=data)
        response = json.loads(text.removeprefix("for (;;);"))
        media_id = response.get("media_id_str") or response.get("media_id")
        if media_id is None:
            raise SystemExit(f"voice upload returned no media id: {text[:300]}")
        return str(media_id)

    def viewer_fbid(self) -> str:
        if not getattr(self, "_viewer_fbid", None):
            inbox = self.direct_inbox()["data"]["get_slide_mailbox_for_iris_subscription"]["threads_by_folder"]["edges"]
            self._viewer_fbid = inbox[0]["node"]["as_ig_direct_thread"]["viewer"]["interop_messaging_user_fbid"]
        return self._viewer_fbid

    def direct_send_voice(self, thread_fbid: str, path: str, duration: float, levels: list[float]) -> dict[str, Any]:
        """Sends a voice clip: the upload, then IGDirectMediaSendMutation with its fbid (IGDMAPISendVoiceClip)."""
        attachment_fbid = self.upload_voice_clip(path, duration, levels)
        result = self.direct_graphql(
            "IGDirectMediaSendMutation",
            f"/direct/t/{urllib.parse.quote(thread_fbid)}/",
            "xig_direct_media_send_with_slide_messaging_response",
            {
                "attachment_fbid": attachment_fbid,
                "forwarded_from_thread_id": None,
                "is_forwarded_from_own_message": None,
                "offline_threading_id": offline_threading_id(),
                "reply_to_message_id": None,
                "thread_id": thread_fbid,
            },
        )
        return {"attachment_fbid": attachment_fbid, "result": result}

    def upload_media(self, path: str, kind: str) -> str:
        """Uploads a photo or video as the web composer does (WmiStartRuploadAndGetMercuryFallback): the file POSTed
        to rupload's `messenger_image` or `messenger_video` consumer with `image_type`/`video_type: FILE_ATTACHMENT`
        and `ig-u-ds-user-id`. Returns the attachment fbid for IGDirectMediaSendMutation."""
        consumer, param_key = {"image": ("messenger_image", "image_type"), "video": ("messenger_video", "video_type")}[kind]
        with open(path, "rb") as handle:
            data = handle.read()
        mime = {".jpg": "image/jpeg", ".jpeg": "image/jpeg", ".png": "image/png", ".mp4": "video/mp4", ".mov": "video/quicktime"}[os.path.splitext(path)[1].lower()]
        headers = {
            "User-Agent": self.user_agent,
            "Accept": "*/*",
            "Origin": BASE_URL,
            "Referer": BASE_URL + "/",
            "X-Entity-Name": os.path.basename(path),
            "X-Entity-Type": mime,
            "X-Entity-Length": str(len(data)),
            "Offset": "0",
            "ig-u-ds-user-id": self.viewer_fbid(),
            param_key: "FILE_ATTACHMENT",
            "Content-Type": mime,
        }
        text = self.request_text("POST", f"https://rupload.instagram.com/{consumer}/{uuid.uuid4()}", headers=headers, body=data)
        response = json.loads(text.removeprefix("for (;;);"))
        media_id = response.get("media_id_str") or response.get("media_id")
        if media_id is None:
            raise SystemExit(f"{kind} upload returned no media id: {text[:300]}")
        return str(media_id)

    def direct_send_media(self, thread_fbid: str, path: str, kind: str, reply_to_message_id: str | None = None) -> dict[str, Any]:
        """Sends one photo or video (IGDMAPISendMediaMessage): the upload, then IGDirectMediaSendMutation with its
        fbid. The web composer sends each file as its own message, and text separately."""
        attachment_fbid = self.upload_media(path, kind)
        result = self.direct_graphql(
            "IGDirectMediaSendMutation",
            f"/direct/t/{urllib.parse.quote(thread_fbid)}/",
            "xig_direct_media_send_with_slide_messaging_response",
            {
                "attachment_fbid": attachment_fbid,
                "forwarded_from_thread_id": None,
                "is_forwarded_from_own_message": None,
                "offline_threading_id": offline_threading_id(),
                "reply_to_message_id": reply_to_message_id,
                "thread_id": thread_fbid,
            },
        )
        return {"attachment_fbid": attachment_fbid, "result": result}

    def direct_edit(self, thread_fbid: str, message_id: str, text: str) -> dict[str, Any]:
        """Edits one of the viewer's text messages (IGDMAPIEditMessage → IGDirectEditMessageMutation). The web client
        offers it for 15 minutes after sending (getIsMessageTimeBelowEditThresholdOffMsys: 900 s)."""
        result = self.direct_graphql(
            "IGDirectEditMessageMutation",
            f"/direct/t/{urllib.parse.quote(thread_fbid)}/",
            "direct_edit_message_with_slide_messaging_response",
            {
                "body": {"sensitive_string_value": text},
                "offline_threading_id": offline_threading_id(),
                "target_message_id": message_id,
                "thread_id": thread_fbid,
            },
        )
        if not (result.get("data") or {}).get("direct_edit_message_with_slide_messaging_response"):
            raise SystemExit(f"edit was not applied: {json.dumps(result)[:500]}")
        return result

    def direct_mute(self, thread_fbid: str, seconds: int) -> dict[str, Any]:
        """Mutes a thread's notifications (IGDInboxInfoMuteToggleOffMsysMutation): `mute_seconds` -1 for always,
        0 to unmute, or 3600/28800/86400. Answers the thread's `is_muted` and `mute_until`."""
        result = self.direct_graphql(
            "IGDInboxInfoMuteToggleOffMsysMutation",
            f"/direct/t/{urllib.parse.quote(thread_fbid)}/",
            "xig_direct_mute_thread_with_fbid",
            {"mute_seconds": seconds, "offline_threading_id": offline_threading_id(), "thread_fbid": thread_fbid},
        )
        if not (result.get("data") or {}).get("xig_direct_mute_thread_with_fbid"):
            raise SystemExit(f"mute was not applied: {json.dumps(result)[:500]}")
        return result

    def direct_message_state(self, thread_fbid: str, message_id: str) -> dict[str, Any]:
        """One of the newest 20 messages' edit state, without its text: whether it is still there, how many edits it
        has, and the thread's mute state from the inbox."""
        thread = self.direct_thread_info(thread_fbid)
        node = next((e["node"] for e in thread["slide_messages"]["edges"] if message_id in (e["node"].get("message_id"), e["node"].get("id"))), None)
        if node is None:
            return {"present": False}
        return {
            "present": True,
            "content_type": node.get("content_type"),
            "edits": len(node.get("slide_edit_history") or []),
            "edit_history_fields": sorted({key for edit in node.get("slide_edit_history") or [] for key in edit}),
            "content_typename": (node.get("content") or {}).get("__typename"),
        }

    def direct_unsend(self, thread_fbid: str, message_id: str) -> dict[str, Any]:
        """Unsends one of the viewer's messages (IGDMessageUnsendDialogOffMsysMutation, loaded on demand with
        the unsend dialog). It takes the legacy `thread_id`."""
        if "IGDMessageUnsendDialogOffMsysMutation" not in self.doc_ids:
            self.bootload_doc_ids(["IGDMessageUnsendDialogOffMsys.react"])
        thread = self.direct_thread_info(thread_fbid)
        doc_id = self.doc_ids.get("IGDMessageUnsendDialogOffMsysMutation")
        if doc_id is None:
            raise SystemExit("Could not discover IGDMessageUnsendDialogOffMsysMutation")
        result = self.graphql_post(
            doc_id,
            {"message_id": message_id, "send_data": {"thread_id": thread["thread_id"]}},
            friendly_name="IGDMessageUnsendDialogOffMsysMutation",
            root_field_name="direct_unsend_message",
        )
        if result.get("errors"):
            raise SystemExit(f"unsend failed: {json.dumps(result['errors'])[:500]}")
        return result

    def story_viewers(self, media_id: str, max_id: str | None = None) -> dict[str, Any]:
        """Who viewed one of the viewer's own stories, as the web client lists them (PolarisInstapi.apiPost in the
        bundle that defines fetchReelsViewers): POST /api/v1/media/<pk>/list_reel_media_viewer/ with
        include_blacklist_sample, and max_id = the last page's next_max_id. Each viewer is {user, has_liked}."""
        self._ensure_bootstrapped()
        fields = {"include_blacklist_sample": "true"}
        if max_id:
            fields["max_id"] = max_id
        return self.request_json_with_refresh(
            "POST",
            BASE_URL + f"/api/v1/media/{media_id}/list_reel_media_viewer/",
            headers={**self.web_headers(), "Content-Type": "application/x-www-form-urlencoded"},
            body=urllib.parse.urlencode(fields).encode(),
        )

    def rest_stories_tray(self) -> dict[str, Any]:
        self._ensure_bootstrapped()
        state = self._state()
        fields = {}
        if state.csrf_token:
            fields["_csrftoken"] = state.csrf_token
            fields["jazoest"] = jazoest(state.csrf_token)
        return self.request_json_with_refresh(
            "POST",
            BASE_URL + "/api/v1/feed/reels_tray/",
            headers={**self.web_headers(), "Content-Type": "application/x-www-form-urlencoded"},
            body=urllib.parse.urlencode(fields).encode(),
        )

    def homepage_tray(self) -> dict[str, Any]:
        """The app's story tray path: the homepage's preloaded PolarisViewer and xdt_api__v1__feed__reels_tray,
        checked the way instagramHomepageTray checks them. Reports which check fails instead of the tray contents."""
        html = self.request_text("GET", BASE_URL + "/", headers=self._base_page_headers())
        objects = page_objects(html)
        viewer = next((v for v in map(find_polaris_viewer, objects) if v is not None), None)
        tray = next((t for t in map(find_reels_tray, objects) if t is not None), None)
        items = (tray or {}).get("tray") or []
        invalid = [
            {
                "id_numeric": str(item.get("id", "")).isdigit(),
                "user_pk": bool(int((item.get("user") or {}).get("pk") or 0)),
                "username_valid": bool(re.fullmatch(r"[A-Za-z0-9._]+", (item.get("user") or {}).get("username") or "")),
                "keys": sorted(item.keys())[:40],
                "user_keys": sorted((item.get("user") or {}).keys()),
            }
            for item in items
            if not (
                str(item.get("id", "")).isdigit()
                and int((item.get("user") or {}).get("pk") or 0) > 0
                and re.fullmatch(r"[A-Za-z0-9._]+", (item.get("user") or {}).get("username") or "")
            )
        ]
        return {
            "html_bytes": len(html),
            "sjs_objects": len(objects),
            "logged_out": any(contains_logged_out(o) for o in objects),
            "viewer_found": viewer is not None,
            "viewer_matches_account": viewer is not None and str(viewer.get("pk") or viewer.get("id")) == str(self.credentials.get("dsUserId")),
            # The app takes the signed-in account's avatar from here (ownStoryActor); CDN URLs are signed and expire (oe=).
            "viewer_profile_pic": profile_pic_freshness((viewer or {}).get("profile_pic_url"), user_agent=self.user_agent),
            "tray_found": tray is not None,
            "tray_keys": sorted(tray.keys()) if tray else None,
            "tray_items": len(items),
            "invalid_items": invalid,
            # The app builds the story bar from these alone and loads /stories/<username>/ only when a story opens.
            "bar_fields": [
                {
                    "latest_reel_media": type(item.get("latest_reel_media")).__name__,
                    "seen": type(item.get("seen")).__name__,
                    "media_count": item.get("media_count"),
                    "is_seen": bool(item.get("seen")) and (item.get("seen") or 0) >= (item.get("latest_reel_media") or 0),
                }
                for item in items
            ],
        }

    def current_user(self) -> dict[str, Any]:
        response = self.rest_direct_inbox()
        viewer = response.get("viewer") or {}
        if not viewer.get("username") or not (viewer.get("pk") or viewer.get("id")):
            raise SystemExit("Instagram inbox did not include the signed-in viewer identity")
        return {"status": response.get("status"), "viewer": viewer}

    def rest_profile_by_username(self, username: str) -> dict[str, Any]:
        self._ensure_bootstrapped()
        username = username.strip().lstrip("@")
        params = urllib.parse.urlencode({"username": username})
        return self.request_json_with_refresh(
            "GET",
            BASE_URL + "/api/v1/users/web_profile_info/?" + params,
            headers=self.web_headers(),
        )

    def rest_media_info(self, shortcode: str) -> dict[str, Any]:
        """A post as chats draw it (`post-preview`): `/api/v1/media/<id>/info/`, the id decoded from the shortcode."""
        self._ensure_bootstrapped()
        return self.request_json_with_refresh(
            "GET",
            BASE_URL + f"/api/v1/media/{media_id_from_shortcode(shortcode)}/info/",
            headers=self.web_headers(),
        )

    def rest_search_users(self, query: str) -> dict[str, Any]:
        self._ensure_bootstrapped()
        query = query.strip()
        if not query:
            return {"status": "ok", "query": query, "users": []}
        params = urllib.parse.urlencode(
            {
                "context": "blended",
                "query": query,
                "rank_token": "0.0",
                "include_reel": "false",
            }
        )
        response = self.request_json_with_refresh(
            "GET",
            BASE_URL + "/web/search/topsearch/?" + params,
            headers=self.web_headers(),
        )
        return {
            "status": response.get("status"),
            "query": query,
            "users": [summarize_instagram_user(item.get("user", {})) for item in response.get("users", [])],
            "raw": response,
        }

    def story_seen(
        self,
        reel_id: str,
        media_id: str,
        owner_id: str,
        taken_at: int,
        seen_at: int | None,
        username: str | None,
    ) -> dict[str, Any]:
        if username:
            self.story_page(username)
        variables = {
            "reelId": reel_id,
            "reelMediaId": media_id,
            "reelMediaOwnerId": owner_id,
            "reelMediaTakenAt": taken_at,
            "viewSeenAt": seen_at or int(time.time()),
        }
        response = self.graphql_post(
            self.doc_id("story-seen"),
            variables,
            friendly_name=OPERATION_NAMES["story-seen"],
        )
        # The server answers HTTP 200 with a null root field when it ignores the mutation.
        if not (response.get("data") or {}).get("xdt_mark_story_reel_seen"):
            raise SystemExit(f"story-seen was not applied: {json.dumps(response)[:600]}")
        return response

    def force_story_seen(self, story_owner_id: str, username: str | None) -> dict[str, Any]:
        if username:
            self.story_page(username)
        return self.graphql_post(
            self.doc_id("force-story-seen"),
            {"storyOwnerId": story_owner_id},
            endpoint="/graphql/query",
        )

    def set_media_liked(self, media_id: str, liked: bool, tracking_token: str | None, container_module: str) -> dict[str, Any]:
        command_name = "like-media" if liked else "unlike-media"
        input_data = {"media_id": media_id}
        if liked:
            input_data["container_module"] = container_module
        if tracking_token:
            input_data["tracking_token"] = tracking_token
        return self.graphql_post(
            self.doc_id(command_name),
            {"input": input_data},
            friendly_name=OPERATION_NAMES[command_name],
            root_field_name="xig_media_like" if liked else "xig_media_unlike",
            endpoint="/graphql/query",
        )

    def set_story_liked(self, media_id: str, liked: bool, username: str | None) -> dict[str, Any]:
        if username:
            self.story_page(username)
        command_name = "like-story" if liked else "unlike-story"
        return self.graphql_post(
            self.doc_id(command_name),
            {"input": {"media_id": media_id}},
            friendly_name=OPERATION_NAMES[command_name],
            root_field_name="xig_send_story_like" if liked else "xig_unsend_story_like",
            endpoint="/graphql/query",
        )

    def set_user_followed(self, user_id: str, follow: bool) -> dict[str, Any]:
        command_name = "follow" if follow else "unfollow"
        variables = {"target_user_id": user_id}
        if follow:
            variables["data"] = {"include_follow_friction_check": True}
        return self.graphql_post(
            self.doc_id(command_name),
            variables,
            friendly_name=OPERATION_NAMES[command_name],
            root_field_name="xdt_create_friendship" if follow else "xdt_destroy_friendship",
            endpoint="/graphql/query",
        )

    def rest_story_mention_search(self, query: str) -> dict[str, Any]:
        result = self.rest_search_users(query)
        return {
            "status": result.get("status"),
            "query": result.get("query"),
            "users": result.get("users", []),
            "raw": result.get("raw"),
        }

    def upload_story_image(
        self,
        image_path: str,
        width: int,
        height: int,
        caption: str,
        reel_mentions: list[dict[str, Any]] | None = None,
        close_friends: bool = False,
    ) -> dict[str, Any]:
        self._ensure_bootstrapped()
        with open(image_path, "rb") as handle:
            image_bytes = handle.read()
        upload_id = str(int(time.time() * 1000))
        entity_name = f"fb_uploader_{upload_id}"
        rupload_params = {
            "media_type": 1,
            "upload_id": upload_id,
            "upload_media_height": height,
            "upload_media_width": width,
        }
        upload_headers = self.rupload_headers(
            entity_name=entity_name,
            entity_type="image/jpeg",
            entity_length=len(image_bytes),
            rupload_params=rupload_params,
        )
        upload_response = self.request_json_with_refresh(
            "POST",
            f"https://i.instagram.com/rupload_igphoto/{entity_name}",
            headers=upload_headers,
            body=image_bytes,
        )

        configure_fields = {
            "caption": caption,
            "configure_mode": "1",
            "share_to_facebook": "",
            "share_to_fb_destination_id": "",
            "share_to_fb_destination_type": "USER",
            "upload_id": upload_id,
        }
        if reel_mentions:
            configure_fields["include_e2ee_mentioned_user_list"] = "1"
            configure_fields["reel_mentions"] = json.dumps(reel_mentions, separators=(",", ":"))
        if close_friends:
            configure_fields["audience"] = "besties"
        state = self._state()
        if state.csrf_token:
            configure_fields["jazoest"] = jazoest(state.csrf_token)
        configure_response = self.request_json_with_refresh(
            "POST",
            BASE_URL + "/api/v1/media/configure_to_story/",
            headers={**self.web_headers(), "Content-Type": "application/x-www-form-urlencoded"},
            body=urllib.parse.urlencode(configure_fields).encode(),
        )
        return {
            "upload_id": upload_id,
            "entity_name": entity_name,
            "upload": upload_response,
            "configure": configure_response,
        }

    def delete_story(self, media_id: str, is_video: bool) -> dict[str, Any]:
        # The web Relay delete mutation returns a "Not Logged In" error payload; the mobile REST
        # endpoint accepts the session as an IGT bearer token instead of cookies.
        user_id = cookie_value(self.cookie_jar, "ds_user_id")
        session_id = cookie_value(self.cookie_jar, "sessionid")
        if not user_id or not session_id:
            raise SystemExit("delete-story requires ds_user_id and sessionid credentials")
        full_media_id = media_id if "_" in media_id else f"{media_id}_{user_id}"
        token = base64.b64encode(
            json.dumps({"ds_user_id": user_id, "sessionid": session_id}, separators=(",", ":")).encode()
        ).decode()
        media_type = "VIDEO" if is_video else "PHOTO"
        return self.request_json(
            "POST",
            f"https://i.instagram.com/api/v1/media/{full_media_id}/delete/?media_type={media_type}",
            headers={
                "Authorization": f"Bearer IGT:2:{token}",
                "User-Agent": self.user_agent,
                "X-IG-App-ID": "567067343352427",
                "Content-Type": "application/x-www-form-urlencoded",
            },
            body=urllib.parse.urlencode({"media_id": full_media_id}).encode(),
        )

    def exported_credentials(self) -> dict[str, str]:
        mappings = {
            "sessionId": "sessionid",
            "csrfToken": "csrftoken",
            "dsUserId": "ds_user_id",
            "mid": "mid",
            "rur": "rur",
            "igDid": "ig_did",
        }
        return {
            output_name: value
            for output_name, cookie_name in mappings.items()
            if (value := cookie_value(self.cookie_jar, cookie_name))
        }

    def web_headers(self) -> dict[str, str]:
        state = self._state()
        headers = {
            "User-Agent": self.user_agent,
            "Accept": "*/*",
            "Accept-Language": "en-US,en;q=0.9",
            "Origin": BASE_URL,
            "Referer": BASE_URL + "/",
            "X-ASBD-ID": ASBD_ID,
            "X-IG-App-ID": WEB_APP_ID_MOBILE,
            "X-IG-Max-Touch-Points": "5",
            "X-Web-Session-ID": self.web_session_id,
        }
        if state.csrf_token:
            headers["X-CSRFToken"] = state.csrf_token
        if state.lsd:
            headers["X-FB-LSD"] = state.lsd
        if state.device_id:
            headers["X-Web-Device-Id"] = state.device_id
        if state.machine_id:
            headers["X-Mid"] = state.machine_id
        if self.www_claim:
            headers["X-IG-WWW-Claim"] = self.www_claim
        if state.bloks_version_id:
            headers["X-BLOKS-VERSION-ID"] = state.bloks_version_id
        return headers

    def rupload_headers(
        self,
        entity_name: str,
        entity_type: str,
        entity_length: int,
        rupload_params: dict[str, Any],
    ) -> dict[str, str]:
        headers = self.web_headers()
        headers.pop("X-IG-WWW-Claim", None)
        headers.pop("X-Web-Device-Id", None)
        headers.update(
            {
                "Offset": "0",
                "X-Entity-Length": str(entity_length),
                "X-Entity-Name": entity_name,
                "X-Entity-Type": entity_type,
                "X-Instagram-Rupload-Params": json.dumps(rupload_params, separators=(",", ":")),
                "Content-Type": "application/octet-stream",
                "Content-Length": str(entity_length),
            }
        )
        return headers

    def request_json(
        self,
        method: str,
        url: str,
        headers: dict[str, str],
        body: bytes | None = None,
    ) -> dict[str, Any]:
        text = self.request_text(method, url, headers, body)
        try:
            return json.loads(text)
        except json.JSONDecodeError as exc:
            raise SystemExit(f"Expected JSON from {url}, got {len(text)} bytes: {exc}") from exc

    def request_json_with_refresh(
        self,
        method: str,
        url: str,
        headers: dict[str, str],
        body: bytes | None = None,
    ) -> dict[str, Any]:
        try:
            return self.request_json(method, url, headers, body)
        except InstagramHTTPError as exc:
            if exc.status_code not in {400, 401, 403}:
                raise SystemExit(str(exc)) from exc
            self.refresh_state()
            refreshed_headers = {**headers, **self.web_headers()}
            try:
                return self.request_json(method, url, refreshed_headers, body)
            except InstagramHTTPError as retry_exc:
                raise SystemExit(str(retry_exc)) from retry_exc

    def request_text(
        self,
        method: str,
        url: str,
        headers: dict[str, str],
        body: bytes | None = None,
    ) -> str:
        request = urllib.request.Request(url, data=body, headers=headers, method=method)
        try:
            with self.opener.open(request, timeout=30) as response:
                if response_expires_session(response.headers):
                    raise SystemExit(SESSION_EXPIRED_MESSAGE)
                claim = response.headers.get("x-ig-set-www-claim") or response.headers.get("x-ig-www-claim")
                if claim:
                    self.www_claim = claim
                charset = response.headers.get_content_charset() or "utf-8"
                return response.read().decode(charset, errors="replace")
        except urllib.error.HTTPError as exc:
            body_text = exc.read().decode("utf-8", errors="replace")
            if body_requires_login(body_text):
                raise SystemExit(LOGIN_REQUIRED_MESSAGE) from exc
            raise InstagramHTTPError(exc.code, method, url, body_text) from exc

    def _base_page_headers(self) -> dict[str, str]:
        return {
            "User-Agent": self.user_agent,
            "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
            "Accept-Language": "en-US,en;q=0.9",
        }

    def _base_asset_headers(self) -> dict[str, str]:
        return {
            "User-Agent": self.user_agent,
            "Accept": "*/*",
            "Accept-Language": "en-US,en;q=0.9",
            "Referer": BASE_URL + "/",
        }

    def _seed_cookies(self, credentials: dict[str, Any]) -> None:
        mappings = {
            "sessionid": credentials.get("sessionid") or credentials.get("sessionId"),
            "csrftoken": credentials.get("csrftoken") or credentials.get("csrfToken"),
            "ds_user_id": credentials.get("ds_user_id") or credentials.get("dsUserId"),
            "mid": credentials.get("mid"),
            "rur": credentials.get("rur"),
            "ig_did": credentials.get("ig_did") or credentials.get("igDid"),
        }
        for name, value in mappings.items():
            if value:
                self.cookie_jar.set_cookie(make_cookie(name, str(value)))

    def _ensure_bootstrapped(self) -> None:
        if self.state is None:
            self.bootstrap()

    def _state(self) -> WebState:
        if self.state is None:
            raise RuntimeError("Client is not bootstrapped")
        return self.state

    def _load_cache(self) -> None:
        if not self.cache_path:
            return
        try:
            with open(self.cache_path, "r", encoding="utf-8") as handle:
                raw = json.load(handle)
        except (FileNotFoundError, json.JSONDecodeError, OSError):
            return
        cache = LocalCache(
            expires_at=float(raw.get("expires_at", 0)),
            doc_ids={str(key): str(value) for key, value in raw.get("doc_ids", {}).items()},
            csrf_token=raw.get("csrf_token"),
        )
        if not cache.is_valid:
            return
        self.doc_ids = cache.doc_ids
        self.cached_csrf_token = cache.csrf_token

    def _save_cache(self) -> None:
        if not self.cache_path:
            return
        cache = {
            "expires_at": time.time() + self.cache_ttl_seconds,
            "doc_ids": self.doc_ids,
            "csrf_token": self.cached_csrf_token,
        }
        directory = os.path.dirname(self.cache_path)
        if directory:
            os.makedirs(directory, exist_ok=True)
        with open(self.cache_path, "w", encoding="utf-8") as handle:
            json.dump(cache, handle, indent=2, sort_keys=True)
            handle.write("\n")


def parse_web_state(html: str) -> WebState:
    decoded = unescape(html)
    state = WebState(html=html)

    state.revision = first_match(decoded, r'"rev"\s*:\s*(\d+)')
    state.hsi = first_match(decoded, r'"hsi"\s*:\s*"?([0-9]+)"?')
    state.haste_session = first_match(decoded, r'"haste_session"\s*:\s*"([^"]+)"')
    state.spin_t = first_match(decoded, r'"__spin_t"\s*:\s*(\d+)') or first_match(decoded, r'"spin_t"\s*:\s*(\d+)')
    state.user_id = first_match(decoded, r'"USER_ID"\s*:\s*"([0-9]+)"')
    state.page_user_id = state.user_id
    state.actor_id = first_match(decoded, r'"actorID"\s*:\s*"([0-9]+)"')
    state.lsd = first_match(decoded, r'"LSD"[^\n]*?"token"\s*:\s*"([^"]+)"') or first_match(
        decoded, r'"token"\s*:\s*"([A-Za-z0-9_\-]+)"[^\n]{0,120}"LSD"'
    )
    state.fb_dtsg = first_match(decoded, r'"DTSGInitialData"[^\n]*?"token"\s*:\s*"([^"]*)"')
    state.csrf_token = first_match(decoded, r'"csrf_token"\s*:\s*"([^"]+)"')
    state.device_id = first_match(decoded, r'"device_id"\s*:\s*"([^"]+)"')
    state.machine_id = first_match(decoded, r'"machine_id"\s*:\s*"([^"]+)"')
    state.bloks_version_id = first_match(decoded, r'"WebBloksVersioningID"[^\n]*?"versioningID"\s*:\s*"([^"]+)"')

    return state


def offline_threading_id() -> str:
    """Messenger's client message id: milliseconds since the epoch shifted left 22 bits, plus 22 random bits."""
    return str((int(time.time() * 1000) << 22) | random.getrandbits(22))


def parse_doc_ids(source: str) -> dict[str, str]:
    return {name: doc_id for name, doc_id in OPERATION_RE.findall(source)}


def script_urls(html: str) -> list[str]:
    urls: list[str] = []
    seen: set[str] = set()
    for match in re.finditer(r'<script\b[^>]*\bsrc="([^"]+)"', html):
        url = unescape(match.group(1))
        if url.startswith("data:") or "static.cdninstagram.com" not in url:
            continue
        absolute = urllib.parse.urljoin(BASE_URL + "/", url)
        if absolute not in seen:
            seen.add(absolute)
            urls.append(absolute)
    return urls


def extract_story_payload(html: str) -> dict[str, Any] | None:
    for match in re.finditer(r'<script\b[^>]*\bdata-sjs[^>]*>(.*?)</script>', html, re.DOTALL):
        source = unescape(match.group(1))
        try:
            data = json.loads(source)
        except json.JSONDecodeError:
            continue
        payload = find_story_payload(data)
        if payload is not None:
            return payload
    return None


def find_story_payload(value: Any) -> dict[str, Any] | None:
    if isinstance(value, dict):
        if "xdt_api__v1__feed__reels_media" in value:
            return value
        for child in value.values():
            found = find_story_payload(child)
            if found is not None:
                return found
    elif isinstance(value, list):
        for child in value:
            found = find_story_payload(child)
            if found is not None:
                return found
    return None


SESSION_EXPIRED_MESSAGE = "Instagram session expired: the server cleared the sessionid cookie. Log in again."
LOGIN_REQUIRED_MESSAGE = "Instagram requires login: the session hit a checkpoint or was logged out. Log in again."
LOGIN_REQUIRED_API_MESSAGES = {"checkpoint_required", "challenge_required", "login_required"}


def page_objects(html: str) -> list[Any]:
    objects = []
    for match in re.finditer(r"<script\b[^>]*\bdata-sjs[^>]*>(.*?)</script>", html, re.S):
        try:
            objects.append(json.loads(match.group(1)))
        except json.JSONDecodeError:
            pass
    return objects


def find_polaris_viewer(value: Any) -> dict[str, Any] | None:
    if isinstance(value, list):
        if len(value) > 2 and value[0] == "PolarisViewer" and isinstance(value[2], dict):
            return value[2].get("data")
        return next((v for v in map(find_polaris_viewer, value) if v is not None), None)
    if isinstance(value, dict):
        return next((v for v in map(find_polaris_viewer, value.values()) if v is not None), None)
    return None


def find_reels_tray(value: Any) -> dict[str, Any] | None:
    if isinstance(value, dict):
        if isinstance(value.get("xdt_api__v1__feed__reels_tray"), dict):
            return value["xdt_api__v1__feed__reels_tray"]
        return next((v for v in map(find_reels_tray, value.values()) if v is not None), None)
    if isinstance(value, list):
        return next((v for v in map(find_reels_tray, value) if v is not None), None)
    return None


# Routes the homepage serves a signed-in session that must confirm it's the user first: the UFAC suspended
# page and the auth platform's challenge redirect (`/auth_platform/logged_in_redirect/?next=…__coig_challenge_redirected=1`).
CHECKPOINT_ROUTE_PREFIXES = ("/accounts/suspended/", "/auth_platform/")


def contains_logged_out(value: Any) -> bool:
    if isinstance(value, dict):
        if value.get("is_logged_out_user") is True or value.get("is_logged_out_user_ssr") is True:
            return True
        if str(value.get("routePath") or "").startswith(CHECKPOINT_ROUTE_PREFIXES):
            return True
        return any(contains_logged_out(v) for v in value.values())
    if isinstance(value, list):
        return any(contains_logged_out(v) for v in value)
    return False


def body_requires_login(body: str) -> bool:
    # A session under a security checkpoint answers API calls with `checkpoint_required` JSON (HTTP 400), and
    # some endpoints (such as direct_v2) with a 404 page rendered for a logged-out visitor.
    try:
        decoded = json.loads(body)
    except json.JSONDecodeError:
        decoded = None
    if isinstance(decoded, dict):
        return decoded.get("message") in LOGIN_REQUIRED_API_MESSAGES
    match = re.search(r"<html[^>]*\bclass=\"([^\"]*)\"", body[:4096])
    return bool(match and "not-logged-in" in match.group(1).split())


def response_expires_session(headers: Any) -> bool:
    # Instagram signals a dead session by expiring sessionid, usually on a 302 back to the same page.
    for header in headers.get_all("Set-Cookie") or []:
        name, _, rest = header.partition("=")
        if name.strip() != "sessionid":
            continue
        attributes = rest.lower()
        if rest.startswith('""') or rest.startswith(";") or "max-age=-" in attributes or "max-age=0" in attributes or "01-jan-1970" in attributes:
            return True
    return False


class WebSocket:
    """A minimal RFC 6455 client (binary messages, no extensions), enough for Instagram's DGW gateway."""

    def __init__(self, url: str, headers: dict[str, str], timeout: float = 30) -> None:
        parts = urllib.parse.urlsplit(url)
        raw = socket.create_connection((parts.hostname, parts.port or 443), timeout=timeout)
        self.sock = ssl.create_default_context().wrap_socket(raw, server_hostname=parts.hostname)
        key = base64.b64encode(os.urandom(16)).decode()
        request = [f"GET {parts.path}?{parts.query} HTTP/1.1", f"Host: {parts.hostname}", "Upgrade: websocket", "Connection: Upgrade", f"Sec-WebSocket-Key: {key}", "Sec-WebSocket-Version: 13"]
        request += [f"{name}: {value}" for name, value in headers.items()]
        self.sock.sendall(("\r\n".join(request) + "\r\n\r\n").encode())
        response = b""
        while b"\r\n\r\n" not in response:
            chunk = self.sock.recv(4096)
            if not chunk:
                raise SystemExit("websocket closed during handshake")
            response += chunk
        head, self.buffer = response.split(b"\r\n\r\n", 1)
        status = head.split(b"\r\n", 1)[0].decode()
        if " 101 " not in status + " ":
            raise SystemExit(f"websocket handshake failed: {status}")

    def send(self, payload: bytes, opcode: int = 2) -> None:
        mask = os.urandom(4)
        length = len(payload)
        header = bytes([0x80 | opcode])
        if length < 126:
            header += bytes([0x80 | length])
        elif length < 65536:
            header += bytes([0x80 | 126]) + struct.pack(">H", length)
        else:
            header += bytes([0x80 | 127]) + struct.pack(">Q", length)
        self.sock.sendall(header + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(payload)))

    def _read(self, count: int) -> bytes:
        while len(self.buffer) < count:
            chunk = self.sock.recv(65536)
            if not chunk:
                raise ConnectionError("websocket closed")
            self.buffer += chunk
        data, self.buffer = self.buffer[:count], self.buffer[count:]
        return data

    def receive(self) -> bytes:
        """The next whole data message; answers WebSocket pings and raises on close."""
        message = b""
        while True:
            first, second = self._read(2)
            opcode, length = first & 0x0F, second & 0x7F
            if length == 126:
                length = struct.unpack(">H", self._read(2))[0]
            elif length == 127:
                length = struct.unpack(">Q", self._read(8))[0]
            payload = self._read(length)
            if opcode == 8:
                code = struct.unpack(">H", payload[:2])[0] if len(payload) >= 2 else None
                raise ConnectionError(f"websocket closed by server: {code} {payload[2:].decode(errors='replace')}")
            if opcode == 9:
                self.send(payload, opcode=10)
                continue
            if opcode == 10:
                continue
            message += payload
            if first & 0x80:
                return message


# DGW (Meta's gateway framing, observed 2026-11-20 on gateway.instagram.com/ws/lightspeed; types from the web
# client's DGWConstants): ping 9 and pong 10 are a single byte; every other frame is type, stream id (2 bytes,
# little-endian), payload length (3 bytes, little-endian), payload. Establish-stream (15) carries JSON headers.
# A data frame (13) starts with a 16-bit little-endian id whose top bit asks for an ack; an ack frame (12)
# carries that id back.
DGW_ESTABLISH, DGW_DATA, DGW_ACK, DGW_PING, DGW_PONG = 15, 13, 12, 9, 10
INSTAGRAM_DGW_APP_ID = "936619743392459"
# The Direct sync database and the delta subscription's request type, from the web client's request.
DIRECT_SYNC_DATABASE = 223


def dgw_frame(kind: int, payload: bytes, stream: int = 0) -> bytes:
    return bytes([kind]) + stream.to_bytes(2, "little") + len(payload).to_bytes(3, "little") + payload


def dgw_frames(message: bytes) -> list[tuple[int, int, bytes]]:
    frames, index = [], 0
    while index < len(message):
        kind = message[index]
        if kind in (DGW_PING, DGW_PONG):
            frames.append((kind, 0, b""))
            index += 1
            continue
        stream = int.from_bytes(message[index + 1 : index + 3], "little")
        length = int.from_bytes(message[index + 3 : index + 6], "little")
        frames.append((kind, stream, message[index + 6 : index + 6 + length]))
        index += 6 + length
    return frames


def protobuf_fields(data: bytes) -> list[tuple[int, Any]]:
    """Top-level fields of a protobuf message: varints as ints, length-delimited fields as bytes."""
    fields, index = [], 0
    def varint() -> int:
        nonlocal index
        result = shift = 0
        while True:
            byte = data[index]
            index += 1
            result |= (byte & 0x7F) << shift
            shift += 7
            if byte < 0x80:
                return result
    while index < len(data):
        key = varint()
        number, wire = key >> 3, key & 7
        if wire == 0:
            fields.append((number, varint()))
        elif wire == 2:
            length = varint()
            fields.append((number, data[index : index + length]))
            index += length
        else:
            raise ValueError(f"unsupported protobuf wire type {wire}")
    return fields


def direct_sync_deltas(payload: bytes) -> tuple[list[dict[str, Any]], int | None]:
    """The GraphQL deltas and the newest seq id in a sync payload: field 2 { field 3 (repeated) { 1: database,
    2: JSON array of IGDSlideDeltaProcessorQuery results, 3: seq id } }, or field 2 { 1 { 1: database, 2, 3: seq } }
    for the response to the sync request."""
    deltas, newest = [], None
    for number, value in protobuf_fields(payload):
        if number != 2 or not isinstance(value, bytes):
            continue
        for inner_number, inner in protobuf_fields(value):
            if not isinstance(inner, bytes):
                continue
            fields = protobuf_fields(inner)
            for field, item in fields:
                if field == 2 and isinstance(item, bytes) and item[:1] == b"[":
                    for result in json.loads(item):
                        deltas += ((result.get("data") or {}).get("slide_delta_processor") or [])
                if field == 3 and isinstance(item, int):
                    newest = max(newest or 0, item)
    return deltas, newest


class SessionExpiryRedirectHandler(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):  # type: ignore[no-untyped-def]
        if response_expires_session(headers):
            raise SystemExit(SESSION_EXPIRED_MESSAGE)
        return super().redirect_request(req, fp, code, msg, headers, newurl)


class InstagramHTTPError(Exception):
    def __init__(self, status_code: int, method: str, url: str, body: str) -> None:
        self.status_code = status_code
        self.method = method
        self.url = url
        self.body = body
        super().__init__(f"HTTP {status_code} {method} {url}\n{truncate(body, 1200)}")


PROVIDER_RE = re.compile(r'__d\("(\w+)\.relayprovider",\["(gkx|qex|justknobx)"\].{0,200}?r\("\2"\)(?:\._)?\("(\d+)"\)(===!0)?', re.S)
PROVIDER_TABLES = {"gkx": ("gkxData", "result"), "qex": ("qexData", "r"), "justknobx": ("justknobxData", "r")}


def profile_route_id(html: str) -> str | None:
    """The profile's id from the page's route props, as `instagramProfileRouteID` (InstagramProfile.swift) reads it."""
    def find(value: Any) -> str | None:
        if isinstance(value, dict):
            props = (((value.get("initialRouteInfo") or {}).get("route") or {}).get("rootView") or {}).get("props") if isinstance(value.get("initialRouteInfo"), dict) else None
            if isinstance(props, dict) and re.fullmatch(r"[0-9]+", str(props.get("id", ""))) and "profile_id" in ((props.get("page_logging") or {}).get("params") or {}):
                return props["id"]
            for child in value.values():
                found = find(child)
                if found:
                    return found
        elif isinstance(value, list):
            for child in value:
                found = find(child)
                if found:
                    return found
        return None
    return next((found for found in (find(obj) for obj in page_objects(html)) if found), None)


def relay_providers(sources: list[str]) -> dict[str, tuple[str, str, bool]]:
    """Each relay provider module: its config table (gkx, qex or justknobx), the id it reads, and whether it
    compares to `true` (`===!0`) rather than passing the value on."""
    return {name: (table, identifier, bool(strict)) for source in sources for name, table, identifier, strict in PROVIDER_RE.findall(source)}


def query_providers(sources: list[str], operation: str) -> list[str]:
    """The relay providers an operation's `.graphql` module passes as `__relay_internal__pv__…` variables."""
    for source in sources:
        start = source.find(f'__d("{operation}.graphql"')
        if start < 0:
            continue
        end = source.find("__d(", start + 5)
        module = source[start:end if end > 0 else None]
        return sorted(set(re.findall(r"__relay_internal__pv__([A-Za-z0-9]+)relayprovider", module)))
    return []


def provider_value(objects: list[Any], table: str, identifier: str, strict: bool) -> bool:
    """The value the web client's provider returns, from the page's `gkxData`, `qexData` or `justknobxData`."""
    key, field = PROVIDER_TABLES[table]

    def find(value: Any) -> Any:
        if isinstance(value, dict):
            data = value.get(key)
            if isinstance(data, dict) and identifier in data:
                return data[identifier]
            for child in value.values():
                found = find(child)
                if found is not None:
                    return found
        elif isinstance(value, list):
            for child in value:
                found = find(child)
                if found is not None:
                    return found
        return None

    entry = next((found for found in (find(obj) for obj in objects) if found is not None), None)
    if not isinstance(entry, dict) or field not in entry:
        raise SystemExit(f"{table} {identifier} is missing from the page")
    value = entry[field]
    return value is True if strict else bool(value)


def profile_config_report(html: str, sources: list[str]) -> dict[str, Any]:
    """The provider variables the profile queries take, as InstagramProfile.swift computes them, and their doc ids."""
    objects = page_objects(html)
    providers = relay_providers(sources)
    doc_ids = {name: doc_id for source in sources for name, doc_id in parse_doc_ids(source).items()}
    report = {}
    for operation in ("PolarisProfilePageContentQuery", "PolarisProfilePostsQuery"):
        names = query_providers(sources, operation)
        variables = {}
        for name in names:
            if name not in providers:
                raise SystemExit(f"{operation}: no definition for provider {name}")
            table, identifier, strict = providers[name]
            variables[f"__relay_internal__pv__{name}relayprovider"] = provider_value(objects, table, identifier, strict)
        report[operation] = {"doc_id": doc_ids.get(operation), "providers": {n: providers[n] for n in names}, "variables": variables}
    return report


SHORTCODE_ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"


def media_id_from_shortcode(shortcode: str) -> int:
    """A post's media id: its shortcode (the `/p/<code>/` in links) read as base 64 in Instagram's alphabet."""
    value = 0
    for character in shortcode[:11]:
        value = value * 64 + SHORTCODE_ALPHABET.index(character)
    return value


def summarize_post(item: dict[str, Any]) -> dict[str, Any]:
    """What a post card needs, without the caption's text."""
    def media(entry: dict[str, Any]) -> dict[str, Any]:
        candidates = (entry.get("image_versions2") or {}).get("candidates") or []
        return {
            "media_type": entry.get("media_type"),
            "size": [entry.get("original_width"), entry.get("original_height")],
            "image": bool(candidates),
            "video": bool(entry.get("video_versions")),
            "video_duration": entry.get("video_duration"),
        }
    user = item.get("user") or {}
    caption = item.get("caption") or {}
    return {
        "code": item.get("code"),
        "media_type": item.get("media_type"),
        "product_type": item.get("product_type"),
        "taken_at": item.get("taken_at"),
        "user": {k: user.get(k) for k in ("username", "full_name", "is_verified")} | {"profile_pic": bool(user.get("profile_pic_url"))},
        "caption_length": len(caption.get("text") or ""),
        "like_count": item.get("like_count"),
        "comment_count": item.get("comment_count"),
        "like_and_view_counts_disabled": item.get("like_and_view_counts_disabled"),
        "media": [media(m) for m in item.get("carousel_media") or [item]],
    }


def load_credentials(args: argparse.Namespace) -> dict[str, Any]:
    if args.credentials_json:
        return json.loads(args.credentials_json)
    if args.credentials_file:
        if args.credentials_file == "-":
            return json.load(sys.stdin)
        with open(args.credentials_file, "r", encoding="utf-8") as handle:
            return json.load(handle)
    if args.simulator:
        sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
        import sim_keychain

        return sim_keychain.load_credentials("instagram", args.account_id)
    raise SystemExit("Pass --simulator, --credentials-file, or --credentials-json")


def make_cookie(name: str, value: str) -> Cookie:
    return Cookie(
        version=0,
        name=name,
        value=value,
        port=None,
        port_specified=False,
        domain=".instagram.com",
        domain_specified=True,
        domain_initial_dot=True,
        path="/",
        path_specified=True,
        secure=True,
        expires=None,
        discard=True,
        comment=None,
        comment_url=None,
        rest={},
        rfc2109=False,
    )


def cookie_value(cookie_jar: http.cookiejar.CookieJar, name: str) -> str | None:
    for cookie in cookie_jar:
        if cookie.name == name:
            return cookie.value
    return None


def first_match(text: str, pattern: str) -> str | None:
    match = re.search(pattern, text)
    return match.group(1) if match else None


def random_base36(length: int) -> str:
    alphabet = string.ascii_lowercase + string.digits
    return "".join(random.choice(alphabet) for _ in range(length))


def request_id(count: int) -> str:
    alphabet = string.ascii_lowercase + string.digits
    value = count + 1
    result = ""
    while value:
        value, remainder = divmod(value, len(alphabet))
        result = alphabet[remainder] + result
    return result or "1"


def jazoest(token: str) -> str:
    return "2" + str(sum(ord(char) for char in token))


def summarize(value: Any, max_depth: int = 3) -> Any:
    if max_depth <= 0:
        if isinstance(value, dict):
            return {"...": f"{len(value)} keys"}
        if isinstance(value, list):
            return [f"... {len(value)} items"]
        return value
    if isinstance(value, dict):
        return {key: summarize(value[key], max_depth - 1) for key in list(value.keys())[:12]}
    if isinstance(value, list):
        return [summarize(item, max_depth - 1) for item in value[:3]]
    return value


def truncate(value: str, limit: int) -> str:
    return value if len(value) <= limit else value[:limit] + "..."


def print_json(value: Any, raw: bool) -> None:
    output = value if raw else summarize(value)
    print(json.dumps(output, indent=2, sort_keys=True))


def summarize_instagram_user(user: dict[str, Any]) -> dict[str, Any]:
    return {
        "id": user.get("pk") or user.get("id"),
        "username": user.get("username"),
        "full_name": user.get("full_name"),
        "is_verified": user.get("is_verified"),
        "profile_pic_url": user.get("profile_pic_url"),
    }


def build_reel_mentions(
    client: InstagramWebClient,
    usernames: list[str],
    user_ids: list[str],
    raw_value: str | None,
    x: float,
    y: float,
    width: float,
    height: float,
    rotation: float,
) -> list[dict[str, Any]]:
    if raw_value:
        value = load_variables(raw_value)
        if not isinstance(value, list):
            raise SystemExit("--reel-mentions-json must decode to a JSON array")
        return [dict(item) for item in value]

    mentions: list[dict[str, Any]] = []
    for username in usernames:
        profile = client.rest_profile_by_username(username)
        user = profile.get("data", {}).get("user", {})
        user_id = user.get("id") or user.get("pk")
        resolved_username = user.get("username") or username.strip().lstrip("@")
        if not user_id:
            raise SystemExit(f"Could not resolve Instagram user id for {username}")
        mentions.append(reel_mention_payload(str(user_id), resolved_username, x, y, width, height, rotation))

    for user_id in user_ids:
        mentions.append(reel_mention_payload(user_id, None, x, y, width, height, rotation))

    return mentions


def reel_mention_payload(
    user_id: str,
    username: str | None,
    x: float,
    y: float,
    width: float,
    height: float,
    rotation: float,
) -> dict[str, Any]:
    payload: dict[str, Any] = {
        "user_id": str(user_id),
        "x": x,
        "y": y,
        "z": 0,
        "width": width,
        "height": height,
        "rotation": rotation,
    }
    if username:
        payload["username"] = username
    return payload


def write_output(path: str | None, value: Any) -> None:
    if not path:
        return
    with open(path, "w", encoding="utf-8") as handle:
        json.dump(value, handle, indent=2, sort_keys=True)
        handle.write("\n")


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Validate Instagram web API calls using captured app cookies.")
    parser.add_argument("--simulator", action="store_true", help="Read Instagram credentials from the booted simulator's keychain (scripts/sim_keychain.py).")
    parser.add_argument("--account-id", help="With --simulator, the Instagram account to use when the simulator has several.")
    parser.add_argument("--credentials-file", help="Path to credentials JSON, or '-' for stdin.")
    parser.add_argument("--credentials-json", help="Credentials JSON string.")
    parser.add_argument(
        "--user-agent",
        default=IPHONE_SAFARI_UA,
        help="Browser user agent to use for homepage and web API calls.",
    )
    parser.add_argument("--raw-output", action="store_true", help="Print full JSON responses instead of summaries. May expose account data.")
    parser.add_argument("--output", help="Write full JSON response for request commands to this path.")
    parser.add_argument("--save-credentials", help="Write updated cookie credentials to this JSON path after the command.")
    parser.add_argument("--cache-file", default=DEFAULT_CACHE_FILE, help="Path for cached doc IDs and CSRF token metadata.")
    parser.add_argument("--cache-ttl-seconds", type=int, default=DEFAULT_CACHE_TTL_SECONDS, help="Cache expiry window in seconds.")
    parser.add_argument("--no-cache", action="store_true", help="Disable reading and writing the local probe cache.")

    subparsers = parser.add_subparsers(dest="command", required=True)
    subparsers.add_parser("bootstrap", help="Load homepage and print extracted token/config presence.")
    subparsers.add_parser("refresh", help="Refresh web runtime state and print updated cookie/token presence.")
    docids = subparsers.add_parser("docids", help="Load homepage assets and print discovered GraphQL operation doc IDs.")
    docids.add_argument("--story-username", help="Also load /stories/<username>/ assets before scanning for doc IDs.")
    subparsers.add_parser("activity", help="Call PolarisActivityFeedStoriesViewQuery.")
    subparsers.add_parser("stories-tray", help="Call PolarisStoriesV3TrayContainerQuery.")
    subparsers.add_parser("homepage-tray", help="Check the homepage's preloaded viewer and story tray the way the app parses them.")
    story_page = subparsers.add_parser("story-page", help="Fetch /stories/<username>/ and extract the preloaded Relay story payload.")
    story_page.add_argument("username", help="Instagram username with an active story.")
    subparsers.add_parser("current-user", help="Resolve signed-in username and avatar from Direct inbox viewer, without a profile lookup.")
    subparsers.add_parser("news-inbox", help="Call web-visible REST /api/v1/news/inbox/.")
    direct_inbox = subparsers.add_parser("direct-inbox", help="Primary Direct inbox threads (GraphQL PolarisDirectInboxMobileQuery).")
    direct_inbox.add_argument("--pages", type=int, default=1, help="Extra pages add 20 threads each.")
    subparsers.add_parser("session-check", help="Check the session can call the API (detects checkpoints the homepage hides).")
    direct_thread = subparsers.add_parser("direct-thread", help="One Direct thread's newest messages (GraphQL IGDThreadDetailQuery).")
    direct_thread.add_argument("thread_fbid")
    direct_thread.add_argument("--cursor", help="Page older messages from slide_messages.page_info.end_cursor (IGDMessageListOffMsysQuery).")
    direct_receipts = subparsers.add_parser("direct-receipts", help="Participants' read watermarks and whether the viewer's newest messages were read.")
    direct_receipts.add_argument("thread_fbid")
    direct_seen = subparsers.add_parser("direct-seen", help="Mark a Direct thread read up to a message (useIGDMarkThreadAsReadMutation).")
    direct_seen.add_argument("thread_fbid")
    direct_seen.add_argument("message_id")
    direct_react = subparsers.add_parser("direct-react", help="React to a Direct message (IGDirectReactionSendMutation). Notifies the sender.")
    direct_react.add_argument("thread_fbid")
    direct_react.add_argument("message_id")
    direct_react.add_argument("emoji")
    direct_react.add_argument("--remove", action="store_true", help="Delete the viewer's reaction instead.")
    direct_send = subparsers.add_parser("direct-send-text", help="Send a text message to a Direct thread (IGDirectTextSendMutation). Sends a real DM.")
    direct_send.add_argument("thread_fbid")
    direct_send.add_argument("text")
    direct_send.add_argument("--reply-to", help="Message id (mid.$...) to reply to.")
    direct_send.add_argument("--expect-participant", help="Only send when the thread's title or a member's name contains this.")
    direct_forward = subparsers.add_parser("direct-forward", help="Forward a message as the web client does (text, photo/video, or broadcast forward). Sends a real DM.")
    direct_forward.add_argument("thread_fbid", help="Target thread.")
    direct_forward.add_argument("--from-thread", required=True, help="Source thread fbid.")
    direct_forward.add_argument("--message-id", required=True, help="Source message id (mid.$...), among the source thread's newest 20.")
    direct_forward.add_argument("--expect-participant", required=True, help="Only send when the target thread matches this name.")
    direct_voice = subparsers.add_parser("direct-send-voice", help="Send an Ogg Opus voice clip (rupload messenger_audio + IGDirectMediaSendMutation). Sends a real DM.")
    direct_voice.add_argument("thread_fbid")
    direct_voice.add_argument("--file", required=True, help="Ogg Opus file.")
    direct_voice.add_argument("--duration", type=float, required=True, help="Seconds.")
    direct_voice.add_argument("--levels", help="Comma-separated waveform levels from 0 to 1; 64 by default, rising and falling.")
    direct_voice.add_argument("--expect-participant", required=True, help="Only send when the thread matches this name.")
    direct_live = subparsers.add_parser("direct-live", help="Listen for Direct changes on the web client's realtime socket (prints types and ids only).")
    direct_live.add_argument("--seconds", type=float, default=60)
    direct_live.add_argument("--doc-id", help="IGDSlideDeltaProcessorQuery's doc id; by default from the bootloader, as the iPhone web client gets it.")
    story_viewers = subparsers.add_parser("story-viewers", help="Who viewed one of your stories (list_reel_media_viewer), by the story's numeric media pk. Prints counts and fields, not names.")
    story_viewers.add_argument("media_id", help="The story's numeric media pk (the part before '_').")
    story_viewers.add_argument("--max-id", help="next_max_id from the previous page.")
    direct_edit = subparsers.add_parser("direct-edit", help="Edit one of your text messages (IGDirectEditMessageMutation), within 15 minutes of sending.")
    direct_edit.add_argument("thread_fbid")
    direct_edit.add_argument("message_id", help="mid.$...")
    direct_edit.add_argument("text")
    direct_edit.add_argument("--expect-participant", required=True, help="Only edit when the thread matches this name.")
    direct_mute = subparsers.add_parser("direct-mute", help="Mute or unmute a thread (IGDInboxInfoMuteToggleOffMsysMutation).")
    direct_mute.add_argument("thread_fbid")
    direct_mute.add_argument("--seconds", type=int, default=-1, help="-1 mutes until unmuted, 0 unmutes.")
    direct_mute.add_argument("--expect-participant", required=True, help="Only change a thread that matches this name.")
    direct_media = subparsers.add_parser("direct-send-media", help="Send a photo or video (rupload messenger_image/messenger_video + IGDirectMediaSendMutation). Sends a real DM.")
    direct_media.add_argument("thread_fbid")
    direct_media.add_argument("--file", required=True, help="JPEG, PNG, MP4 or MOV.")
    direct_media.add_argument("--kind", choices=["image", "video"], required=True)
    direct_media.add_argument("--reply-to", help="Message id (mid.$...) to reply to.")
    direct_media.add_argument("--expect-participant", required=True, help="Only send when the thread matches this name.")
    direct_state = subparsers.add_parser("direct-message-state", help="Whether a message is still there and how many edits it has (no text).")
    direct_state.add_argument("thread_fbid")
    direct_state.add_argument("message_id")
    direct_bundles = subparsers.add_parser("direct-bundles", help="Save a thread page's scripts (and bootloaded modules') to a directory for offline searching.")
    direct_bundles.add_argument("thread_fbid")
    direct_bundles.add_argument("--dir", default="logs/instagram-direct-bundles")
    direct_bundles.add_argument("--module", action="append", default=[], help="A module to bootload too, such as IGDMessageUnsendDialogOffMsys.react.")
    direct_unsend = subparsers.add_parser("direct-unsend", help="Unsend one of your messages (IGDMessageUnsendDialogOffMsysMutation).")
    direct_unsend.add_argument("thread_fbid")
    direct_unsend.add_argument("message_id", help="mid.$...")
    direct_unsend.add_argument("--expect-participant", required=True, help="Only unsend when the thread matches this name.")
    username_profile = subparsers.add_parser("profile-username", help="Call web-visible /api/v1/users/web_profile_info/.")
    username_profile.add_argument("username", help="Instagram username.")

    profile_config = subparsers.add_parser("profile-config", help="Save the signed-in homepage and report the gates and configs the profile query reads (InstagramProfile.swift).")
    profile_config.add_argument("--save-html", help="Also write the homepage HTML here (under logs/, never committed).")
    profile_config.add_argument("--from-html", help="Read a homepage saved earlier with --save-html instead of loading it.")

    search_people = subparsers.add_parser("search-people", help="Search accounts with PolarisSearchBoxRefetchableQuery, as the web client searches (POST /graphql/query); /web/search/topsearch/ answers login_required.")
    search_people.add_argument("query", help="Search text.")
    search_people.add_argument("--from-html", help="A homepage saved with profile-config --save-html, to find the doc id in its bundles.")

    profile_page = subparsers.add_parser("profile-page", help="A profile with PolarisProfilePageContentQuery, as the web client sends it: the id from the profile page's route, providers from the bundles.")
    profile_page.add_argument("username", help="Instagram username.")
    profile_page.add_argument("--config", help="profile-config output (JSON) to take the doc id and providers from.")

    profile_posts = subparsers.add_parser("profile-posts", help="A profile's first posts with PolarisProfilePostsQuery, as the web client sends it (POST /graphql/query, providers from the bundles).")
    profile_posts.add_argument("username", help="Instagram username.")
    profile_posts.add_argument("--config", help="profile-config output (JSON) to take the doc id and providers from, instead of loading them.")

    post_preview = subparsers.add_parser("post-preview", help="One post by its shortcode (/api/v1/media/<id>/info/), summarized as chats draw it.")
    post_preview.add_argument("shortcode", help="The code in instagram.com/p/<code>/ or /reel/<code>/.")

    search_users = subparsers.add_parser("search-users", help="Call web-visible /web/search/topsearch/ for users.")
    search_users.add_argument("query", help="Search query.")

    mention_search = subparsers.add_parser("mention-search", help="Search Instagram users for story @mention autocomplete.")
    mention_search.add_argument("query", help="Search text after @.")

    story_seen = subparsers.add_parser("story-seen", help="Mark one story media item seen with PolarisStoriesV3SeenMutation (fails unless applied).")
    story_seen.add_argument("--reel-id", required=True, help="Story reel/user ID.")
    story_seen.add_argument("--media-id", required=True, help="Story media ID.")
    story_seen.add_argument("--owner-id", required=True, help="Story media owner ID.")
    story_seen.add_argument("--taken-at", required=True, type=int, help="Story media taken_at Unix timestamp.")
    story_seen.add_argument("--seen-at", type=int, help="Seen-at Unix timestamp. Defaults to now.")
    story_seen.add_argument("--story-username", help="Username whose story page should be loaded to discover story-only doc IDs.")

    force_seen = subparsers.add_parser("force-story-seen", help="Force-mark a reel owner seen.")
    force_seen.add_argument("story_owner_id", help="Story owner/reel ID.")
    force_seen.add_argument("--story-username", help="Username whose story page should be loaded to discover story-only doc IDs.")

    like = subparsers.add_parser("like-media", help="Like media with the web Relay mutation.")
    like.add_argument("media_id", help="Media PK to like.")
    like.add_argument("--tracking-token", help="Optional organic/ad tracking token from media data.")
    like.add_argument("--container-module", default="story_viewer", help="Container module for the like request.")

    unlike = subparsers.add_parser("unlike-media", help="Unlike media with the web Relay mutation.")
    unlike.add_argument("media_id", help="Media PK to unlike.")
    unlike.add_argument("--tracking-token", help="Optional organic/ad tracking token from media data.")

    like_story = subparsers.add_parser("like-story", help="Like a story with the web story Relay mutation.")
    like_story.add_argument("media_id", help="Story media PK to like.")
    like_story.add_argument("--story-username", help="Username whose story page should be loaded to discover story-only doc IDs.")

    unlike_story = subparsers.add_parser("unlike-story", help="Unlike a story with the web story Relay mutation.")
    unlike_story.add_argument("media_id", help="Story media PK to unlike.")
    unlike_story.add_argument("--story-username", help="Username whose story page should be loaded to discover story-only doc IDs.")

    follow = subparsers.add_parser("follow", help="Follow an Instagram user with the web Relay mutation.")
    follow.add_argument("user_id", help="Numeric user PK to follow.")
    unfollow = subparsers.add_parser("unfollow", help="Unfollow an Instagram user with the web Relay mutation.")
    unfollow.add_argument("user_id", help="Numeric user PK to unfollow.")

    upload = subparsers.add_parser("upload-story-image", help="Upload a JPEG as an Instagram story.")
    upload.add_argument("--image", required=True, help="Path to JPEG image bytes.")
    upload.add_argument("--width", type=int, required=True, help="Image width in pixels.")
    upload.add_argument("--height", type=int, required=True, help="Image height in pixels.")
    upload.add_argument("--caption", default="", help="Story caption text.")
    upload.add_argument("--mention", action="append", default=[], help="Username to add as a reel_mentions story sticker. Can be repeated.")
    upload.add_argument("--mention-user-id", action="append", default=[], help="Numeric Instagram user id to add as a mention sticker. Can be repeated.")
    upload.add_argument("--mention-x", type=float, default=0.5, help="Mention sticker normalized x position. Defaults to center.")
    upload.add_argument("--mention-y", type=float, default=0.5, help="Mention sticker normalized y position. Defaults to center.")
    upload.add_argument("--mention-width", type=float, default=0.5, help="Mention sticker normalized width.")
    upload.add_argument("--mention-height", type=float, default=0.12, help="Mention sticker normalized height.")
    upload.add_argument("--mention-rotation", type=float, default=0.0, help="Mention sticker rotation in degrees.")
    upload.add_argument("--close-friends", action="store_true", help="Share the story to Close Friends only (audience=besties).")
    upload.add_argument("--reel-mentions-json", help="Raw reel_mentions JSON array or @path for endpoint-shape experiments.")

    delete = subparsers.add_parser("delete-story", help="Delete an Instagram story by numeric media ID.")
    delete.add_argument("media_id", help="Story media ID, with or without the owner suffix.")
    delete.add_argument("--video", action="store_true", help="Delete a video story (media_type=VIDEO).")

    custom = subparsers.add_parser("graphql", help="Call a custom GraphQL doc ID.")
    custom.add_argument("doc_id", help="GraphQL document ID.")
    custom.add_argument("variables", help="Variables JSON string or @path.")
    custom.add_argument("--post", action="store_true", help="Use POST /api/graphql instead of GET /graphql/query/.")

    return parser


def load_variables(value: str) -> dict[str, Any]:
    if value.startswith("@"):
        with open(value[1:], "r", encoding="utf-8") as handle:
            return json.load(handle)
    return json.loads(value)


def main() -> None:
    parser = build_parser()
    args = parser.parse_args()
    credentials = load_credentials(args)
    cache_path = None if args.no_cache else args.cache_file
    client = InstagramWebClient(credentials, args.user_agent, cache_path, args.cache_ttl_seconds)

    if args.command == "bootstrap" or args.command == "refresh":
        state = client.refresh_state()
        if args.save_credentials:
            write_output(args.save_credentials, client.exported_credentials())
        print_json(
            {
                "cookies": {cookie.name: "present" for cookie in client.cookie_jar},
                "tokens": {
                    "csrf_token": bool(state.csrf_token),
                    "lsd": bool(state.lsd),
                    "fb_dtsg": bool(state.fb_dtsg),
                    "user_id": state.user_id or None,
                    "revision": state.revision,
                    "hsi": bool(state.hsi),
                    "haste_session": state.haste_session,
                    "device_id": bool(state.device_id),
                    "machine_id": bool(state.machine_id),
                    "bloks_version_id": bool(state.bloks_version_id),
                },
                "cache": {
                    "enabled": cache_path is not None,
                    "path": cache_path,
                    "doc_ids": len(client.doc_ids),
                    "csrf_token": bool(client.cached_csrf_token),
                },
            },
            raw=True,
        )
        return

    if args.command == "docids":
        extra_pages = None
        if args.story_username:
            username = args.story_username.strip().lstrip("@")
            extra_pages = [BASE_URL + f"/stories/{urllib.parse.quote(username)}/"]
        doc_ids = client.discover_doc_ids(extra_pages)
        if args.output:
            write_output(args.output, doc_ids)
        print_json(doc_ids, raw=True)
        return

    if args.command == "activity":
        result = client.graphql_post(
            client.doc_id("activity"),
            DEFAULT_VARIABLES["activity"],
            friendly_name=OPERATION_NAMES["activity"],
            root_field_name="xdt_activity_inbox",
            endpoint="/graphql/query",
        )
    elif args.command == "stories-tray":
        result = client.rest_stories_tray()
    elif args.command == "homepage-tray":
        print_json(client.homepage_tray(), raw=True)
        return
    elif args.command == "story-page":
        result = client.story_page(args.username)
    elif args.command == "story-viewers":
        result = client.story_viewers(args.media_id.split("_")[0], args.max_id)
        if not args.raw_output:
            viewers = result.get("viewers") or []
            media = result.get("updated_media") or {}
            result = (
                {
                    "status": result.get("status"),
                    "viewers": len(viewers),
                    "liked": sum(1 for viewer in viewers if viewer.get("has_liked")),
                    "viewer_keys": sorted({key for viewer in viewers for key in viewer}),
                    "user_keys": sorted({key for viewer in viewers for key in (viewer.get("user") or {})})[:60],
                    "next_max_id": result.get("next_max_id") is not None,
                    "user_count": result.get("user_count"),
                    "total_viewer_count": result.get("total_viewer_count"),
                    "top_level_keys": sorted(result.keys()),
                    "updated_media_viewer_count": media.get("viewer_count"),
                    "updated_media_total_viewer_count": media.get("total_viewer_count"),
                }
            )
    elif args.command == "current-user":
        result = client.current_user()
    elif args.command == "news-inbox":
        result = client.rest_news_inbox()
    elif args.command == "direct-inbox":
        result = client.direct_inbox(args.pages)
    elif args.command == "session-check":
        result = client.session_check()
    elif args.command == "direct-thread":
        result = client.direct_thread(args.thread_fbid, args.cursor)
    elif args.command == "direct-receipts":
        result = client.direct_receipts(args.thread_fbid)
    elif args.command == "direct-seen":
        result = client.direct_seen(args.thread_fbid, args.message_id)
    elif args.command == "direct-react":
        result = client.direct_react(args.thread_fbid, args.message_id, args.emoji, args.remove)
    elif args.command == "direct-send-text":
        if args.expect_participant:
            client.guard_participant(client.direct_thread_info(args.thread_fbid), args.expect_participant)
        result = client.direct_send_text(args.thread_fbid, args.text, args.reply_to)
    elif args.command == "direct-forward":
        client.guard_participant(client.direct_thread_info(args.thread_fbid), args.expect_participant)
        result = client.direct_forward(args.thread_fbid, args.from_thread, args.message_id)
    elif args.command == "direct-send-voice":
        client.guard_participant(client.direct_thread_info(args.thread_fbid), args.expect_participant)
        levels = [float(v) for v in args.levels.split(",")] if args.levels else [abs((i % 16) - 8) / 8 for i in range(64)]
        result = client.direct_send_voice(args.thread_fbid, args.file, args.duration, levels)
    elif args.command == "direct-live":
        result = client.direct_live(args.seconds, args.doc_id)
    elif args.command == "direct-edit":
        client.guard_participant(client.direct_thread_info(args.thread_fbid), args.expect_participant)
        result = client.direct_edit(args.thread_fbid, args.message_id, args.text)
    elif args.command == "direct-mute":
        client.guard_participant(client.direct_thread_info(args.thread_fbid), args.expect_participant)
        result = client.direct_mute(args.thread_fbid, args.seconds)
    elif args.command == "direct-send-media":
        client.guard_participant(client.direct_thread_info(args.thread_fbid), args.expect_participant)
        result = client.direct_send_media(args.thread_fbid, args.file, args.kind, args.reply_to)
    elif args.command == "direct-message-state":
        result = client.direct_message_state(args.thread_fbid, args.message_id)
    elif args.command == "direct-bundles":
        result = client.direct_bundles(args.thread_fbid, args.dir, args.module)
    elif args.command == "direct-unsend":
        client.guard_participant(client.direct_thread_info(args.thread_fbid), args.expect_participant)
        result = client.direct_unsend(args.thread_fbid, args.message_id)
    elif args.command == "profile-username":
        result = client.rest_profile_by_username(args.username)
    elif args.command == "profile-config":
        if args.from_html:
            html = Path(args.from_html).read_text()
        else:
            html = client.request_text("GET", BASE_URL + "/", headers=client._base_page_headers())
        if args.save_html:
            Path(args.save_html).write_text(html)
        # The bundles are public, so they load without the session's cookies.
        sources = [urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": client.user_agent}), timeout=30).read().decode("utf-8", "replace") for url in script_urls(html)]
        result = profile_config_report(html, sources)
    elif args.command == "search-people":
        html = Path(args.from_html).read_text() if args.from_html else client.request_text("GET", BASE_URL + "/", headers=client._base_page_headers())
        sources = [urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": client.user_agent}), timeout=30).read().decode("utf-8", "replace") for url in script_urls(html)]
        doc_id = next((ids["PolarisSearchBoxRefetchableQuery"] for ids in map(parse_doc_ids, sources) if "PolarisSearchBoxRefetchableQuery" in ids), None)
        if not doc_id:
            raise SystemExit("No PolarisSearchBoxRefetchableQuery in the homepage's bundles.")
        variables = {"data": {"context": "blended", "include_reel": "true", "query": args.query, "rank_token": "",
                              "search_session_id": str(uuid.uuid4()), "search_surface": "web_top_search"}, "hasQuery": True}
        page = client.graphql_post(doc_id, variables, friendly_name="PolarisSearchBoxRefetchableQuery",
                                   root_field_name="xdt_api__v1__fbsearch__topsearch_connection", endpoint="/graphql/query")
        connection = (page.get("data") or {}).get("xdt_api__v1__fbsearch__topsearch_connection") or {}
        result = {"errors": page.get("errors"), "doc_id": doc_id, "keys": sorted(connection.keys()),
                  "users": [{k: (u.get("user") or {}).get(k) for k in ("pk", "username", "full_name", "is_verified")} | {"pic": bool((u.get("user") or {}).get("profile_pic_url"))}
                            for u in connection.get("users") or []][:5]}
    elif args.command == "profile-page":
        config = json.loads(Path(args.config).read_text())
        page_html = client.request_text("GET", BASE_URL + f"/{urllib.parse.quote(args.username)}/", headers=client._base_page_headers())
        profile_id = profile_route_id(page_html)
        if not profile_id:
            raise SystemExit("The profile page has no route id (initialRouteInfo.route.rootView.props.id).")
        query = config["PolarisProfilePageContentQuery"]
        variables = {"id": profile_id, "enable_integrity_filters": True, **query["variables"]}
        page = client.graphql_post(query["doc_id"], variables, friendly_name="PolarisProfilePageContentQuery", endpoint="/graphql/query")
        user = (page.get("data") or {}).get("user") or {}
        result = {"errors": page.get("errors"), "profile_id": profile_id,
                  "user": {k: user.get(k) for k in ("pk", "username", "full_name", "is_verified", "media_count", "follower_count")}}
    elif args.command == "profile-posts":
        if args.config:
            config = json.loads(Path(args.config).read_text())
        else:
            html = client.request_text("GET", BASE_URL + "/", headers=client._base_page_headers())
            sources = [urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": client.user_agent}), timeout=30).read().decode("utf-8", "replace") for url in script_urls(html)]
            config = profile_config_report(html, sources)
        query = config["PolarisProfilePostsQuery"]
        variables = {
            "username": args.username,
            "data": {"count": 12, "include_reel_media_seen_timestamp": True, "include_relationship_info": True, "latest_besties_reel_media": True, "latest_reel_media": True},
            **query["variables"],
        }
        page = client.graphql_post(query["doc_id"], variables, friendly_name="PolarisProfilePostsQuery",
                                   root_field_name="xdt_api__v1__feed__user_timeline_graphql_connection", endpoint="/graphql/query")
        connection = ((page.get("data") or {}).get("xdt_api__v1__feed__user_timeline_graphql_connection") or {})
        result = {
            "errors": page.get("errors"),
            "posts": [{"code": e["node"].get("code"), "like_count": e["node"].get("like_count"),
                       "likes_hidden": e["node"].get("like_and_view_counts_disabled")} for e in connection.get("edges", [])],
            "has_next_page": (connection.get("page_info") or {}).get("has_next_page"),
        }
    elif args.command == "post-preview":
        info = client.rest_media_info(args.shortcode)
        items = info.get("items") or []
        # --raw-output prints the whole item (with --output, a fixture); otherwise what a post card needs.
        result = items[0] if args.raw_output and items else {"items": [summarize_post(i) for i in items]}
    elif args.command == "search-users":
        result = client.rest_search_users(args.query)
    elif args.command == "mention-search":
        result = client.rest_story_mention_search(args.query)
    elif args.command == "story-seen":
        result = client.story_seen(args.reel_id, args.media_id, args.owner_id, args.taken_at, args.seen_at, args.story_username)
    elif args.command == "force-story-seen":
        result = client.force_story_seen(args.story_owner_id, args.story_username)
    elif args.command == "like-media":
        result = client.set_media_liked(args.media_id, True, args.tracking_token, args.container_module)
    elif args.command == "unlike-media":
        result = client.set_media_liked(args.media_id, False, args.tracking_token, "")
    elif args.command == "like-story":
        result = client.set_story_liked(args.media_id, True, args.story_username)
    elif args.command == "unlike-story":
        result = client.set_story_liked(args.media_id, False, args.story_username)
    elif args.command in ("follow", "unfollow"):
        result = client.set_user_followed(args.user_id, args.command == "follow")
    elif args.command == "upload-story-image":
        reel_mentions = build_reel_mentions(
            client,
            args.mention,
            args.mention_user_id,
            args.reel_mentions_json,
            args.mention_x,
            args.mention_y,
            args.mention_width,
            args.mention_height,
            args.mention_rotation,
        )
        result = client.upload_story_image(args.image, args.width, args.height, args.caption, reel_mentions, args.close_friends)
        if reel_mentions:
            result["reel_mentions"] = reel_mentions
    elif args.command == "delete-story":
        result = client.delete_story(args.media_id, args.video)
    elif args.command == "graphql":
        variables = load_variables(args.variables)
        result = client.graphql_post(args.doc_id, variables) if args.post else client.graphql_get(args.doc_id, variables)
    else:
        raise SystemExit(f"Unknown command: {args.command}")

    write_output(args.output, result)
    if args.save_credentials:
        write_output(args.save_credentials, client.exported_credentials())
    print_json(result, raw=args.raw_output)


if __name__ == "__main__":
    main()
