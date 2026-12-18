#!/usr/bin/env python3
"""Probe Bluesky/atproto API responses using the app's simulator OAuth session.

The default credential source reads the same UserDefaults fallback blob that the
debug simulator build uses when Keychain writes are unavailable. The script never
prints token values; use --output to save raw service responses for fixtures.
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import json
import secrets
import plistlib
import re
import subprocess
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

from cryptography.hazmat.primitives.asymmetric import ec, utils
from cryptography.hazmat.primitives.asymmetric.ec import EllipticCurvePrivateKey
from cryptography.hazmat.primitives import hashes


BUNDLE_ID = "tech.stupid.StupidSocial"
FALLBACK_KEY_PREFIX = f"{BUNDLE_ID}.credentials.bluesky"
# Bluesky chat lives on its own service; the PDS forwards `chat.bsky.*` calls to it when asked with this header.
# The OAuth session needs the `transition:chat.bsky` scope for them.
CHAT_PROXY = "did:web:api.bsky.chat#bsky_chat"
USER_AGENT = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.3 Mobile/15E148 Safari/604.1"


@dataclass
class Credentials:
    access_token: str
    refresh_token: str
    did: str
    handle: str | None
    pds_url: str
    auth_server_url: str
    scope: str
    dpop_private_key: bytes
    expires_at: float | None
    auth_nonce: str | None = None
    resource_nonce: str | None = None


def base64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).decode().rstrip("=")


def decode_base64(value: str) -> bytes:
    padding = "=" * (-len(value) % 4)
    return base64.b64decode(value + padding)


def json_base64url(value: dict[str, Any]) -> str:
    return base64url(json.dumps(value, separators=(",", ":"), sort_keys=True).encode())


def load_simulator_credentials(account_id: str | None) -> Credentials:
    """Reads the debug build's UserDefaults fallback for a Bluesky account (`bluesky-<uuid>`, or the legacy
    unscoped `bluesky` item)."""
    container = subprocess.check_output(
        ["xcrun", "simctl", "get_app_container", "booted", BUNDLE_ID, "data"],
        text=True,
    ).strip()
    with open(Path(container) / "Library/Preferences" / f"{BUNDLE_ID}.plist", "rb") as handle:
        prefs = plistlib.load(handle)
    keys = sorted(
        key
        for key in prefs
        if key.startswith(FALLBACK_KEY_PREFIX) and key.endswith(".localFallback")
        and (account_id is None or key == f"{BUNDLE_ID}.credentials.{account_id}.localFallback")
    )
    if not keys:
        raise SystemExit("No Bluesky credentials in the booted simulator. Sign in to Bluesky in the app first.")
    if len(keys) > 1:
        names = ", ".join(key.removeprefix(f"{BUNDLE_ID}.credentials.").removesuffix(".localFallback") for key in keys)
        raise SystemExit(f"Several Bluesky accounts; pass --account-id ({names}).")
    raw = prefs[keys[0]]
    value = json.loads(raw if isinstance(raw, (bytes, str)) else json.dumps(raw))
    return Credentials(
        access_token=value["accessToken"],
        refresh_token=value["refreshToken"],
        did=value["did"],
        handle=value.get("handle"),
        pds_url=value["pdsURL"].rstrip("/"),
        auth_server_url=value["authServerURL"].rstrip("/"),
        scope=value["scope"],
        dpop_private_key=decode_base64(value["dpopPrivateKey"]),
        expires_at=value.get("expiresAt"),
        auth_nonce=value.get("authNonce"),
        resource_nonce=value.get("resourceNonce"),
    )


SESSION_FILE = Path(__file__).resolve().parent.parent / "logs" / "bluesky-session.json"


def credentials_from_json(value: dict[str, Any]) -> Credentials:
    return Credentials(
        access_token=value["accessToken"],
        refresh_token=value["refreshToken"],
        did=value["did"],
        handle=value.get("handle"),
        pds_url=value["pdsURL"].rstrip("/"),
        auth_server_url=value["authServerURL"].rstrip("/"),
        scope=value["scope"],
        dpop_private_key=decode_base64(value["dpopPrivateKey"]),
        expires_at=value.get("expiresAt"),
        auth_nonce=value.get("authNonce"),
        resource_nonce=value.get("resourceNonce"),
    )


def load_credentials(account_id: str | None, source: str) -> Credentials:
    """`fallback`: the UserDefaults fallback item; `keychain`: the simulator keychain item (scripts/sim_keychain.py,
    SIM_UDID picks the simulator), read only; `session`: logs/bluesky-session.json, which `refresh` writes."""
    if source == "session":
        if not SESSION_FILE.exists():
            raise SystemExit(f"No {SESSION_FILE}; run `refresh --credentials keychain` first.")
        return credentials_from_json(json.loads(SESSION_FILE.read_text()))
    if source == "keychain":
        import sim_keychain

        return credentials_from_json(sim_keychain.load_credentials("bluesky", account_id))
    return load_simulator_credentials(account_id)


def refresh_session(credentials: Credentials) -> None:
    """Refreshes the tokens and saves them to logs/bluesky-session.json (0600). The PDS rotates the refresh token,
    so the session this was read from (such as the simulator's) can't refresh any more: sign in to Bluesky again
    there, or copy the saved session into the app."""
    endpoint = f"{credentials.auth_server_url}/oauth/token"
    form = urllib.parse.urlencode(
        {"grant_type": "refresh_token", "refresh_token": credentials.refresh_token, "client_id": CLIENT_ID}
    ).encode()
    nonce = credentials.auth_nonce
    for _ in range(2):
        proof = dpop_proof(method="POST", url=endpoint, raw_private_key=credentials.dpop_private_key, nonce=nonce, access_token=None)
        req = urllib.request.Request(
            endpoint,
            method="POST",
            data=form,
            headers={"content-type": "application/x-www-form-urlencoded", "dpop": proof, "user-agent": USER_AGENT},
        )
        try:
            with urllib.request.urlopen(req, timeout=30) as response:
                token = json.loads(response.read())
                nonce = response.headers.get("DPoP-Nonce") or nonce
                break
        except urllib.error.HTTPError as error:
            fresh = error.headers.get("DPoP-Nonce")
            body = error.read().decode(errors="replace")
            if fresh and "use_dpop_nonce" in body and fresh != nonce:
                nonce = fresh
                continue
            raise SystemExit(f"HTTP {error.code} refreshing: {json.loads(body).get('error') if body.startswith('{') else body[:200]}") from error
    value = {
        "accessToken": token["access_token"],
        "refreshToken": token["refresh_token"],
        "did": credentials.did,
        "handle": credentials.handle,
        "pdsURL": credentials.pds_url,
        "authServerURL": credentials.auth_server_url,
        "scope": token.get("scope", credentials.scope),
        "dpopPrivateKey": base64.b64encode(credentials.dpop_private_key).decode(),
        "expiresAt": time.time() + int(token.get("expires_in", 3600)),
        "authNonce": nonce,
    }
    SESSION_FILE.parent.mkdir(parents=True, exist_ok=True)
    SESSION_FILE.touch(mode=0o600)
    SESSION_FILE.write_text(json.dumps(value))
    print(f"Refreshed; saved to {SESSION_FILE} (expires in {token.get('expires_in')} s)")


def private_key(raw: bytes) -> EllipticCurvePrivateKey:
    return ec.derive_private_key(int.from_bytes(raw, "big"), ec.SECP256R1())


def public_jwk(key: EllipticCurvePrivateKey) -> dict[str, str]:
    numbers = key.public_key().public_numbers()
    return {
        "kty": "EC",
        "crv": "P-256",
        "x": base64url(numbers.x.to_bytes(32, "big")),
        "y": base64url(numbers.y.to_bytes(32, "big")),
    }


def dpop_proof(
    *,
    method: str,
    url: str,
    raw_private_key: bytes,
    nonce: str | None,
    access_token: str | None,
) -> str:
    key = private_key(raw_private_key)
    header = {"typ": "dpop+jwt", "alg": "ES256", "jwk": public_jwk(key)}
    payload: dict[str, Any] = {
        "jti": secrets.token_urlsafe(16),
        "htm": method.upper(),
        "htu": url,
        "iat": int(time.time()),
    }
    if nonce:
        payload["nonce"] = nonce
    if access_token:
        payload["ath"] = base64url(hashlib.sha256(access_token.encode()).digest())

    signing_input = f"{json_base64url(header)}.{json_base64url(payload)}"
    signature_der = key.sign(signing_input.encode(), ec.ECDSA(hashes.SHA256()))
    r, s = utils.decode_dss_signature(signature_der)
    signature = r.to_bytes(32, "big") + s.to_bytes(32, "big")
    return f"{signing_input}.{base64url(signature)}"


def request_json(
    *,
    credentials: Credentials,
    method: str,
    url: str,
    query: dict[str, str] | None = None,
    body: dict[str, Any] | None = None,
    proxy: str | None = None,
    retry_nonce: bool = True,
) -> Any:
    if query:
        url = f"{url}?{urllib.parse.urlencode(query)}"
    proof = dpop_proof(
        method=method,
        url=url,
        raw_private_key=credentials.dpop_private_key,
        nonce=credentials.resource_nonce,
        access_token=credentials.access_token,
    )
    encoded_body = json.dumps(body, separators=(",", ":")).encode() if body is not None else None
    headers = {
        "accept": "application/json",
        "authorization": f"DPoP {credentials.access_token}",
        "dpop": proof,
        "user-agent": USER_AGENT,
    }
    if encoded_body is not None:
        headers["content-type"] = "application/json"
    if proxy:
        headers["atproto-proxy"] = proxy
    req = urllib.request.Request(
        url,
        method=method,
        data=encoded_body,
        headers=headers,
    )
    try:
        with urllib.request.urlopen(req, timeout=30) as response:
            nonce = response.headers.get("DPoP-Nonce")
            if nonce:
                credentials.resource_nonce = nonce
            response_body = response.read()
            return json.loads(response_body) if response_body else {}
    except urllib.error.HTTPError as error:
        nonce = error.headers.get("DPoP-Nonce")
        if retry_nonce and error.code == 401 and nonce:
            credentials.resource_nonce = nonce
            return request_json(credentials=credentials, method=method, url=url, body=body, proxy=proxy, retry_nonce=False)
        body = error.read().decode(errors="replace")
        raise SystemExit(f"HTTP {error.code} {url}\n{body}") from error


def write_output(value: Any, output: Path | None) -> None:
    if output is None:
        print(json.dumps(value, indent=2, sort_keys=True))
        return
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n")
    print(f"Wrote {output}")


def summarize_notifications(value: dict[str, Any]) -> None:
    notifications = value.get("notifications", [])
    print(f"notifications: {len(notifications)}")
    for item in notifications[:20]:
        author = item.get("author", {}).get("handle") or item.get("author", {}).get("did")
        text = item.get("record", {}).get("text") or ""
        subject = item.get("reasonSubject") or item.get("uri")
        print(f"- {item.get('reason')} from {author}: {subject} {text[:80]!r}")


CLIENT_ID = "https://stupidtech.net/stupid-social/oauth/client-metadata.json"


def token_nonce_probe(*, auth_server_url: str, stale_nonce: str) -> None:
    """Shows how the token endpoint treats a DPoP nonce the server no longer accepts.

    Uses a throwaway DPoP key and an invalid refresh token, so it never touches a real session:
    the first request sends `stale_nonce` (as the app's refresh does with the nonce saved at
    sign-in), the second retries with the nonce the server returned.
    """
    raw_key = secrets.token_bytes(32)
    endpoint = f"{auth_server_url.rstrip('/')}/oauth/token"
    form = urllib.parse.urlencode(
        {"grant_type": "refresh_token", "refresh_token": "invalid-probe-token", "client_id": CLIENT_ID}
    ).encode()

    def attempt(label: str, nonce: str | None) -> str | None:
        proof = dpop_proof(method="POST", url=endpoint, raw_private_key=raw_key, nonce=nonce, access_token=None)
        req = urllib.request.Request(
            endpoint,
            method="POST",
            data=form,
            headers={"content-type": "application/x-www-form-urlencoded", "dpop": proof, "user-agent": USER_AGENT},
        )
        try:
            with urllib.request.urlopen(req, timeout=30) as response:
                status, headers, body = response.status, response.headers, response.read()
        except urllib.error.HTTPError as error:
            status, headers, body = error.code, error.headers, error.read()
        try:
            detail = json.loads(body)
        except json.JSONDecodeError:
            detail = {"body": body[:200].decode(errors="replace")}
        fresh = headers.get("DPoP-Nonce")
        print(
            f"{label}: HTTP {status} error={detail.get('error')!r} "
            f"description={detail.get('error_description')!r} dpop_nonce_header={'yes' if fresh else 'no'}"
        )
        return fresh

    fresh = attempt("stale nonce", stale_nonce)
    if fresh:
        attempt("fresh nonce", fresh)


def mark_notifications_seen(*, credentials: Credentials, seen_at: str | None = None) -> Any:
    timestamp = seen_at or datetime.now(timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")
    return request_json(
        credentials=credentials,
        method="POST",
        url=f"{credentials.pds_url}/xrpc/app.bsky.notification.updateSeen",
        body={"seenAt": timestamp},
    )


def chat(
    credentials: Credentials,
    method: str,
    name: str,
    *,
    query: dict[str, str] | None = None,
    body: dict[str, Any] | None = None,
) -> Any:
    """A `chat.bsky.*` call, through the PDS to the chat service."""
    if "transition:chat.bsky" not in credentials.scope.split():
        raise SystemExit("This session lacks the transition:chat.bsky scope; sign in to Bluesky again in the app.")
    return request_json(
        credentials=credentials,
        method=method,
        url=f"{credentials.pds_url}/xrpc/{name}",
        query=query,
        body=body,
        proxy=CHAT_PROXY,
    )


def member_name(member: dict[str, Any]) -> str:
    return member.get("displayName") or member.get("handle") or member.get("did", "?")


def summarize_convos(value: dict[str, Any], viewer: str) -> None:
    """Shape only: members, counts and message kinds, never message text."""
    convos = value.get("convos", [])
    print(f"convos: {len(convos)} cursor={'yes' if value.get('cursor') else 'no'}")
    for convo in convos:
        others = [member_name(m) for m in convo.get("members", []) if m.get("did") != viewer]
        last = convo.get("lastMessage") or {}
        print(
            f"- {convo.get('id')} with {', '.join(others)} status={convo.get('status')} muted={convo.get('muted')} "
            f"unread={convo.get('unreadCount')} last={last.get('$type', '-').split('#')[-1]} at {last.get('sentAt')} "
            f"from_viewer={last.get('sender', {}).get('did') == viewer} "
            f"kind={(convo.get('kind') or {}).get('$type', '-').split('#')[-1]} members={len(convo.get('members', []))}"
        )


def summarize_messages(value: dict[str, Any], viewer: str, show_text: bool) -> None:
    messages = value.get("messages", [])
    print(f"messages: {len(messages)} cursor={'yes' if value.get('cursor') else 'no'}")
    for message in messages:
        kind = message.get("$type", "?").split("#")[-1]
        own = message.get("sender", {}).get("did") == viewer
        reactions = [r.get("value") for r in message.get("reactions") or []]
        embed = (message.get("embed") or {}).get("$type")
        text = repr(message.get("text", "")[:80]) if show_text and own else f"<{len(message.get('text', ''))} chars>"
        reply = message.get("replyTo") or {}
        reply_desc = f" reply_to={reply.get('$type', '?').split('#')[-1]}:{reply.get('id')}" if reply else ""
        data = (message.get("data") or {}).get("$type")
        data_desc = f" data={data.split('#')[-1]}" if data else ""
        facet_types = sorted({f.get("$type", "?").split("#")[-1] for facet in message.get("facets") or [] for f in facet.get("features", [])})
        print(f"- {message.get('id')} {kind} own={own} at {message.get('sentAt')} reactions={reactions} embed={embed} facets={facet_types}{reply_desc}{data_desc} {text}")
    related = value.get("relatedProfiles")
    print(f"relatedProfiles: {len(related) if related is not None else 'absent'}")


def link_facets(text: str) -> list[dict[str, Any]]:
    """`app.bsky.richtext.facet#link` for each http(s) URL, by UTF-8 byte offsets."""
    facets = []
    for match in re.finditer(r"https?://[^\s]+", text):
        url = match.group(0).rstrip(".,;:!?)")
        start = len(text[: match.start()].encode())
        facets.append({
            "index": {"byteStart": start, "byteEnd": start + len(url.encode())},
            "features": [{"$type": "app.bsky.richtext.facet#link", "uri": url}],
        })
    return facets


PUBLIC_APPVIEW = "https://public.api.bsky.app/xrpc"


def public_get(name: str, query: dict[str, str]) -> Any:
    url = f"{PUBLIC_APPVIEW}/{name}?{urllib.parse.urlencode(query)}"
    with urllib.request.urlopen(urllib.request.Request(url, headers={"Accept": "application/json"}), timeout=20) as response:
        return json.loads(response.read())


def post_preview(link: str | None, output: Path | None) -> None:
    """A post as chats draw it, from the public AppView without signing in: the handle in the link resolves to a
    DID (`com.atproto.identity.resolveHandle`), since `getPosts` answers a handle in an at:// URI with an error."""
    match = re.match(r"https://(?:www\.)?bsky\.app/profile/([^/]+)/post/([A-Za-z0-9]+)", link or "")
    if not match:
        raise SystemExit("Pass --url https://bsky.app/profile/<handle or did>/post/<rkey>.")
    actor, rkey = match.groups()
    did = actor if actor.startswith("did:") else public_get("com.atproto.identity.resolveHandle", {"handle": actor})["did"]
    value = public_get("app.bsky.feed.getPosts", {"uris": f"at://{did}/app.bsky.feed.post/{rkey}"})
    if output:
        write_output(value, output)
    for post in value.get("posts", []):
        embed = post.get("embed") or {}
        author = post.get("author") or {}
        print(json.dumps({
            "uri": post.get("uri"),
            "author": {k: author.get(k) for k in ("handle", "displayName")} | {"avatar": bool(author.get("avatar")), "verified": (author.get("verification") or {}).get("verifiedStatus")},
            "createdAt": (post.get("record") or {}).get("createdAt"),
            "text_length": len((post.get("record") or {}).get("text") or ""),
            "embed": embed.get("$type"),
            "media": embed.get("media", {}).get("$type") if embed.get("$type", "").endswith("recordWithMedia#view") else None,
            "counts": {k: post.get(k) for k in ("replyCount", "repostCount", "quoteCount", "likeCount")},
        }, indent=2))


def main() -> None:
    parser = argparse.ArgumentParser(description="Fetch Bluesky API responses using simulator OAuth credentials.")
    parser.add_argument(
        "command",
        choices=[
            "notifications", "load-notifications", "post-thread", "profile", "token-nonce",
            "convos", "convo", "messages", "send", "mark-read", "react", "unreact", "mute", "unmute",
            "post-preview", "refresh", "members", "log",
        ],
    )
    parser.add_argument(
        "--credentials",
        choices=["fallback", "keychain", "session"],
        default="fallback",
        help="Where the session comes from: the UserDefaults fallback, the simulator keychain (read only), or "
        "logs/bluesky-session.json from `refresh`.",
    )
    parser.add_argument("--reply-to", help="send: the id of the message to reply to (chat.bsky.convo.defs#replyRef).")
    parser.add_argument("--embed-uri", help="send: an at:// post URI to share (app.bsky.embed.record); needs --embed-cid.")
    parser.add_argument("--embed-cid", help="send: the shared post's CID.")
    parser.add_argument("--facets", action="store_true", help="send: add link facets for URLs in --text, as bsky.app does.")
    parser.add_argument("--url", help="post-preview: a bsky.app post link, /profile/<handle or did>/post/<rkey>.")
    parser.add_argument("--account-id", help="The app's account id (bluesky-<uuid>) when several are signed in.")
    parser.add_argument("--output", type=Path, help="Write raw JSON response to this path.")
    parser.add_argument("--limit", type=int, default=50)
    parser.add_argument("--uri", help="Post URI for post-thread. Defaults to first notification reasonSubject/uri.")
    parser.add_argument("--actor", help="Actor DID/handle for profile. Defaults to the signed-in DID.")
    parser.add_argument("--summary", action="store_true", help="Print a compact response summary instead of raw JSON.")
    parser.add_argument("--auth-server", default="https://bsky.social", help="Authorization server for token-nonce.")
    parser.add_argument(
        "--stale-nonce",
        default="probe-stale-nonce",
        help="Nonce to send first in token-nonce, standing in for one saved at sign-in.",
    )
    parser.add_argument("--status", choices=["accepted", "request"], help="convos: only accepted chats or requests.")
    parser.add_argument("--cursor", help="convos/messages: the page after this cursor.")
    parser.add_argument("--convo", help="Chat id for convo, messages, send, mark-read, react and unreact.")
    parser.add_argument("--message", help="Message id for mark-read (defaults to the newest), react and unreact.")
    parser.add_argument("--text", help="send: the message text.")
    parser.add_argument("--emoji", help="react/unreact: the emoji.")
    parser.add_argument(
        "--expect-member",
        help="send/mark-read/react/unreact/mute/unmute: the other member's handle; refuses to write to any other chat.",
    )
    parser.add_argument("--show-text", action="store_true", help="messages: print the text of the viewer's own messages.")
    args = parser.parse_args()

    if args.command == "token-nonce":
        token_nonce_probe(auth_server_url=args.auth_server, stale_nonce=args.stale_nonce)
        return

    if args.command == "post-preview":
        post_preview(args.url, args.output)
        return

    credentials = load_credentials(args.account_id, args.credentials)
    viewer = credentials.did

    if args.command == "refresh":
        refresh_session(credentials)
        return

    if args.command == "log":
        query = {"cursor": args.cursor} if args.cursor else None
        value = chat(credentials, "GET", "chat.bsky.convo.getLog", query=query)
        if not args.summary:
            write_output(value, args.output)
            return
        logs = value.get("logs", [])
        print(f"logs: {len(logs)} cursor={value.get('cursor')}")
        for entry in logs[-30:]:
            message = entry.get("message") or {}
            print(f"- {entry.get('$type', '?').split('#')[-1]} convo={entry.get('convoId')} rev={entry.get('rev')} message={message.get('id')}")
        return

    if args.command == "convos":
        query = {"limit": str(args.limit)}
        if args.status:
            query["status"] = args.status
        if args.cursor:
            query["cursor"] = args.cursor
        value = chat(credentials, "GET", "chat.bsky.convo.listConvos", query=query)
        summarize_convos(value, viewer) if args.summary else write_output(value, args.output)
        return

    if args.command in {"convo", "messages", "members", "send", "mark-read", "react", "unreact", "mute", "unmute"}:
        if not args.convo:
            raise SystemExit("Pass --convo.")
        convo = chat(credentials, "GET", "chat.bsky.convo.getConvo", query={"convoId": args.convo})["convo"]
        if args.command == "convo":
            summarize_convos({"convos": [convo]}, viewer) if args.summary else write_output(convo, args.output)
            return
        if args.command == "members":
            query = {"convoId": args.convo, "limit": str(args.limit)}
            if args.cursor:
                query["cursor"] = args.cursor
            value = chat(credentials, "GET", "chat.bsky.convo.getConvoMembers", query=query)
            if not args.summary:
                write_output(value, args.output)
                return
            print(f"members: {len(value.get('members', []))} cursor={'yes' if value.get('cursor') else 'no'}")
            for member in value.get("members", []):
                kind = member.get("kind") or {}
                print(f"- {member.get('did')} viewer={member.get('did') == viewer} kind={kind.get('$type', '-').split('#')[-1]} role={kind.get('role')}")
            return
        if args.command == "messages":
            query = {"convoId": args.convo, "limit": str(args.limit)}
            if args.cursor:
                query["cursor"] = args.cursor
            value = chat(credentials, "GET", "chat.bsky.convo.getMessages", query=query)
            summarize_messages(value, viewer, args.show_text) if args.summary else write_output(value, args.output)
            return

        others = [m.get("handle") for m in convo.get("members", []) if m.get("did") != viewer]
        if not args.expect_member or others != [args.expect_member]:
            raise SystemExit(f"Refusing to write: pass --expect-member matching the chat's other member ({len(others)} others).")
        if args.command == "send":
            if not args.text:
                raise SystemExit("Pass --text.")
            message: dict[str, Any] = {"text": args.text}
            if args.reply_to:
                message["replyTo"] = {"messageId": args.reply_to}
            if args.embed_uri:
                if not args.embed_cid:
                    raise SystemExit("Pass --embed-cid with --embed-uri.")
                message["embed"] = {"$type": "app.bsky.embed.record", "record": {"uri": args.embed_uri, "cid": args.embed_cid}}
            if args.facets:
                message["facets"] = link_facets(args.text)
            value = chat(credentials, "POST", "chat.bsky.convo.sendMessage", body={"convoId": args.convo, "message": message})
        elif args.command in {"mute", "unmute"}:
            name = "chat.bsky.convo.muteConvo" if args.command == "mute" else "chat.bsky.convo.unmuteConvo"
            value = chat(credentials, "POST", name, body={"convoId": args.convo})
            print("muted now:", value.get("convo", {}).get("muted"))
            return
        elif args.command == "mark-read":
            body = {"convoId": args.convo}
            if args.message:
                body["messageId"] = args.message
            value = chat(credentials, "POST", "chat.bsky.convo.updateRead", body=body)
        else:
            if not args.message or not args.emoji:
                raise SystemExit("Pass --message and --emoji.")
            name = "chat.bsky.convo.addReaction" if args.command == "react" else "chat.bsky.convo.removeReaction"
            value = chat(credentials, "POST", name, body={"convoId": args.convo, "messageId": args.message, "value": args.emoji})
        write_output(value, args.output)
        return


    if args.command in {"notifications", "load-notifications"}:
        value = request_json(
            credentials=credentials,
            method="GET",
            url=f"{credentials.pds_url}/xrpc/app.bsky.notification.listNotifications",
            query={"limit": str(args.limit)},
        )
        if args.command == "load-notifications":
            mark_notifications_seen(credentials=credentials)
            value = {"notifications": value.get("notifications", []), "marked_seen": True}
        if args.summary:
            summarize_notifications(value)
        else:
            write_output(value, args.output)
        return

    if args.command == "post-thread":
        uri = args.uri
        if uri is None:
            notifications = request_json(
                credentials=credentials,
                method="GET",
                url=f"{credentials.pds_url}/xrpc/app.bsky.notification.listNotifications",
                query={"limit": str(args.limit)},
            ).get("notifications", [])
            uri = next((item.get("reasonSubject") or item.get("uri") for item in notifications if item.get("reasonSubject") or item.get("uri")), None)
        if uri is None:
            raise SystemExit("No post URI available. Pass --uri.")
        value = request_json(
            credentials=credentials,
            method="GET",
            url=f"{credentials.pds_url}/xrpc/app.bsky.feed.getPostThread",
            query={"uri": uri, "depth": "0"},
        )
        write_output(value, args.output)
        return

    actor = args.actor or credentials.did
    value = request_json(
        credentials=credentials,
        method="GET",
        url=f"{credentials.pds_url}/xrpc/app.bsky.actor.getProfile",
        query={"actor": actor},
    )
    write_output(value, args.output)


if __name__ == "__main__":
    main()
