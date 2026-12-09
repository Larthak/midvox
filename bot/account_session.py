"""Explicit browser login selection for the optional account worker."""
import json
import os
from pathlib import Path

SESSION_PATH = Path("/tmp/midvox-discord-login.json")


def saved_browser_account():
    try:
        account = json.loads(SESSION_PATH.read_text(encoding="utf-8"))
        if not isinstance(account, dict):
            return None
        token = account.get("token")
        identifier = str(account.get("id", ""))
        # Accept any stored account with a usable token. Records written by the
        # older Chrome flow do not carry login_method, and rejecting them left
        # bump without a credential even though a login was saved.
        if isinstance(token, str) and token.strip() and identifier.isdigit():
            return account
    except (OSError, ValueError, AttributeError):
        pass
    return None


def configured_account_token():
    account = saved_browser_account()
    return account["token"].strip() if account else os.environ.get("USER_TOKEN", "").strip()
