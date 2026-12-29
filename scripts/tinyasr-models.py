#!/usr/bin/env python3
"""Prints the Swift rows for `VoiceLanguageModel.files` (VoiceLanguageModels.swift): every tinyasr model file at a
revision of https://huggingface.co/TelegramMessenger/TinyASR, with its download size and SHA-256. Run it to move the
app to newer models, and set `VoiceLanguageModel.revision` to the revision printed first.

    python3 scripts/tinyasr-models.py [revision]
"""

import json
import sys
import urllib.request

API = "https://huggingface.co/api/models/TelegramMessenger/TinyASR"


def get(url):
    with urllib.request.urlopen(url, timeout=30) as response:
        return json.load(response)


revision = sys.argv[1] if len(sys.argv) > 1 else get(API)["sha"]
print(f"// {revision}")
for file in get(f"{API}/tree/{revision}/models"):
    name = file["path"].removeprefix("models/").removesuffix(".gz")
    print(f'"{name}": File(size: {file["size"]:_}, sha256: "{file["lfs"]["oid"]}"),')
