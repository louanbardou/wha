"""Mask recognisable secrets before anything is stored or sent. Best effort: free text can hide others."""
import re

M = "[secret hidden]"
_WHOLE = [
    r"-----BEGIN [A-Z ]*PRIVATE KEY-----.*?(-----END [A-Z ]*PRIVATE KEY-----|\Z)",
    r"\bsk-[A-Za-z0-9_\-]{16,}", r"\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}", r"\bgithub_pat_[A-Za-z0-9_]{20,}",
    r"\bgsk_[A-Za-z0-9]{20,}", r"\bhf_[A-Za-z0-9]{20,}", r"\bsbp_[A-Za-z0-9]{20,}", r"\brpa_[A-Za-z0-9]{20,}",
    r"\b(?:sk|rk)_(?:live|test)_[A-Za-z0-9]{16,}", r"\b\d{8,10}:AA[A-Za-z0-9_\-]{30,}",
    r"\bAKIA[0-9A-Z]{16}\b", r"\bAIza[0-9A-Za-z_\-]{30,}", r"\bxox[abprs]-[A-Za-z0-9\-]{10,}",
    r"\beyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}",
]
_VALUE = [  # keep the label, mask what follows
    r"(calendar\.google\.com/calendar/ical/[^/\s]+/private-)[0-9a-f]+",
    r"(?i)((?:SECRET|TOKEN|PASSWORD|ACCESS_KEY|API_KEY)[A-Z0-9_]*\s*=\s*[\"']?)[^\s\"']{8,}",
    r"(?i)([?&](?:X-Amz-Signature|X-Amz-Security-Token|reset_token|magic|ticket)=)[^&\s\"'#]+",
    r"(?i)(https?://\S*?/(?:reset|reset-password|magic-link|verify|confirm)(?:[-_/]token)?/)[A-Za-z0-9._\-]{16,}",
    r"(?i)(\bbasic\s+)[A-Za-z0-9+/]{16,}={0,2}",
    r"(?i)((?:pwd|passcode|door code|pin code)\s*(?:is|:)?\s+)(?=\S*\d)[^\s\"',;]{4,}",
    r"(?i)(\bbearer\s+)[A-Za-z0-9._~+/\-]{16,}=*",
    r"(?i)((?:password|passwd|pwd|api[_ -]?key|client[_ -]?secret|secret|token)[\"']?\s*(?:[:=]|\bis\b)\s*[\"']?)[^\s\"',;]{4,}",
    r"(?i)([?&#](?:access_token|token|key|api_key|apikey|auth|code|password|pwd|sig|signature|session|sessionid|otp)=)[^&\s\"'#]+",
    r"(://[^/\s:@]+:)[^/\s:@]+(?=@)",
]
_OTP_WORD = re.compile(r"(?i)\b(code|otp|verification|2fa|authentication|one[- ]time)\b")
_OTP = re.compile(r"(?<![\d+])(\d{3}[ -]\d{3}|\d{4,8})(?!\d)")


_HEX_WORD = re.compile(r"(?i)\b(pwd|secret|password|client[_ -]?id|api)\b")
_HEX = re.compile(r"\b[0-9a-f]{32,64}\b")


def redact(text):
    if not text:
        return text
    if _HEX_WORD.search(text):
        text = _HEX.sub(M, text)
    for p in _WHOLE:
        text = re.sub(p, M, text, flags=re.S)
    for p in _VALUE:
        text = re.sub(p, lambda m: m.group(1) + M, text)
    if len(text) < 400 and _OTP_WORD.search(text):  # short "your code is 123456" messages
        text = _OTP.sub(M, text)
    return text
