"""Unicode-safe artist and tag normalization aligned with Shaudi iOS rules."""

from __future__ import annotations

import re
import unicodedata

# Arabic diacritics (harakat + tatweel)
_ARABIC_DIACRITICS_RE = re.compile(r"[\u0610-\u061A\u0640\u064B-\u065F\u0670\u06D6-\u06ED]")
_WHITESPACE_RE = re.compile(r"\s+")
# Keep Unicode letters, numbers, and spaces; replace punctuation/symbols with space
_NON_ALNUM_RE = re.compile(r"[^\w\s]", flags=re.UNICODE)

_ARABIC_TRANS = str.maketrans(
    {
        "\u0622": "\u0627",  # آ -> ا
        "\u0623": "\u0627",  # أ -> ا
        "\u0625": "\u0627",  # إ -> ا
        "\u0671": "\u0627",  # ٱ -> ا
        "\u0629": "\u0647",  # ة -> ه
        "\u0649": "\u064a",  # ى -> ي
        "\u0624": "\u0648",  # ؤ -> و
        "\u0626": "\u064a",  # ئ -> ي
        "\u0131": "i",       # Turkish dotless ı -> i
        "\u0130": "i",       # Turkish dotted İ -> i
        "\u00df": "ss",      # German ß -> ss
    }
)


def normalize_text(text: str) -> str:
    """
    Unicode-safe normalization for artist names, multilingual aliases, and tags:
      - NFKD decomposition + combining-mark stripping (preserves non-Latin letters)
      - Arabic alef/teh-marbuta/alef-maksura/tatweel/diacritic folding
      - Turkish dotless-i / dotted-I folding
      - Lowercase + punctuation collapse
    """
    if not text:
        return ""
    s = text.strip().translate(_ARABIC_TRANS)
    s = _ARABIC_DIACRITICS_RE.sub("", s)
    s = unicodedata.normalize("NFKD", s)
    # Remove combining diacritical marks (Mn) while keeping base characters of all scripts
    s = "".join(ch for ch in s if unicodedata.category(ch) != "Mn")
    s = s.lower()
    s = _NON_ALNUM_RE.sub(" ", s)
    s = s.replace("_", " ")
    s = _WHITESPACE_RE.sub(" ", s).strip()
    return s


def normalize_tag(tag: str) -> str:
    """Normalize a MusicBrainz genre or community tag while preserving Unicode scripts."""
    norm = normalize_text(tag)
    if len(norm) < 2 or len(norm) > 64:
        return ""
    return norm
