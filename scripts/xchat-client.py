#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12"
# dependencies = ["cryptography>=45", "pynacl>=1.5", "websockets>=13"]
# ///

"""Probe X Chat (XChat), X's end-to-end encrypted DMs, with the cookies the X probe uses.

Unlike the other probes this one has dependencies, run through uv: Python's standard library has no
P-256 or libsodium. Juicebox key recovery runs through the official JS SDK under bun
(scripts/xchat-juicebox-recover.ts).

Recovered private keys are written to logs/xchat-keys.json (0600, gitignored) so decryption can be
iterated without spending PIN guesses. Message contents are never printed unless --show-text is passed.
"""

from __future__ import annotations

import argparse
import base64
import importlib.util
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request
from typing import Any

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
KEYS_PATH = os.path.join(ROOT, "logs", "xchat-keys.json")
GRAPHQL_URL = "https://x.com/i/api/graphql"
# Every received event uses signature version 7: "MessageCreateEvent,<message_id>,<sender_id>,<conversation_id>,
# <key_version>,<unpadded base64 contents>", with no "signature_version=" suffix below version 9.
SIGNATURE_VERSION = "7"
# MessageSentFrom.ConversationScreenComposer, as the web composer sends.
SENT_FROM_COMPOSER = 1
# MessageSentFrom.MessageForwardSheet, which X's forward sheet sends.
SENT_FROM_FORWARD_SHEET = 5
# MediaType AUDIO: the type X's voice recorder gives its recordings; a picked audio file goes as FILE (5).
VOICE_MEDIA_TYPE = 4
# GetConversationPageQuery returns events older than min_local_sequence_id, so the newest page starts above every id.
NEWEST_SEQUENCE_ID = str(2**63 - 1)

OPS = {
    "GetInitialXChatPageQuery": "Q4Mw0C6YcnjJac21wq-5NA",
    "GetInboxPageRequestQuery": "txrXftx8RcSvw9jCjwRZWA",
    "GetConversationPageQuery": "GX9ZijkxG8AqRMQVD7hMnQ",
    "GetMessageEventsPageQuery": "8ds29Y40jrxh_MZDbqWy0A",
    "GetPublicKeysQuery": "C-YphxeIcPLOGtFNGhkuOw",
    "SendMessageCreateMutation": "TWRPP7gnKwV_R8-tE-Dd3Q",
    "SendMessageEventMutation": "G7WwJGKvTBVb-BXhZNSVMw",
    "DeleteMessageMutation": "4gsDQKEmYkOtvsSIpHXdQA",
    "GenerateXChatTokenMutation": "Qh3fZRjPPtPoHYR_2sCZsA",
    "InitializeXChatMediaUploadMutation": "6M543IPabOfZm7-yyIczdw",
    "FinalizeXChatMediaUploadMutation": "3O4jPQ2hwW9LbqCc-wFmqA",
    # From the X Chat embed app (https://chat.x.com/embed-v1.json → abs.twimg.com/x-web/xchat/embed/, its dm-core
    # asset), observed 2026-11-13.
    "MuteConversationMutation": "9hq3baCBRMAG9JuLtb0ubg",
    "UnmuteConversationMutation": "UCN8vZu2Mui2iDY0MSYfLA",
    "ArchiveConversationMutation": "gej8xsEgeXQlYu4Oydkpfg",
    "UnarchiveConversationMutation": "JIPT6zWrta18X6OEgl5Xhw",
}
SOCKET_URL = "wss://chat-ws.x.com/ws?token="
# Message{2: MessageInstruction{2: KeepAliveInstruction{}}}, which X's client sends every 30 s.
KEEP_ALIVE = bytes([12, 0, 2, 12, 0, 2, 0, 0, 0])
INSTRUCTIONS = {
    1: "pullMessages",
    2: "keepAlive",
    3: "pullMessagesFinished",
    4: "pinReminder",
    5: "switchToHybridPull",
    6: "displayTemporaryPasscode",
    7: "deviceEnrollment",
    8: "migrateUserMetadata",
    9: "messageRequestInfo",
    10: "xNumberPrompt",
    11: "openInbox",
}


def load_x_probe() -> Any:
    spec = importlib.util.spec_from_file_location("x_web_client", os.path.join(ROOT, "scripts", "x-web-client.py"))
    module = importlib.util.module_from_spec(spec)
    assert spec.loader
    spec.loader.exec_module(module)
    return module


x_probe = load_x_probe()


class XChatClient:
    def __init__(self, credentials: dict[str, Any]) -> None:
        self.x = x_probe.XWebClient(credentials)

    def query(self, name: str, variables: dict[str, Any]) -> Any:
        query = urllib.parse.urlencode({"variables": json.dumps(variables, separators=(",", ":"))})
        return self.x.request_json("GET", f"{GRAPHQL_URL}/{OPS[name]}/{name}?{query}")

    def mutation(self, name: str, variables: dict[str, Any]) -> Any:
        body = json.dumps({"queryId": OPS[name], "variables": variables}, separators=(",", ":")).encode()
        headers = self.x.headers()
        headers["Content-Type"] = "application/json"
        request = urllib.request.Request(f"{GRAPHQL_URL}/{OPS[name]}/{name}", data=body, headers=headers, method="POST")
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                return json.loads(response.read())
        except urllib.error.HTTPError as exc:
            raise SystemExit(f"HTTP {exc.code} {name}\n{exc.read().decode('utf-8', 'replace')[:1200]}") from exc

    def conversation_state(self, conversation_id: str, keys: dict[str, Any]) -> dict[str, Any]:
        """Participants, token and conversation keys for one conversation, from the initial page."""
        page = self.initial_page()["data"]["get_initial_chat_page"]
        item = next((i for i in page["items"] if i["conversation_detail"]["conversation_id"] == conversation_id), None)
        if item is None:
            raise SystemExit("Conversation is not in the first inbox page")
        events = [thrift(base64.b64decode(e)) for e in item.get("latest_message_events") or []]
        key_events = [thrift(base64.b64decode(e)) for e in item.get("latest_conversation_key_change_events") or []]
        conversation_keys = self.conversation_keys(key_events, keys)
        tokens = [e[5] for e in sorted(events, key=lambda e: int(text(e.get(1)) or 0)) if 5 in e]
        participants = [
            {
                "id": (pr.get("result") or {}).get("rest_id"),
                "screen_name": ((pr.get("result") or {}).get("core") or {}).get("screen_name"),
            }
            for pr in item["conversation_detail"].get("participants_results") or []
        ]
        return {"item": item, "events": events, "keys": conversation_keys, "token": tokens[-1] if tokens else None, "participants": participants}

    @staticmethod
    def conversation_keys(key_events: list[dict[int, Any]], keys: dict[str, Any]) -> dict[str, bytes]:
        me = keys["user_id"].encode()
        found: dict[str, bytes] = {}
        for event in key_events:
            change = event.get(7, {}).get(3)
            for participant in (change or {}).get(2, []):
                if participant.get(1) == me:
                    found[text(change[1])] = unwrap_conversation_key(keys["identity_private"], participant[2])
        return found

    def conversation_page(self, conversation_id: str, min_sequence_id: str = NEWEST_SEQUENCE_ID) -> Any:
        return self.query(
            "GetConversationPageQuery",
            {"conversation_id": conversation_id, "min_local_sequence_id": min_sequence_id, "min_conversation_key_version": "0"},
        )

    def signature(self, keys: dict[str, Any], payload: str) -> bytes:
        public_key = keys["public_key"]
        return encode_struct(
            [
                (1, 11, sign(keys["signing_private"], payload)),
                (2, 11, keys["version"]),
                (3, 11, SIGNATURE_VERSION),
                (4, 11, public_key["signing_public_key"]),
                (5, 15, (12, [[(1, 11, keys["user_id"]), (2, 11, keys["version"]), (3, 11, public_key["signing_public_key"])]])),
            ]
        )

    def checked_state(self, conversation_id: str, expect_participant: str, keys: dict[str, Any]) -> dict[str, Any]:
        state = self.conversation_state(conversation_id, keys)
        names = [p["screen_name"] for p in state["participants"]]
        if expect_participant.lower() not in [n.lower() for n in names if n]:
            raise SystemExit(f"Refusing to send: participants are {names}, expected {expect_participant}")
        return state

    def send_entry(
        self,
        conversation_id: str,
        expect_participant: str,
        entry: list[tuple[int, int, Any]],
        message_id: str | None = None,
        media_hashes: list[bytes] | None = None,
    ) -> dict[str, Any]:
        """Encrypts, franks, signs and sends one MessageEntryContents as a MessageCreateEvent. Franking covers each
        attachment's plaintext SHA-256 (verified against received media messages, whose franking has no field 3)."""
        import uuid

        import nacl.utils

        keys = load_keys()
        state = self.checked_state(conversation_id, expect_participant, keys)
        version = max(state["keys"], key=int)
        conversation_key = state["keys"][version]
        message_id = message_id or str(uuid.uuid4())
        plaintext = encode_struct([(1, 12, entry)])
        contents = seal(conversation_key, plaintext)
        nonce = nacl.utils.random(32)
        tag = franking_tag(plaintext, nonce, message_id, conversation_id, media_hashes or [])
        franking = [(1, 11, tag), (2, 11, seal(conversation_key, nonce))]
        create_event = encode_struct(
            [
                (100, 11, contents),
                (101, 11, version),
                (102, 2, True),
                (105, 2, False),
                (106, 8, 1),
                (108, 12, franking),
                (109, 2, False),
            ]
        )
        payload = ",".join(["MessageCreateEvent", message_id, keys["user_id"], conversation_id, version, b64_unpadded(contents)])
        response = self.mutation(
            "SendMessageCreateMutation",
            {
                "conversation_id": conversation_id,
                "message_id": message_id,
                "conversation_token": text(state["token"]),
                "encoded_message_create_event": base64.b64encode(create_event).decode(),
                "encoded_message_event_signature": base64.b64encode(self.signature(keys, payload)).decode(),
            },
        )
        result = (response.get("data") or {}).get("xchat_send_create_message_event") or {}
        encoded = result.get("encoded_message_event")
        event = thrift(base64.b64decode(encoded)) if encoded else None
        return {
            "message_id": message_id,
            "errors": response.get("errors"),
            "sequence_id": text(event.get(1)) if event else None,
            "event_fields": sorted(event.keys()) if event else None,
        }

    def send_message(self, conversation_id: str, expect_participant: str, message_text: str, reply_to: str | None = None) -> dict[str, Any]:
        preview = self.reply_preview(conversation_id, reply_to) if reply_to else None
        contents = [(1, 11, message_text), (2, 15, (12, mention_entities(message_text))), (3, 15, (12, [])), (4, 12, preview), (7, 8, SENT_FROM_COMPOSER)]
        return self.send_entry(conversation_id, expect_participant, [(1, 12, contents)])

    def find_event(self, conversation_id: str, sequence_id: str, pages: int = 10) -> tuple[dict[int, Any], dict[str, bytes]]:
        """The message event with this sequence id from the conversation's pages, and the conversation keys seen."""
        keys = load_keys()
        conversation_keys = self.conversation_state(conversation_id, keys)["keys"]
        min_sequence = NEWEST_SEQUENCE_ID
        for _ in range(pages):
            page = self.conversation_page(conversation_id, min_sequence)["data"]["get_conversation_page"]
            events = [thrift(base64.b64decode(e)) for e in page.get("encoded_message_events") or []]
            missing = [thrift(base64.b64decode(e)) for e in page.get("missing_conversation_key_change_events") or []]
            conversation_keys.update(self.conversation_keys(missing + [e for e in events if 3 in e.get(7, {})], keys))
            for event in events:
                if text(event.get(1)) == sequence_id:
                    return event, conversation_keys
            if not page.get("has_more") or not events:
                break
            min_sequence = min((text(e.get(1)) for e in events), key=int)
        raise SystemExit("Message not found in the conversation's newest pages")

    def reply_preview(self, conversation_id: str, sequence_id: str) -> list[tuple[int, int, Any]]:
        """A `ReplyingToPreview` as X's web client sends it while `xchat_additional_reply_preview_validation_send` is
        off (observed 2026-11-03): sender id, text, entities, attachments, sender display name, sequence id and client
        message id, without the raw source event and key."""
        keys = load_keys()
        event, conversation_keys = self.find_event(conversation_id, sequence_id)
        create = event.get(7, {}).get(1) or {}
        plain = 101 not in create
        key = conversation_keys.get(text(create.get(101)) or "")
        if not plain and key is None:
            raise SystemExit("No key for the replied-to message")
        entry = thrift(create[100] if plain else open_sealed(key, create[100])).get(1) or {}
        message = entry.get(1)
        if not isinstance(message, dict):
            raise SystemExit("The replied-to event is not a message")
        sender_id = text(event.get(3))
        state = self.conversation_state(conversation_id, keys)
        detail = state["item"]["conversation_detail"]
        names = {
            (p.get("result") or {}).get("rest_id"): ((p.get("result") or {}).get("core") or {}).get("name")
            for p in detail.get("participants_results") or []
        }
        attachments = [(1, 12, media_attachment_fields(a[1])) for a in message.get(3) or [] if a.get(1)]
        return [
            (1, 10, int(sender_id)),
            (2, 11, message.get(1)),
            (3, 15, (12, [])),
            (4, 15, (12, attachments)),
            (5, 11, names.get(sender_id)),
            (6, 11, sequence_id),
            (7, 11, event.get(2)),
        ]

    def upload_media(self, conversation_id: str, message_id: str, conversation_key: bytes, data: bytes) -> dict[str, Any]:
        """X's DmMediaUploadHandler: secretstream-encrypt under the conversation key (contents version 0), initialize
        with the encrypted size, POST each part raw to ton.x.com with its resume id and 0-based part number, then
        finalize with the part count."""
        blob = encrypt_media(conversation_key, data)
        init = self.mutation(
            "InitializeXChatMediaUploadMutation",
            {"conversation_id": conversation_id, "message_id": message_id, "total_bytes": str(len(blob)), "is_public": False},
        )
        result = ((init.get("data") or {}).get("xchat_initialize_media_upload")) or {}
        if "media_hash_key" not in result:
            raise SystemExit(f"Initialize failed: {json.dumps(init)[:600]}")
        hash_key, resume_id = result["media_hash_key"], result["resume_id"]
        parts = [blob[i : i + MEDIA_UPLOAD_PART] for i in range(0, len(blob), MEDIA_UPLOAD_PART)]
        statuses = []
        for number, part in enumerate(parts):
            url = f"{MEDIA_URL}{conversation_id}/{hash_key}?concurrent=true&resumeId={resume_id}&partNumber={number}"
            headers = self.x.headers() | {"Content-Type": "application/octet-stream"}
            request = urllib.request.Request(url, data=part, headers=headers, method="POST")
            try:
                with urllib.request.urlopen(request, timeout=120) as response:
                    statuses.append(response.status)
            except urllib.error.HTTPError as exc:
                raise SystemExit(f"Part {number}: HTTP {exc.code} {exc.read()[:300]!r}") from exc
        finalize = self.mutation(
            "FinalizeXChatMediaUploadMutation",
            {
                "conversation_id": conversation_id,
                "message_id": message_id,
                "media_hash_key": hash_key,
                "resume_id": str(resume_id),
                "num_parts": str(len(parts)),
                "is_public": False,
            },
        )
        finalized = (finalize.get("data") or {}).get("xchat_finalize_media_upload")
        if finalize.get("errors") or (finalized or {}).get("upload_error"):
            raise SystemExit(f"Finalize failed: {json.dumps(finalize)[:600]}")
        return {
            "media_hash_key": hash_key,
            "encrypted_bytes": len(blob),
            "part_statuses": statuses,
            "resume_url_matches": result.get("resume_upload_url", "").split("?")[0] == f"{MEDIA_URL}{conversation_id}/{hash_key}",
            "finalize_typename": (finalized or {}).get("__typename"),
        }

    def send_media(
        self, conversation_id: str, expect_participant: str, paths: list[str], message_text: str | None, reply_to: str | None
    ) -> dict[str, Any]:
        """Uploads files and sends them as one message: per file a `MediaAttachment` with the hash key, dimensions,
        type, duration (videos, from ffprobe when installed), the encrypted size, filename, a fresh attachment id
        and the plaintext SHA-256. Every upload goes under the message's id; franking covers the hashes in order.
        X's composer takes up to `xchat_max_attachments_per_message` files (10, x.com featureSwitch, observed
        2026-12-18)."""
        import hashlib
        import uuid

        keys = load_keys()
        state = self.checked_state(conversation_id, expect_participant, keys)
        version = max(state["keys"], key=int)
        message_id = str(uuid.uuid4())
        attachments, digests, uploads = [], [], []
        for path in paths:
            with open(path, "rb") as handle:
                data = handle.read()
            upload = self.upload_media(conversation_id, message_id, state["keys"][version], data)
            media_type = media_type_for(path)
            width, height = image_size(path) if media_type in (1, 2) else video_size(path) if media_type == 3 else (None, None)
            digest = hashlib.sha256(data).digest()
            digests.append(digest)
            attachments.append([(1, 12, [
                (1, 11, upload["media_hash_key"]),
                (2, 12, [(1, 10, width), (2, 10, height)] if width else None),
                (3, 8, media_type),
                (4, 10, video_duration_millis(path) if media_type == 3 else None),
                (5, 10, upload["encrypted_bytes"]),
                (6, 11, os.path.basename(path)),
                (7, 11, str(uuid.uuid4())),
                (11, 11, digest),
            ])])
            uploads.append({"media_type": media_type, "width": width, **{k: v for k, v in upload.items() if k != "media_hash_key"}})
        preview = self.reply_preview(conversation_id, reply_to) if reply_to else None
        contents = [
            (1, 11, message_text),
            (2, 15, (12, [])),
            (3, 15, (12, attachments)),
            (4, 12, preview),
            (7, 8, SENT_FROM_COMPOSER),
        ]
        sent = self.send_entry(conversation_id, expect_participant, [(1, 12, contents)], message_id, digests)
        return {"uploads": uploads, **sent}

    def send_voice(self, conversation_id: str, expect_participant: str, path: str, reply_to: str | None) -> dict[str, Any]:
        """A voice message as X's web client sends one (WebVoiceNoteRecorder, observed 2026-11-07): the recording
        transcoded to AAC in MP4 (32 kbps, 22.05 kHz), named `voice_note_<ms>.m4a`, attached as `MediaAttachment`
        type AUDIO (4) with `duration_millis` and no dimensions. X keeps no waveform."""
        import hashlib
        import time
        import uuid

        keys = load_keys()
        state = self.checked_state(conversation_id, expect_participant, keys)
        version = max(state["keys"], key=int)
        with open(path, "rb") as handle:
            data = handle.read()
        duration_millis = audio_duration_millis(path)
        message_id = str(uuid.uuid4())
        upload = self.upload_media(conversation_id, message_id, state["keys"][version], data)
        digest = hashlib.sha256(data).digest()
        attachment = [
            (1, 11, upload["media_hash_key"]),
            (3, 8, VOICE_MEDIA_TYPE),
            (4, 10, duration_millis),
            (5, 10, upload["encrypted_bytes"]),
            (6, 11, f"voice_note_{int(time.time() * 1000)}.m4a"),
            (7, 11, str(uuid.uuid4())),
            (11, 11, digest),
        ]
        preview = self.reply_preview(conversation_id, reply_to) if reply_to else None
        contents = [(2, 15, (12, [])), (3, 15, (12, [[(1, 12, attachment)]])), (4, 12, preview), (7, 8, SENT_FROM_COMPOSER)]
        sent = self.send_entry(conversation_id, expect_participant, [(1, 12, contents)], message_id, [digest])
        return {"duration_millis": duration_millis, "plaintext_bytes": len(data), **sent}

    def source_message(self, conversation_id: str, sequence_id: str) -> tuple[dict[int, Any], dict[int, Any], bytes]:
        """The event, its decrypted `MessageContents` and the key it was sealed with."""
        event, conversation_keys = self.find_event(conversation_id, sequence_id)
        create = event.get(7, {}).get(1) or {}
        plain = 101 not in create
        key = conversation_keys.get(text(create.get(101)) or "")
        if not plain and key is None:
            raise SystemExit("No key for the message")
        message = (thrift(create[100] if plain else open_sealed(key, create[100])).get(1) or {}).get(1)
        if not isinstance(message, dict):
            raise SystemExit("The event is not a message")
        return event, message, key

    def forward_message(
        self, conversation_id: str, expect_participant: str, source_conversation_id: str, source_sequence_id: str, own_only: bool = True
    ) -> dict[str, Any]:
        """A forward as X's MessageSendHandler sends one (observed 2026-11-07): `MessageContents` without its own
        text (field 1), the source's text and entities in `forwarded_message` (field 6, `ForwardedMessage {1 text,
        2 entities}`), the source's attachments re-uploaded into this conversation (media is encrypted per
        conversation; the web client caps forwarded media at `xchat_forward_media_max_size_mb`, 100), and
        `sent_from` MESSAGE_FORWARD_SHEET (5). There is no original sender or conversation on the wire: readers
        show "Forwarded" when field 6 has text and field 1 is empty."""
        import hashlib
        import uuid

        keys = load_keys()
        state = self.checked_state(conversation_id, expect_participant, keys)
        version = max(state["keys"], key=int)
        event, source, source_key = self.source_message(source_conversation_id, source_sequence_id)
        if own_only and text(event.get(3)) != keys["user_id"]:
            raise SystemExit("Refusing to forward someone else's message")
        message_id = str(uuid.uuid4())
        attachments, digests = [], []
        for attachment in source.get(3) or []:
            media = attachment.get(1)
            if not media:
                continue
            url = MEDIA_URL + source_conversation_id + "/" + text(media.get(1))
            with urllib.request.urlopen(urllib.request.Request(url, headers=self.x.headers()), timeout=120) as response:
                blob = response.read()
            attachment_id = text(media.get(7))
            try:
                data = decrypt_media(media_key(source_key, attachment_id), blob)
            except Exception:  # noqa: BLE001 - older media is sealed with the conversation key itself
                data = decrypt_media(source_key, blob)
            upload = self.upload_media(conversation_id, message_id, state["keys"][version], data)
            digest = hashlib.sha256(data).digest()
            digests.append(digest)
            size = media.get(2) or {}
            attachments.append([(1, 12, [
                (1, 11, upload["media_hash_key"]),
                (2, 12, [(1, 10, size.get(1)), (2, 10, size.get(2))] if size else None),
                (3, 8, media.get(3)),
                (4, 10, media.get(4)),
                (5, 10, upload["encrypted_bytes"]),
                (6, 11, media.get(6)),
                (7, 11, str(uuid.uuid4())),
                (11, 11, digest),
            ])])
        forwarded = [(1, 11, source.get(1) or b""), (2, 15, (12, []))]
        contents = [(2, 15, (12, [])), (3, 15, (12, attachments)), (6, 12, forwarded), (7, 8, SENT_FROM_FORWARD_SHEET)]
        sent = self.send_entry(conversation_id, expect_participant, [(1, 12, contents)], message_id, digests)
        return {"forwarded_attachments": len(attachments), **sent}

    def delete_messages(self, conversation_id: str, expect_participant: str, sequence_ids: list[str], for_all: bool = True) -> dict[str, Any]:
        """X's web client (observed 2026-11-07): DeleteMessageMutation {sequence_ids, conversation_id,
        delete_message_action "DeleteForAll"/"DeleteForSelf", action_signatures: [ActionSignatureInput {message_id,
        encoded_message_event_detail: base64 `MessageEventDetail {7 MessageDeleteEvent {1 sequence ids,
        2 delete_message_action (DELETE_FOR_SELF 1, DELETE_FOR_ALL 2)}}`, message_event_signature
        {public_key_version, signature, signature_version, signing_public_key}}]}. The signature covers
        "MessageDeleteEvent,<message id>,<sender>,<conversation>,<action>,<sequence id>…" (dm-core ZVs). The same
        event sent through SendMessageEventMutation answers InvalidRequest."""
        import uuid

        keys = load_keys()
        self.checked_state(conversation_id, expect_participant, keys)
        message_id = str(uuid.uuid4())
        action = 2 if for_all else 1
        payload = ",".join(["MessageDeleteEvent", message_id, keys["user_id"], conversation_id, str(action), *sequence_ids])
        detail = encode_struct([(7, 12, [(1, 15, (11, list(sequence_ids))), (2, 8, action)])])
        signature = {
            "public_key_version": keys["version"],
            "signature": sign(keys["signing_private"], payload),
            "signature_version": SIGNATURE_VERSION,
            "signing_public_key": keys["public_key"]["signing_public_key"],
        }
        response = self.mutation(
            "DeleteMessageMutation",
            {
                "sequence_ids": list(sequence_ids),
                "conversation_id": conversation_id,
                "delete_message_action": "DeleteForAll" if for_all else "DeleteForSelf",
                "action_signatures": [
                    {"message_id": message_id, "encoded_message_event_detail": base64.b64encode(detail).decode(), "message_event_signature": signature}
                ],
            },
        )
        result = (response.get("data") or {}).get("xchat_delete_messages") or {}
        return {"errors": response.get("errors"), "typename": result.get("__typename"), "error_code": result.get("error_code")}

    def react(self, conversation_id: str, expect_participant: str, sequence_id: str, emoji: str, remove: bool) -> dict[str, Any]:
        return self.send_entry(conversation_id, expect_participant, [(3 if remove else 2, 12, [(1, 11, sequence_id), (2, 11, emoji)])])

    def edit_message(self, conversation_id: str, expect_participant: str, sequence_id: str, message_id: str, updated_text: str) -> dict[str, Any]:
        """A `MessageEdit` entry, as X's web client builds it: the target's sequence id, the new text, its entities
        (none here) and the target's client message id."""
        edit = [(1, 11, sequence_id), (2, 11, updated_text), (3, 15, (12, [])), (4, 11, message_id)]
        return self.send_entry(conversation_id, expect_participant, [(4, 12, edit)])

    def mark_read(self, conversation_id: str, sequence_id: str) -> dict[str, Any]:
        import time
        import uuid

        keys = load_keys()
        message_id = str(uuid.uuid4())
        seen_at = int(time.time() * 1000)
        payload = ",".join(["MarkConversationReadEvent", message_id, keys["user_id"], conversation_id, sequence_id, str(seen_at)])
        event = encode_struct(
            [
                (2, 11, message_id),
                (3, 11, keys["user_id"]),
                (4, 11, conversation_id),
                (6, 11, str(seen_at)),
                (7, 12, [(12, 12, [(1, 11, sequence_id), (2, 10, seen_at)])]),
                (9, 12, self.signature(keys, payload)),
            ]
        )
        response = self.mutation("SendMessageEventMutation", {"encoded_message_event": base64.b64encode(event).decode()})
        result = (response.get("data") or {}).get("xchat_send_message_event") or {}
        return {"errors": response.get("errors"), "error_code": result.get("error_code"), "returned_event": bool(result.get("encoded_message_event"))}

    def typing(self, conversation_id: str, expect_participant: str, recording: bool, seconds: int) -> dict[str, Any]:
        """X's web client (dm-core `TypingIndicatorSendHandler`, observed 2026-12-18): at most every 2 s while the
        draft changes, a `MessageEvent` whose detail field 6 is `MessageTypingEvent {1 conversation_id,
        2 activity_type (TYPING 1, RECORDING_VOICE_MESSAGE 2), 3 is_grok, 4 created_at_msec}`, sent on the chat
        WebSocket as `Message {1 MessageEvent}` (only read, unread, pin and unpin events go through
        SendMessageEventMutation, which answers InvalidRequest for typing). Unlike other events its signature
        payload is key=value pairs: "MessageTypingEvent,sender_id=<id>,conversation_id=<id>,activity_type=TYPING,
        created_at_msec=<ms>,message_id=<id>" (plus ",signature_version=<v>" from signature version 9).
        Sends one, then summarizes the frames that arrive for `seconds`."""
        import asyncio
        import time
        import uuid

        import websockets

        keys = load_keys()
        self.checked_state(conversation_id, expect_participant, keys)
        message_id = str(uuid.uuid4())
        now = str(int(time.time() * 1000))
        activity = "RECORDING_VOICE_MESSAGE" if recording else "TYPING"
        payload = ",".join(
            [
                "MessageTypingEvent",
                f"sender_id={keys['user_id']}",
                f"conversation_id={conversation_id}",
                f"activity_type={activity}",
                f"created_at_msec={now}",
                f"message_id={message_id}",
            ]
        )
        event = [
            (2, 11, message_id),
            (3, 11, keys["user_id"]),
            (4, 11, conversation_id),
            (6, 11, now),
            (7, 12, [(6, 12, [(1, 11, conversation_id), (2, 8, 2 if recording else 1), (4, 11, now)])]),
            (9, 12, self.signature(keys, payload)),
        ]
        frame = encode_struct([(1, 12, event)])
        token = self.socket_token()
        frames: list[dict[str, Any]] = []

        async def run() -> None:
            headers = {"Origin": "https://x.com", "User-Agent": x_probe.APP_USER_AGENT}
            async with websockets.connect(SOCKET_URL + token, additional_headers=headers, max_size=None) as socket:
                await socket.send(frame)
                loop = asyncio.get_running_loop()
                started = loop.time()
                while loop.time() - started < seconds:
                    try:
                        received = await asyncio.wait_for(socket.recv(), timeout=1)
                    except asyncio.TimeoutError:
                        continue
                    frames.append({"t": round(loop.time() - started, 1), **summarize_frame(received)})

        try:
            asyncio.run(run())
            close = None
        except websockets.exceptions.ConnectionClosed as closed:
            close = {"code": closed.code, "reason": closed.reason}
        return {"frames": frames, "close": close}

    def viewer_id(self) -> str:
        users = self.x.request_json("GET", x_probe.BASE_URL + "/i/api/1.1/account/multi/list.json").get("users") or []
        if not users:
            raise SystemExit("account/multi/list.json returned no users")
        return str(users[0]["user_id"] if "user_id" in users[0] else users[0]["id_str"])

    def public_keys(self, user_ids: list[str], juicebox: bool) -> list[dict[str, Any]]:
        """Each user's key versions, newest first, with Juicebox tokens when asked."""
        response = self.query("GetPublicKeysQuery", {"ids": user_ids, "include_juicebox_tokens": juicebox})
        users = []
        for entry in response["data"]["user_results_by_rest_ids"]:
            result = entry.get("result") or {}
            versions = ((result.get("get_public_keys") or {}).get("public_keys_with_token_map")) or []
            users.append({"user_id": entry.get("rest_id"), "chat_permissions": result.get("chat_permissions"), "versions": versions})
        return users

    def initial_page(self) -> Any:
        return self.query(
            "GetInitialXChatPageQuery",
            {"include_user_public_keys": True, "include_juicebox_tokens": False, "message_pull_version": 1},
        )

    def socket_token(self) -> str:
        result = self.mutation("GenerateXChatTokenMutation", {})["data"]["user_get_x_chat_auth_token"]
        if not result.get("token"):
            raise SystemExit(f"No XChat socket token: {result.get('error_code')}")
        return result["token"]

    def listen(self, seconds: int, send_to: str | None, expect_participant: str | None) -> dict[str, Any]:
        """Connects X's chat WebSocket, heartbeats like the web client, and summarizes every frame.
        With `send_to`, sends one test message a few seconds in to see how it arrives."""
        import asyncio

        import websockets

        token = self.socket_token()
        frames: list[dict[str, Any]] = []

        async def run() -> dict[str, Any]:
            headers = {"Origin": "https://x.com", "User-Agent": x_probe.APP_USER_AGENT}
            async with websockets.connect(SOCKET_URL + token, additional_headers=headers, max_size=None) as socket:
                loop = asyncio.get_running_loop()
                started = loop.time()
                last_beat = started
                sent = None
                while loop.time() - started < seconds:
                    if loop.time() - last_beat >= 30:
                        await socket.send(KEEP_ALIVE)
                        last_beat = loop.time()
                        frames.append({"t": round(loop.time() - started, 1), "sent": "keepAlive"})
                    if send_to and sent is None and loop.time() - started > 3:
                        sent = await loop.run_in_executor(
                            None, lambda: self.send_message(send_to, expect_participant or "", "Socket test from the No Feed Social probe")
                        )
                        frames.append({"t": round(loop.time() - started, 1), "sent": "message", "sequence_id": sent["sequence_id"]})
                    try:
                        frame = await asyncio.wait_for(socket.recv(), timeout=1)
                    except asyncio.TimeoutError:
                        continue
                    frames.append({"t": round(loop.time() - started, 1), **summarize_frame(frame)})
                return {"close": None}

        try:
            outcome = asyncio.run(run())
        except websockets.exceptions.ConnectionClosed as closed:
            outcome = {"close": {"code": closed.code, "reason": closed.reason}}
        return {"frames": frames, **outcome}

    def inbox_items(self) -> list[dict[str, Any]]:
        """Every inbox conversation: the initial page, then GetInboxPageRequestQuery until the end cursor."""
        page = self.initial_page()["data"]["get_initial_chat_page"]
        items = list(page.get("items") or [])
        cursor = page.get("inboxCursor") or {}
        while cursor.get("__typename") == "XChatGetInboxPageContinueCursor":
            response = self.query(
                "GetInboxPageRequestQuery",
                {"continue_cursor": {"cursor_id": cursor["cursor_id"], "graph_snapshot_id": cursor["graph_snapshot_id"]}},
            )
            next_page = response["data"]["get_inbox_page"]
            items += next_page.get("items") or []
            cursor = next_page.get("inboxCursor") or {}
        return items

    def conversation_settings(self, participant: str, action: str | None) -> dict[str, Any]:
        """A one-to-one conversation's mute and archive state, found by the other person's screen name, optionally
        after muting, unmuting, archiving or unarchiving it (no conversation contents)."""
        def find() -> dict[str, Any]:
            for item in self.inbox_items():
                detail = item["conversation_detail"]
                names = [((pr.get("result") or {}).get("core") or {}).get("screen_name") for pr in detail.get("participants_results") or []]
                if len(names) == 2 and participant.lower() in [n.lower() for n in names if n]:
                    return detail
            raise SystemExit(f"No one-to-one conversation with {participant}")
        detail = find()
        conversation_id = detail["conversation_id"]
        result: dict[str, Any] = {"before": {"is_muted": detail.get("is_muted"), "is_archived": detail.get("is_archived")}}
        if action:
            name = {"mute": "MuteConversationMutation", "unmute": "UnmuteConversationMutation", "archive": "ArchiveConversationMutation", "unarchive": "UnarchiveConversationMutation"}[action]
            variables = {"conversationIds": [conversation_id]} if action in ("mute", "unmute") else {"conversationId": conversation_id}
            result["response"] = self.mutation(name, variables)
            after = find()
            result["after"] = {"is_muted": after.get("is_muted"), "is_archived": after.get("is_archived")}
        return result

    def recover_keys(self) -> dict[str, Any]:
        """Recovers the newest key version's secret through Juicebox and saves it to logs/xchat-keys.json."""
        viewer = self.viewer_id()
        [user] = self.public_keys([viewer], juicebox=True)
        versions = sorted(user["versions"], key=lambda v: -int(v["public_key_with_metadata"]["version"]))
        if not versions:
            raise SystemExit("The account has no XChat public keys")
        newest = versions[0]
        token_map = newest.get("token_map") or {}
        config = json.loads(token_map["key_store_token_map_json"])
        tokens = {entry["key"]: entry["value"]["token"] for entry in token_map["token_map"]}
        result = subprocess.run(
            ["bun", os.path.join(ROOT, "scripts", "xchat-juicebox-recover.ts")],
            input=json.dumps({"config": config, "tokens": tokens}),
            text=True,
            capture_output=True,
            cwd=ROOT,
        )
        output = json.loads(result.stdout or "{}") if result.stdout.strip().startswith("{") else {}
        if result.returncode != 0 or "secret_hex" not in output:
            raise SystemExit(f"Juicebox recover failed: {output or result.stderr[-800:]}")
        metadata = newest["public_key_with_metadata"]
        saved = {
            "user_id": viewer,
            "version": metadata["version"],
            "public_key": metadata["public_key"],
            "secret_hex": output["secret_hex"],
        }
        os.makedirs(os.path.dirname(KEYS_PATH), exist_ok=True)
        descriptor = os.open(KEYS_PATH, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(descriptor, "w") as handle:
            json.dump(saved, handle)
        return {
            "status": "ok",
            "version": metadata["version"],
            "key_versions": len(versions),
            "secret_bytes": len(output["secret_hex"]) // 2,
            "saved_to": os.path.relpath(KEYS_PATH, ROOT),
        }


# MARK: Thrift binary protocol


class ThriftReader:
    """Decodes Thrift binary-protocol structs to {field_id: value}; strings stay bytes."""

    def __init__(self, data: bytes) -> None:
        self.data = data
        self.offset = 0

    def take(self, count: int) -> bytes:
        if self.offset + count > len(self.data):
            raise ValueError("truncated thrift data")
        chunk = self.data[self.offset : self.offset + count]
        self.offset += count
        return chunk

    def int(self, size: int) -> int:
        return int.from_bytes(self.take(size), "big", signed=True)

    def value(self, kind: int) -> Any:
        if kind == 2:
            return self.take(1) != b"\x00"
        if kind == 3:
            return self.int(1)
        if kind == 4:
            return self.take(8)
        if kind == 6:
            return self.int(2)
        if kind == 8:
            return self.int(4)
        if kind == 10:
            return self.int(8)
        if kind == 11:
            return self.take(self.int(4))
        if kind == 12:
            return self.struct()
        if kind == 13:
            key_kind, value_kind, size = self.int(1), self.int(1), self.int(4)
            return [(self.value(key_kind), self.value(value_kind)) for _ in range(size)]
        if kind in (14, 15):
            element_kind, size = self.int(1), self.int(4)
            return [self.value(element_kind) for _ in range(size)]
        raise ValueError(f"unknown thrift type {kind}")

    def struct(self) -> dict[int, Any]:
        fields: dict[int, Any] = {}
        while True:
            kind = self.int(1)
            if kind == 0:
                return fields
            field_id = self.int(2)
            fields[field_id] = self.value(kind)


class ThriftWriter:
    """Encodes Thrift binary-protocol structs from [(field_id, type, value)] lists."""

    def __init__(self) -> None:
        self.out = bytearray()

    def value(self, kind: int, value: Any) -> None:
        if kind == 2:
            self.out += b"\x01" if value else b"\x00"
        elif kind == 6:
            self.out += int(value).to_bytes(2, "big", signed=True)
        elif kind == 8:
            self.out += int(value).to_bytes(4, "big", signed=True)
        elif kind == 10:
            self.out += int(value).to_bytes(8, "big", signed=True)
        elif kind == 11:
            data = value.encode() if isinstance(value, str) else value
            self.out += len(data).to_bytes(4, "big", signed=True) + data
        elif kind == 12 and isinstance(value, bytes):
            self.out += value  # an already-encoded struct
        elif kind == 12:
            self.struct(value)
        elif kind == 15:
            element_kind, items = value
            self.out += bytes([element_kind]) + len(items).to_bytes(4, "big", signed=True)
            for item in items:
                self.value(element_kind, item)
        else:
            raise ValueError(f"unsupported thrift type {kind}")

    def struct(self, fields: list[tuple[int, int, Any]]) -> None:
        for field_id, kind, value in fields:
            if value is None:
                continue
            self.out += bytes([kind]) + field_id.to_bytes(2, "big", signed=True)
            self.value(kind, value)
        self.out += b"\x00"


def encode_struct(fields: list[tuple[int, int, Any]]) -> bytes:
    writer = ThriftWriter()
    writer.struct(fields)
    return bytes(writer.out)


def ffprobe_stream(path: str) -> dict[str, Any] | None:
    import shutil
    import subprocess

    if not shutil.which("ffprobe"):
        return None
    output = subprocess.run(
        ["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=width,height:format=duration", "-of", "json", path],
        capture_output=True, text=True, check=False,
    ).stdout
    return json.loads(output or "{}")


def video_size(path: str) -> tuple[int | None, int | None]:
    stream = ((ffprobe_stream(path) or {}).get("streams") or [{}])[0]
    return stream.get("width"), stream.get("height")


def video_duration_millis(path: str) -> int | None:
    duration = ((ffprobe_stream(path) or {}).get("format") or {}).get("duration")
    return int(float(duration) * 1000) if duration else None


MENTION = re.compile(r"(?<![A-Za-z0-9_@＠])[@＠][A-Za-z0-9_]{1,15}(?![A-Za-z0-9_@＠])")


def mention_entities(message_text: str) -> list[list[tuple[int, int, Any]]]:
    """`RichTextEntity {1 start, 2 end (exclusive), 3 RichTextContent {3 MentionRichTextContent {}}}` per @handle, in
    UTF-16 code units (Kotlin/JS string indices). X's web client marks every @handle in the composer's text
    (twitter-text's extractMentionsWithIndices), members or not; the mention carries no user id (observed 2026-12-18)."""
    entities = []
    for match in MENTION.finditer(message_text):
        start = len(message_text[: match.start()].encode("utf-16-le")) // 2
        end = start + len(match.group(0).encode("utf-16-le")) // 2
        entities.append([(1, 8, start), (2, 8, end), (3, 12, [(3, 12, [])])])
    return entities


def thrift(data: bytes) -> dict[int, Any]:
    return ThriftReader(data).struct()


def text(value: Any) -> str | None:
    return value.decode("utf-8") if isinstance(value, bytes) else None


# MARK: Crypto


def hkdf_sha256(key: bytes, salt: str, length: int, info: bytes) -> bytes:
    """dm-core's X7r.c12p: RFC 5869 HKDF with the context string as salt (32 zero bytes when empty)."""
    import hashlib
    import hmac

    prk = hmac.new(salt.encode() if salt else bytes(32), key, hashlib.sha256).digest()
    output, block, counter = b"", b"", 1
    while len(output) < length:
        block = hmac.new(prk, block + info + bytes([counter]), hashlib.sha256).digest()
        output += block
        counter += 1
    return output[:length]


def unwrap_conversation_key(identity_private: bytes, wrapped_b64: bytes | str) -> bytes:
    """ECIES over P-256: ephemeral pub (65) || AES-128-GCM ciphertext, key and IV from SHA-256(shared || 00000001 || ephemeral pub)."""
    import hashlib

    from cryptography.hazmat.primitives.asymmetric import ec
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM

    blob = base64.b64decode(wrapped_b64)
    ephemeral, ciphertext = blob[:65], blob[65:]
    private_key = ec.derive_private_key(int.from_bytes(identity_private, "big"), ec.SECP256R1())
    shared = private_key.exchange(ec.ECDH(), ec.EllipticCurvePublicKey.from_encoded_point(ec.SECP256R1(), ephemeral))
    derived = hashlib.sha256(shared + b"\x00\x00\x00\x01" + ephemeral).digest()
    return AESGCM(derived[:16]).decrypt(derived[16:32], ciphertext, None)


def open_message(conversation_key: bytes, info: str, contents: bytes) -> bytes:
    import nacl.secret

    message_key = hkdf_sha256(conversation_key, "xchat-message-key", 32, info.encode())
    return nacl.secret.SecretBox(message_key).decrypt(contents[24:], contents[:24])


def open_contents(conversation_key: bytes, event: dict[int, Any], create: dict[int, Any]) -> bytes:
    """A create event's contents: version 0 (field 112 absent) under the conversation key; version 1 under
    HKDF(conversation key, "xchat-message-key", "<sender id>:<message id>") (dm-core's message key)."""
    version = create.get(112) or 0
    if version == 0:
        return open_sealed(conversation_key, create[100])
    if version == 1:
        return open_message(conversation_key, f"{text(event.get(3))}:{text(event.get(2))}", create[100])
    raise ValueError(f"Unsupported contents version {version}")


def b64_unpadded(data: bytes) -> str:
    return base64.b64encode(data).decode().rstrip("=")


def b64_lenient(value: bytes | str) -> bytes:
    text_value = value.decode() if isinstance(value, bytes) else value
    return base64.b64decode(text_value + "=" * (-len(text_value) % 4))


def seal(conversation_key: bytes, plaintext: bytes) -> bytes:
    """Contents encryption version 0: secretbox under the conversation key, stored as nonce (24) || ciphertext."""
    import nacl.secret
    import nacl.utils

    nonce = nacl.utils.random(24)
    return nonce + nacl.secret.SecretBox(conversation_key).encrypt(plaintext, nonce).ciphertext


def open_sealed(conversation_key: bytes, contents: bytes) -> bytes:
    import nacl.secret

    return nacl.secret.SecretBox(conversation_key).decrypt(contents[24:], contents[:24])


def franking_tag(plaintext: bytes, nonce: bytes, message_id: str, conversation_id: str, media_hashes: list[bytes]) -> bytes:
    """dm-core's MessageFranking.t13n, verified against received text messages."""
    import hashlib

    data = (
        b"xchat-franking"
        + hashlib.sha256(plaintext).digest()
        + len(media_hashes).to_bytes(4, "big")
        + b"".join(media_hashes)
        + nonce
        + message_id.encode()
        + len(conversation_id.encode()).to_bytes(4, "big")
        + conversation_id.encode()
    )
    return hashlib.sha256(data).digest()


def sign(signing_private: bytes, payload: str) -> str:
    """ECDSA P-256/SHA-256 over the comma-joined payload, as raw r || s in unpadded base64."""
    from cryptography.hazmat.primitives import hashes
    from cryptography.hazmat.primitives.asymmetric import ec, utils

    key = ec.derive_private_key(int.from_bytes(signing_private, "big"), ec.SECP256R1())
    r, s_value = utils.decode_dss_signature(key.sign(payload.encode(), ec.ECDSA(hashes.SHA256())))
    return b64_unpadded(r.to_bytes(32, "big") + s_value.to_bytes(32, "big"))


def load_keys() -> dict[str, Any]:
    if not os.path.exists(KEYS_PATH):
        raise SystemExit("Run recover-keys first")
    with open(KEYS_PATH, encoding="utf-8") as handle:
        keys = json.load(handle)
    secret = bytes.fromhex(keys["secret_hex"])
    keys["identity_private"], keys["signing_private"] = secret[:32], secret[32:]
    return keys


def summarize_events(events: list[dict[int, Any]], keys_by_version: dict[str, bytes], viewer_id: str, show_text: bool) -> list[dict[str, Any]]:
    """Each event's kind and, for messages, what decrypting it gave; text only with --show-text."""
    rows = []
    for event in sorted(events, key=lambda e: int(text(e.get(1)) or 0)):
        detail = event.get(7, {})
        row: dict[str, Any] = {"sequence_id": text(event.get(1)), "message_id": text(event.get(2)), "own": text(event.get(3)) == viewer_id, "detail": sorted(detail)}
        create = detail.get(1)
        if create:
            # Without a key version (101) the message was sent unencrypted (109 true): contents are the plain
            # `MessageEntryHolder`.
            plain = 101 not in create
            key = keys_by_version.get(text(create.get(101)) or "")
            if plain:
                row["encrypted"] = False
            if not plain and key is None:
                row["decrypt"] = "missing conversation key"
            else:
                if create.get(112):
                    row["contents_version"] = create[112]
                contents = thrift(create[100] if plain else open_contents(key, event, create)).get(1, {})
                if not isinstance(contents, dict):
                    # Some old events' holders have no MessageEntryContents struct in field 1.
                    row["entry"] = type(contents).__name__
                    rows.append(row)
                    continue
                row["entry"] = sorted(contents)
                message = contents.get(1)
                if message and show_text:
                    row["text"] = text(message.get(1))
                elif message:
                    row["text_length"] = len(message.get(1) or b"")
                edit = contents.get(4)
                if edit:
                    row["edit_of"] = text(edit.get(1))
                    row["edit_fields"] = sorted(edit)
                    if show_text:
                        row["text"] = text(edit.get(2))
                if message:
                    row["sent_from"] = message.get(7)
                    forwarded = message.get(6)
                    if forwarded is not None:
                        row["forwarded_fields"] = sorted(forwarded)
                        row["forwarded_text_length"] = len(forwarded.get(1) or b"")
                        row["own_text_present"] = bool(message.get(1))
                    attachments = [a.get(1) for a in message.get(3) or [] if a.get(1)]
                    if attachments:
                        row["attachments"] = [
                            {
                                "type": MEDIA_TYPES.get(m.get(3), m.get(3)),
                                "fields": sorted(m),
                                "duration_millis": m.get(4),
                                "extension": os.path.splitext(text(m.get(6)) or "")[1].lower(),
                            }
                            for m in attachments
                        ]
                reaction = contents.get(2) or contents.get(3)
                if reaction:
                    row["reaction_on"] = text(reaction.get(1))
                    row["emoji"] = text(reaction.get(2))
        rows.append(row)
    return rows


def summarize_frame(frame: bytes | str) -> dict[str, Any]:
    """A socket frame's kind and ids, never its contents."""
    if isinstance(frame, str):
        return {"text_frame_length": len(frame)}
    message = thrift(frame)
    if 1 in message:
        return {"event": event_summary(message[1])}
    if 2 in message:
        instruction = message[2]
        kind = next(iter(instruction), None)
        body = instruction.get(kind) or {}
        return {"instruction": INSTRUCTIONS.get(kind, kind), "fields": {k: (text(v) if isinstance(v, bytes) else v) for k, v in body.items() if not isinstance(v, dict)}}
    if 3 in message:
        return {"batch": [event_summary(e) for e in message[3].get(1, [])]}
    return {"unknown_fields": sorted(message)}


def event_summary(event: dict[int, Any]) -> dict[str, Any]:
    return {"sequence_id": text(event.get(1)), "conversation_id_length": len(event.get(4) or b""), "detail": sorted(event.get(7, {}))}


def unread_count(item: dict[str, Any], keys: dict[str, Any]) -> int:
    """Others' messages after the viewer's newest read marker, among the inbox's latest events. Reactions and
    other entries are create events too, but X's badge doesn't count them, so each is decrypted to check."""
    viewer_id = keys["user_id"]
    read_until = 0
    for entry in item.get("latest_read_events_per_participant") or []:
        event = thrift(base64.b64decode(entry["latest_mark_conversation_read_event"]))
        marker = event.get(7, {}).get(12)
        if marker and text(event.get(3)) == viewer_id:
            read_until = max(read_until, int(text(marker.get(1)) or 0))
    conversation_keys = XChatClient.conversation_keys(
        [thrift(base64.b64decode(e)) for e in item.get("latest_conversation_key_change_events") or []], keys
    )
    count = 0
    for blob in item.get("latest_message_events") or []:
        event = thrift(base64.b64decode(blob))
        create = event.get(7, {}).get(1)
        if not create or text(event.get(3)) == viewer_id or int(text(event.get(1)) or 0) <= read_until:
            continue
        key = conversation_keys.get(text(create.get(101)) or "")
        if key is None or 1 in thrift(open_sealed(key, create[100])).get(1, {}):
            count += 1
    return count

def read_receipts(item: dict[str, Any], viewer_id: str) -> dict[str, Any]:
    """How far others have read (their newest read markers) against the viewer's newest create event among the
    inbox's latest events. No ids or contents."""
    others_read = 0
    for entry in item.get("latest_read_events_per_participant") or []:
        event = thrift(base64.b64decode(entry["latest_mark_conversation_read_event"]))
        marker = event.get(7, {}).get(12)
        if marker and text(event.get(3)) != viewer_id:
            others_read = max(others_read, int(text(marker.get(1)) or 0))
    own = [
        int(text(event.get(1)) or 0)
        for event in (thrift(base64.b64decode(blob)) for blob in item.get("latest_message_events") or [])
        if 1 in event.get(7, {}) and text(event.get(3)) == viewer_id
    ]
    newest = max(own, default=None)
    return {
        "read_markers": len(item.get("latest_read_events_per_participant") or []),
        "others_read_set": others_read > 0,
        "newest_own_seen": None if newest is None else newest <= others_read,
    }


def group_names_summary(items: list[dict[str, Any]], keys: dict[str, Any], show_names: bool) -> list[dict[str, Any]]:
    """Each group's `group_metadata.group_name`: sealed (version 0) under one of the conversation keys, which it
    doesn't name, so each is tried. Names only with --show-names."""
    rows = []
    for item in items:
        detail = item["conversation_detail"]
        if detail.get("__typename") != "XChatGroupConversationDetail":
            continue
        sealed = (detail.get("group_metadata") or {}).get("group_name")
        row: dict[str, Any] = {"members": len(detail.get("group_members_results") or []), "named": sealed is not None}
        if sealed:
            conversation_keys = XChatClient.conversation_keys(
                [thrift(base64.b64decode(e)) for e in item.get("latest_conversation_key_change_events") or []], keys
            )
            for version, key in sorted(conversation_keys.items(), reverse=True):
                try:
                    name = open_sealed(key, b64_lenient(sealed)).decode()
                except Exception:
                    continue
                row["key_version"] = version
                row["name" if show_names else "name_length"] = name if show_names else len(name)
                break
            else:
                row["decrypt"] = "no conversation key opens it"
        rows.append(row)
    return rows


def plain_holder_shape(contents: Any) -> Any:
    """Whether create-event contents parse as an unencrypted Thrift `MessageEntryHolder`, by field numbers only."""
    if not isinstance(contents, bytes):
        return None
    try:
        holder = thrift(contents)
    except Exception as error:  # noqa: BLE001 - the failure kind is the finding
        return {"parses": type(error).__name__}

    def shape(value: Any) -> Any:
        if isinstance(value, dict):
            return {field: shape(inner) for field, inner in value.items()}
        if isinstance(value, list):
            return [shape(inner) for inner in value[:3]]
        return type(value).__name__

    return {"parses": True, "shape": shape(holder)}


def key_changes_summary(client: "XChatClient", conversation_id: str, keys: dict[str, Any], pages: int) -> dict[str, Any]:
    """Where a conversation's keys could come from, without contents: the inbox item's latest key changes, each
    page's missing ones, and key-change events among the messages, paging back."""
    me = keys["user_id"].encode()

    def describe(source: str, event: dict[int, Any]) -> dict[str, Any]:
        change = event.get(7, {}).get(3) or {}
        participants = change.get(2) or []
        mine = [p for p in participants if p.get(1) == me]
        row: dict[str, Any] = {
            "source": source,
            "sequence_id": text(event.get(1)),
            "key_version": text(change.get(1)),
            "participants": len(participants),
            "participant_fields": sorted({field for p in participants for field in p}),
            "wraps_for_viewer": bool(mine),
            "change_fields": sorted(change),
        }
        if mine:
            try:
                unwrap_conversation_key(keys["identity_private"], mine[0][2])
                row["unwraps"] = True
            except Exception as error:  # noqa: BLE001 - the failure kind is the finding
                row["unwraps"] = type(error).__name__
            # Any field beside the user id and wrapped key, such as the public key version it was wrapped for.
            row["viewer_entry_extra"] = {field: text(value) if isinstance(value, bytes) else value for field, value in mine[0].items() if field not in (1, 2)}
        return row

    state = client.conversation_state(conversation_id, keys)
    rows = [describe("inbox latest", thrift(base64.b64decode(e))) for e in state["item"].get("latest_conversation_key_change_events") or []]
    min_sequence = NEWEST_SEQUENCE_ID
    message_events = 0
    message_key_versions: set[str] = set()
    message_shapes: list[dict[str, Any]] = []
    for page_number in range(pages):
        conversation = client.conversation_page(conversation_id, min_sequence)["data"]["get_conversation_page"]
        events = [thrift(base64.b64decode(e)) for e in conversation.get("encoded_message_events") or []]
        rows += [describe(f"page {page_number} missing", thrift(base64.b64decode(e))) for e in conversation.get("missing_conversation_key_change_events") or []]
        rows += [describe(f"page {page_number} event", e) for e in events if 3 in e.get(7, {})]
        for event in events:
            create = event.get(7, {}).get(1)
            if create is not None:
                message_events += 1
                message_key_versions.add(text(create.get(101)) or "none")
                message_shapes.append({
                    "event_fields": sorted(event),
                    "detail_fields": sorted(event.get(7, {})),
                    "create_fields": sorted(create) if isinstance(create, dict) else type(create).__name__,
                    "field_types": {field: type(value).__name__ for field, value in create.items()} if isinstance(create, dict) else None,
                    # Values of the small fields only; contents (100) stay out.
                    "flags": {field: value for field, value in create.items() if isinstance(value, (bool, int))},
                    "event_extra": {field: type(event[field]).__name__ for field in (8, 9, 11) if field in event},
                    "contents_as_plain_holder": plain_holder_shape(create.get(100)),
                })
        if not conversation.get("has_more") or not events:
            break
        min_sequence = min((text(e.get(1)) for e in events), key=int)
    return {
        "viewer_key_version": keys["version"],
        "message_events_read": message_events,
        "message_key_versions": sorted(message_key_versions),
        "message_shapes": message_shapes,
        "key_changes": rows,
    }


MEDIA_URL = "https://ton.x.com/i/ton/data/xchat_media/"
MEDIA_TYPES = {1: "image", 2: "gif", 3: "video", 4: "audio", 5: "file", 6: "svg"}
# dm-core's LibsodiumStreamConfig: 1024-byte plaintext chunks, each pushed with the 17-byte secretstream overhead.
MEDIA_CHUNK = 1024 + 17
# SegmentSizesDecider: 1 MiB parts on a poor or unknown connection (6 MiB, 7.5 MB on better ones).
MEDIA_UPLOAD_PART = 1024 * 1024


def encrypt_media(key: bytes, data: bytes) -> bytes:
    """The inverse of decrypt_media: header, then 1024-byte chunks, the last tagged final (an empty file is one
    empty final chunk)."""
    from nacl.bindings import (
        crypto_secretstream_xchacha20poly1305_init_push,
        crypto_secretstream_xchacha20poly1305_push,
        crypto_secretstream_xchacha20poly1305_state,
        crypto_secretstream_xchacha20poly1305_TAG_FINAL,
        crypto_secretstream_xchacha20poly1305_TAG_MESSAGE,
    )

    state = crypto_secretstream_xchacha20poly1305_state()
    output = bytearray(crypto_secretstream_xchacha20poly1305_init_push(state, key))
    chunks = [data[i : i + 1024] for i in range(0, len(data), 1024)] or [b""]
    for index, chunk in enumerate(chunks):
        final = index == len(chunks) - 1
        tag = crypto_secretstream_xchacha20poly1305_TAG_FINAL if final else crypto_secretstream_xchacha20poly1305_TAG_MESSAGE
        output += crypto_secretstream_xchacha20poly1305_push(state, chunk, tag=tag)
    return bytes(output)


def media_type_for(path: str) -> int:
    extension = os.path.splitext(path)[1].lower()
    if extension == ".gif":
        return 2
    if extension in (".jpg", ".jpeg", ".png", ".heic", ".webp"):
        return 1
    if extension in (".mp4", ".mov", ".m4v"):
        return 3
    if extension in (".m4a", ".mp3", ".aac", ".wav", ".ogg"):
        return 4
    return 5


def audio_duration_millis(path: str) -> int:
    output = subprocess.run(
        ["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "default=noprint_wrappers=1:nokey=1", path],
        capture_output=True,
        text=True,
    ).stdout.strip()
    return round(float(output) * 1000)


def image_size(path: str) -> tuple[int | None, int | None]:
    output = subprocess.run(["sips", "-g", "pixelWidth", "-g", "pixelHeight", path], capture_output=True, text=True).stdout
    values = dict(line.split(": ") for line in output.splitlines()[1:] if ": " in line)
    width, height = values.get("  pixelWidth"), values.get("  pixelHeight")
    return (int(width), int(height)) if width and height else (None, None)


def media_attachment_fields(media: dict[int, Any]) -> list[tuple[int, int, Any]]:
    """A decoded `MediaAttachment` re-encoded for a reply preview, without the plaintext hash, as X's client does."""
    size = media.get(2) or {}
    return [
        (1, 11, media.get(1)),
        (2, 12, [(1, 10, size.get(1)), (2, 10, size.get(2))] if size else None),
        (3, 8, media.get(3)),
        (4, 10, media.get(4)),
        (5, 10, media.get(5)),
        (6, 11, media.get(6)),
        (7, 11, media.get(7)),
        (8, 11, media.get(8)),
        (9, 11, media.get(9)),
        (10, 11, media.get(10)),
    ]


def media_key(conversation_key: bytes, attachment_id: str | None) -> bytes:
    """dm-core: the message key (the conversation key for contents version 0), then, when the attachment has an
    id, HKDF-SHA256 with salt "xchat-attachment-key" and the attachment id as info."""
    return hkdf_sha256(conversation_key, "xchat-attachment-key", 32, attachment_id.encode()) if attachment_id else conversation_key


def decrypt_media(key: bytes, blob: bytes) -> bytes:
    """crypto_secretstream_xchacha20poly1305: 24-byte header, then chunks of 1024 plaintext bytes + 17."""
    from nacl.bindings import (
        crypto_secretstream_xchacha20poly1305_init_pull,
        crypto_secretstream_xchacha20poly1305_pull,
        crypto_secretstream_xchacha20poly1305_state,
        crypto_secretstream_xchacha20poly1305_TAG_FINAL,
    )

    state = crypto_secretstream_xchacha20poly1305_state()
    crypto_secretstream_xchacha20poly1305_init_pull(state, blob[:24], key)
    output, tag, offset = b"", None, 24
    while offset < len(blob):
        chunk, tag = crypto_secretstream_xchacha20poly1305_pull(state, blob[offset : offset + MEDIA_CHUNK])
        output += chunk
        offset += MEDIA_CHUNK
    if tag != crypto_secretstream_xchacha20poly1305_TAG_FINAL:
        raise ValueError(f"stream ended without the final tag (last tag {tag})")
    return output


def decrypted_messages(client: "XChatClient", item: dict[str, Any], keys: dict[str, Any], pages: int):
    """(event, key version, conversation key, message contents) for each decryptable message in an inbox
    conversation's newest pages."""
    conversation_id = item["conversation_detail"]["conversation_id"]
    conversation_keys = client.conversation_keys(
        [thrift(base64.b64decode(e)) for e in item.get("latest_conversation_key_change_events") or []], keys
    )
    found = []
    min_sequence = NEWEST_SEQUENCE_ID
    for _ in range(pages):
        conversation = client.conversation_page(conversation_id, min_sequence)["data"]["get_conversation_page"]
        events = [thrift(base64.b64decode(e)) for e in conversation.get("encoded_message_events") or []]
        missing = [thrift(base64.b64decode(e)) for e in conversation.get("missing_conversation_key_change_events") or []]
        conversation_keys.update(client.conversation_keys(missing + [e for e in events if 3 in e.get(7, {})], keys))
        for event in events:
            create = event.get(7, {}).get(1)
            if not create:
                continue
            plain = 101 not in create
            version = text(create.get(101))
            key = conversation_keys.get(version or "")
            if not plain and key is None:
                continue
            entry = thrift(create[100] if plain else open_sealed(key, create[100])).get(1)
            message = entry.get(1) if isinstance(entry, dict) else None
            if not isinstance(message, dict):
                continue
            yield event, version, key, message
        if not conversation.get("has_more") or not events:
            break
        min_sequence = min((text(e.get(1)) for e in events), key=int)


def media_attachments(client: "XChatClient", item: dict[str, Any], keys: dict[str, Any], pages: int) -> list[dict[str, Any]]:
    """Each media attachment in an inbox conversation's newest pages: parsed fields, never message text."""
    conversation_id = item["conversation_detail"]["conversation_id"]
    found = []
    for event, version, key, message in decrypted_messages(client, item, keys, pages):
        for attachment in message.get(3) or []:
            media = attachment.get(1)
            if not media:
                continue
            size = media.get(2) or {}
            filename = text(media.get(6)) or ""
            found.append({
                "conversation_id": conversation_id,
                "sequence_id": text(event.get(1)),
                "message_id": text(event.get(2)),
                "key_version": version,
                "conversation_key": key,
                "fields": sorted(media),
                "media_hash_key": text(media.get(1)),
                "type": MEDIA_TYPES.get(media.get(3), media.get(3)),
                "width": size.get(1),
                "height": size.get(2),
                "duration_millis": media.get(4),
                "filesize_bytes": media.get(5),
                "extension": os.path.splitext(filename)[1].lower(),
                "attachment_id": text(media.get(7)),
                "legacy_url": bool(media.get(8)),
                "legacy_preview_url": bool(media.get(9)),
                "plaintext_sha256": media.get(11),
            })
    return found


def shape(value: Any) -> Any:
    """A thrift value's field numbers and types, with no values: strings as their length."""
    if isinstance(value, dict):
        return {str(k): shape(v) for k, v in sorted(value.items())}
    if isinstance(value, list):
        return [shape(v) for v in value[:3]]
    if isinstance(value, bytes):
        return f"bytes({len(value)})"
    if isinstance(value, str):
        return f"str({len(value)})"
    return type(value).__name__


def url_pattern(value: Any) -> str | None:
    """A URL's host and path with names and numbers replaced, such as x.com/<name>/status/<digits>."""
    url = text(value)
    if not url:
        return None
    parsed = urllib.parse.urlsplit(url)
    kept = {"i", "status", "web", "photo", "video"}
    parts = ["<digits>" if p.isdigit() else p if p in kept else "<name>" for p in parsed.path.split("/") if p]
    return f"{parsed.scheme}://{parsed.netloc}/{'/'.join(parts)}" + ("?<query>" if parsed.query else "")


def link_attachments(client: "XChatClient", item: dict[str, Any], keys: dict[str, Any], pages: int) -> list[dict[str, Any]]:
    """Each post (attachment field 2) or link (fields 3 and 4) attachment in an inbox conversation's newest pages:
    field shapes and URL patterns, never values."""
    found = []
    for _, _, _, message in decrypted_messages(client, item, keys, pages):
        for attachment in message.get(3) or []:
            for field in (2, 3, 4):
                inner = attachment.get(field)
                if not isinstance(inner, dict):
                    continue
                urls = {str(k): url_pattern(v) for k, v in inner.items() if (text(v) or "").startswith("http")}
                found.append({"attachment_field": field, "shape": shape(inner), "urls": urls, "message_has_text": bool(message.get(1))})
    return found


def public_media_row(row: dict[str, Any]) -> dict[str, Any]:
    """A media row without keys, ids or hashes."""
    hidden = {"conversation_key", "conversation_id", "message_id", "media_hash_key", "attachment_id", "plaintext_sha256"}
    return {
        **{k: v for k, v in row.items() if k not in hidden},
        "media_hash_key_length": len(row["media_hash_key"] or ""),
        "has_attachment_id": row["attachment_id"] is not None,
        "has_plaintext_sha256": row["plaintext_sha256"] is not None,
    }


def download_media(client: "XChatClient", row: dict[str, Any]) -> dict[str, Any]:
    """Downloads one encrypted attachment from ton.x.com, decrypts it and writes it under logs/xchat-media/."""
    import hashlib

    url = MEDIA_URL + row["conversation_id"] + "/" + row["media_hash_key"]
    request = urllib.request.Request(url, headers=client.x.headers())
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            blob = response.read()
            content_type = response.headers.get("Content-Type")
    except urllib.error.HTTPError as exc:
        return {"http_status": exc.code, "body": exc.read()[:200].decode("utf-8", "replace")}
    result: dict[str, Any] = {"http_status": 200, "content_type": content_type, "encrypted_bytes": len(blob)}
    # Whether ton.x.com needs the X cookies for this media.
    try:
        with urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": x_probe.APP_USER_AGENT}), timeout=60) as response:
            result["without_cookies"] = response.status
    except urllib.error.HTTPError as exc:
        result["without_cookies"] = exc.code
    attempts = [("attachment_key", row["attachment_id"]), ("conversation_key", None)] if row["attachment_id"] else [("conversation_key", None)]
    for name, attachment_id in attempts:
        try:
            plaintext = decrypt_media(media_key(row["conversation_key"], attachment_id), blob)
        except Exception as error:  # noqa: BLE001 - the failure kind is the finding
            result[name] = type(error).__name__ + ": " + str(error)[:120]
            continue
        result["key"] = name
        result["plaintext_bytes"] = len(plaintext)
        result["matches_filesize"] = row["filesize_bytes"] in (None, len(plaintext))
        if row["plaintext_sha256"] is not None:
            result["matches_plaintext_sha256"] = hashlib.sha256(plaintext).digest() == row["plaintext_sha256"]
        directory = os.path.join(ROOT, "logs", "xchat-media")
        os.makedirs(directory, exist_ok=True)
        path = os.path.join(directory, f"{row['sequence_id']}{row['extension'] or '.bin'}")
        with open(path, "wb") as handle:
            handle.write(plaintext)
        result["file_type"] = subprocess.run(["file", "-b", path], capture_output=True, text=True).stdout.strip()
        result["saved_to"] = os.path.relpath(path, ROOT)
        break
    return result


def key_versions_summary(users: list[dict[str, Any]]) -> list[dict[str, Any]]:
    return [
        {
            "user_id_length": len(user["user_id"] or ""),
            "chat_permissions": user["chat_permissions"],
            "versions": [
                {
                    "version": v["public_key_with_metadata"]["version"],
                    "registration_method": v["public_key_with_metadata"]["public_key"].get("registration_method"),
                    "public_key_b64_length": len(v["public_key_with_metadata"]["public_key"].get("public_key") or ""),
                    "has_token_map": bool(v.get("token_map")),
                }
                for v in user["versions"]
            ],
        }
        for user in users
    ]


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Probe X Chat (encrypted DMs) with captured X cookies.")
    parser.add_argument("--simulator", action="store_true", help="Read X credentials from the booted simulator fallback store.")
    parser.add_argument("--env-local", action="store_true", help="Read X credentials JSON from DIAGNOSE_X_CREDS in .env.local.")
    parser.add_argument("--credentials-file", help="Path to credentials JSON, or '-' for stdin.")
    parser.add_argument("--credentials-json", help="Credentials JSON string.")
    parser.add_argument("--output", help="Write the full JSON response to this path (under logs/).")
    subparsers = parser.add_subparsers(dest="command", required=True)
    subparsers.add_parser("viewer", help="Print the signed-in user's id length (not the id).")
    settings = subparsers.add_parser("conversation-settings", help="A one-to-one conversation's mute and archive state; --action changes it.")
    settings.add_argument("--participant", required=True, help="The other person's screen name; only a conversation agreed for testing.")
    settings.add_argument("--action", choices=["mute", "unmute", "archive", "unarchive"])
    keys = subparsers.add_parser("public-keys", help="Summarize XChat key versions for users (default: the viewer).")
    keys.add_argument("user_ids", nargs="*")
    subparsers.add_parser("inbox", help="Fetch every inbox page; print the conversation count and unread counts.")
    subparsers.add_parser(
        "recover-keys",
        help="Recover the viewer's private keys through Juicebox with X_CHAT_PIN. Uses a PIN guess if the PIN is wrong.",
    )
    subparsers.add_parser("read-receipts", help="Per conversation: whether others' read markers cover the viewer's newest message.")
    names = subparsers.add_parser("group-names", help="Decrypt each group's sealed name (lengths; names with --show-names).")
    names.add_argument("--show-names", action="store_true")
    conversation = subparsers.add_parser("conversation", help="Decrypt the newest events of one conversation (shapes; text with --show-text).")
    conversation.add_argument("conversation_id")
    conversation.add_argument("--show-text", action="store_true")
    key_changes = subparsers.add_parser(
        "key-changes",
        help="Summarize a conversation's key-change events from the inbox and its pages: versions, and whether each wraps a key for the viewer.",
    )
    key_changes.add_argument("conversation_id")
    key_changes.add_argument("--pages", type=int, default=5, help="Older pages to read looking for key changes.")
    media = subparsers.add_parser(
        "media",
        help="List media attachments' fields (no text, ids or keys) in one conversation, or every inbox conversation; "
        "--download N decrypts the Nth to logs/xchat-media/.",
    )
    media.add_argument("conversation_id", nargs="?", help="Omit to scan every inbox conversation.")
    media.add_argument("--pages", type=int, default=3)
    media.add_argument("--download", type=int, action="append", default=[], help="Index of an attachment to download and decrypt.")
    links = subparsers.add_parser(
        "links",
        help="List post and link attachments' field shapes and URL patterns (no values) in one conversation, or every inbox conversation.",
    )
    links.add_argument("conversation_id", nargs="?", help="Omit to scan every inbox conversation.")
    links.add_argument("--pages", type=int, default=3)
    send = subparsers.add_parser("send-message", help="Send an encrypted text message. Only to a conversation agreed for testing.")
    send.add_argument("conversation_id")
    send.add_argument("text")
    send.add_argument("--expect-participant", required=True, help="Screen name the conversation must be with.")
    send.add_argument("--reply-to", help="Sequence id of the message to reply to.")
    send_media = subparsers.add_parser(
        "send-media", help="Upload files (encrypted) and send them as one message. Only to a conversation agreed for testing."
    )
    send_media.add_argument("conversation_id")
    send_media.add_argument("paths", nargs="+", help="Up to 10 files, sent as one message.")
    send_media.add_argument("--text", help="Caption.")
    send_media.add_argument("--reply-to", help="Sequence id of the message to reply to.")
    send_media.add_argument("--expect-participant", required=True)
    voice = subparsers.add_parser("send-voice", help="Send an .m4a (AAC) as a voice message. Only to a conversation agreed for testing.")
    voice.add_argument("conversation_id")
    voice.add_argument("path")
    voice.add_argument("--reply-to", help="Sequence id of the message to reply to.")
    voice.add_argument("--expect-participant", required=True)
    forward = subparsers.add_parser("forward-message", help="Forward one of your messages into a conversation agreed for testing.")
    forward.add_argument("conversation_id")
    forward.add_argument("source_sequence_id")
    forward.add_argument("--source-conversation", help="Conversation the message is in (default: the target).")
    forward.add_argument("--expect-participant", required=True)
    delete = subparsers.add_parser("delete-messages", help="Delete your messages for everyone (--for-self: only for you).")
    delete.add_argument("conversation_id")
    delete.add_argument("sequence_ids", nargs="+")
    delete.add_argument("--for-self", action="store_true")
    delete.add_argument("--expect-participant", required=True)
    edit = subparsers.add_parser("edit-message", help="Edit one of your messages by sequence id. Only in a conversation agreed for testing.")
    edit.add_argument("conversation_id")
    edit.add_argument("sequence_id")
    edit.add_argument("text")
    edit.add_argument("--message-id", required=True, help="The edited message's client message id (event field 2, `conversation` lists it).")
    edit.add_argument("--expect-participant", required=True)
    react = subparsers.add_parser("react", help="Add (or with --remove, remove) a reaction to a message by sequence id.")
    react.add_argument("conversation_id")
    react.add_argument("sequence_id")
    react.add_argument("emoji")
    react.add_argument("--remove", action="store_true")
    react.add_argument("--expect-participant", required=True)
    listen = subparsers.add_parser("listen", help="Connect X's chat WebSocket and summarize frames (no contents).")
    listen.add_argument("--seconds", type=int, default=45)
    listen.add_argument("--send-to", help="Conversation id to send one test message to while listening.")
    listen.add_argument("--expect-participant", help="Screen name the --send-to conversation must be with.")
    typing = subparsers.add_parser("typing", help="Send one typing indication. Only to a conversation agreed for testing.")
    typing.add_argument("conversation_id")
    typing.add_argument("--recording", action="store_true", help="Recording a voice message instead of typing.")
    typing.add_argument("--seconds", type=int, default=5, help="How long to listen after sending.")
    typing.add_argument("--expect-participant", required=True)
    mark = subparsers.add_parser("mark-read", help="Mark a conversation read up to a sequence id.")
    mark.add_argument("conversation_id")
    mark.add_argument("sequence_id")
    return parser


def main() -> None:
    args = build_parser().parse_args()
    client = XChatClient(x_probe.load_credentials(args))
    if args.command == "conversation-settings":
        result = client.conversation_settings(args.participant, args.action)
    elif args.command == "viewer":
        result: Any = {"user_id_length": len(client.viewer_id())}
    elif args.command == "public-keys":
        users = client.public_keys(args.user_ids or [client.viewer_id()], juicebox=False)
        result = key_versions_summary(users)
    elif args.command == "group-names":
        result = group_names_summary(client.inbox_items(), load_keys(), args.show_names)
    elif args.command == "inbox":
        items = client.inbox_items()
        x_probe.write_output(args.output, items)
        keys = load_keys()
        result = {"conversations": len(items), "unread": [unread_count(item, keys) for item in items]}
    elif args.command == "read-receipts":
        keys = load_keys()
        result = [read_receipts(item, keys["user_id"]) for item in client.inbox_items()]
    elif args.command == "recover-keys":
        result = client.recover_keys()
    elif args.command == "conversation":
        keys = load_keys()
        state = client.conversation_state(args.conversation_id, keys)
        page = client.conversation_page(args.conversation_id)
        x_probe.write_output(args.output, page)
        conversation = page["data"]["get_conversation_page"]
        events = [thrift(base64.b64decode(e)) for e in conversation.get("encoded_message_events") or []]
        missing = [thrift(base64.b64decode(e)) for e in conversation.get("missing_conversation_key_change_events") or []]
        all_keys = {**state["keys"], **client.conversation_keys(missing + [e for e in events if 3 in e.get(7, {})], keys)}
        result = {
            "participants": [p["screen_name"] for p in state["participants"]],
            "has_more": conversation.get("has_more"),
            "key_versions": sorted(all_keys),
            "events": summarize_events(events, all_keys, keys["user_id"], args.show_text),
        }
    elif args.command == "key-changes":
        result = key_changes_summary(client, args.conversation_id, load_keys(), args.pages)
    elif args.command == "media":
        keys = load_keys()
        items = [i for i in client.inbox_items() if args.conversation_id in (None, i["conversation_detail"]["conversation_id"])]
        rows = [row for item in items for row in media_attachments(client, item, keys, args.pages)]
        result = {
            "attachments": [{"index": index, **public_media_row(row)} for index, row in enumerate(rows)],
            "downloads": {str(index): download_media(client, rows[index]) for index in args.download},
        }
    elif args.command == "links":
        keys = load_keys()
        items = [i for i in client.inbox_items() if args.conversation_id in (None, i["conversation_detail"]["conversation_id"])]
        result = {"attachments": [row for item in items for row in link_attachments(client, item, keys, args.pages)]}
    elif args.command == "send-message":
        result = client.send_message(args.conversation_id, args.expect_participant, args.text, args.reply_to)
    elif args.command == "send-media":
        result = client.send_media(args.conversation_id, args.expect_participant, args.paths, args.text, args.reply_to)
    elif args.command == "send-voice":
        result = client.send_voice(args.conversation_id, args.expect_participant, args.path, args.reply_to)
    elif args.command == "forward-message":
        source = args.source_conversation or args.conversation_id
        result = client.forward_message(args.conversation_id, args.expect_participant, source, args.source_sequence_id)
    elif args.command == "delete-messages":
        result = client.delete_messages(args.conversation_id, args.expect_participant, args.sequence_ids, not args.for_self)
    elif args.command == "edit-message":
        result = client.edit_message(args.conversation_id, args.expect_participant, args.sequence_id, args.message_id, args.text)
    elif args.command == "react":
        result = client.react(args.conversation_id, args.expect_participant, args.sequence_id, args.emoji, args.remove)
    elif args.command == "listen":
        if args.send_to and not args.expect_participant:
            raise SystemExit("--send-to needs --expect-participant")
        result = client.listen(args.seconds, args.send_to, args.expect_participant)
    elif args.command == "typing":
        result = client.typing(args.conversation_id, args.expect_participant, args.recording, args.seconds)
    elif args.command == "mark-read":
        result = client.mark_read(args.conversation_id, args.sequence_id)
    else:
        raise SystemExit(f"Unknown command: {args.command}")
    print(json.dumps(result, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
