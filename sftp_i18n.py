"""Read Tern's flat message catalogs for the serialized SFTP and askpass helpers."""

import functools
import json
from pathlib import Path

_locale = "en"


def set_locale(value):
    global _locale
    language = value.replace("_", "-").partition("-")[0].lower() if isinstance(value, str) else ""
    _locale = "zh" if language == "zh" else "en"


def current_locale():
    return _locale


@functools.lru_cache(maxsize=2)
def _catalog(language):
    path = Path(__file__).resolve().parent / "locales" / (language + ".json")
    with path.open(encoding="utf-8") as source:
        return json.load(source)


def tr(key, **values):
    message = _catalog(_locale).get(key) or _catalog("en")[key]
    return message.format(**values) if values else message
