# Third-party notices

## Emoji data (in the StupidChatKit package, `Sources/StupidChatKit/Resources/Emoji.json`)

Emoji, names, categories and keywords from [Elegant Emoji Picker](https://github.com/Finalet/Elegant-Emoji-Picker) (`Emoji Unicode 17.0.json` at commit `ceff7eb`), reduced to the fields the app uses.

```
MIT License

Copyright (c) 2023 Grant Oganyan

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## rlottie (in the StupidChatKit package, `Sources/StupidChatKit/Stickers/`)

The Lottie sticker renderer is written for StupidChatKit, but reproduces how [rlottie](https://github.com/Samsung/rlottie) draws, so stickers look as they do in Telegram: its bezier length and `tAtLength` search, approximate line length, trim segments, keyframe evaluation, gradient stops and colour packing are ported from rlottie's sources (and from Telegram's fork, [TelegramMessenger/rlottie](https://github.com/TelegramMessenger/rlottie), where it differs).

```
Copyright 2020 (see AUTHORS: https://github.com/Samsung/rlottie/blob/master/AUTHORS)

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
```

## Discord badge (`Resources/DiscordBadge*.png`)

The Discord mark from [Simple Icons](https://github.com/simple-icons/simple-icons) (`icons/discord.svg`, version 13.21.0), released under CC0 1.0. Discord and its logo are trademarks of Discord Inc.

## tinyasr (`Vendor/TinyASR`, and the speech models the app downloads)

Voice message transcription uses [tinyasr](https://github.com/dkaraush/tinyasr) and its [models](https://huggingface.co/TelegramMessenger/TinyASR), licensed under the GNU General Public License v3.0 or later with an additional permission for app stores: see `Vendor/TinyASR/LICENSE` and `Vendor/TinyASR/LICENSE-EXCEPTION.md`. `scripts/vendor-tinyasr.sh` builds the library from the source at the commit it names, unmodified except for one renamed symbol. Builds of the app that include it are distributed under the GPL's terms; this repository is their source.

tinyasr's models were trained primarily on [YODAS v3](https://huggingface.co/datasets/espnet/yodas3) (ESPnet, CC BY 3.0). Its voice activity detection is [Silero VAD](https://github.com/snakers4/silero-vad) (MIT, Copyright (c) 2020-present Silero Team).
