import importlib.util
import json
import subprocess
import unittest
from pathlib import Path
from unittest.mock import patch


SOURCE = Path(__file__).resolve().parents[2] / "docker/youtube_session_server.py"
SPEC = importlib.util.spec_from_file_location("youtube_session_server_test", SOURCE)
SERVER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(SERVER)


class YouTubeSessionServerTests(unittest.TestCase):
    def setUp(self):
        SERVER._cached.clear()

    def test_explicit_content_binding_is_used_for_yt_dlp(self):
        completed = subprocess.CompletedProcess(
            [], 0, stdout=json.dumps({"poToken": "token"})
        )
        with patch.object(SERVER, "_visitor_data") as visitor, \
             patch.object(SERVER.subprocess, "run", return_value=completed) as run:
            result = SERVER._generate("video-id", "")
        visitor.assert_not_called()
        command = run.call_args.args[0]
        self.assertEqual(command[command.index("--content-binding") + 1], "video-id")
        self.assertEqual(result["contentBinding"], "video-id")
        self.assertEqual(result["poToken"], "token")

    def test_empty_binding_fetches_the_default_visitor_data(self):
        completed = subprocess.CompletedProcess(
            [], 0, stdout=json.dumps({"po_token": "token"})
        )
        with patch.object(SERVER, "_visitor_data", return_value="visitor") as visitor, \
             patch.object(SERVER.subprocess, "run", return_value=completed):
            result = SERVER._generate("", "")
        visitor.assert_called_once_with("")
        self.assertEqual(result["visitor_data"], "visitor")

    def test_tokens_are_cached_per_content_binding(self):
        now = int(SERVER.time.time())

        def generate(binding, proxy, request_data=None):
            return {"poToken": binding or "default", "updated": now}

        with patch.object(SERVER, "_generate", side_effect=generate) as mint:
            first = SERVER.session("video-a", "", force=True)
            again = SERVER.session("video-a", "")
            other = SERVER.session("video-b", "")
        self.assertIs(first, again)
        self.assertNotEqual(first, other)
        self.assertEqual(mint.call_count, 2)

    def test_force_bypasses_the_cached_token(self):
        now = int(SERVER.time.time())
        with patch.object(SERVER, "_generate", side_effect=[
            {"poToken": "one", "updated": now},
            {"poToken": "two", "updated": now},
        ]) as mint:
            first = SERVER.session("video", "", force=True)
            second = SERVER.session("video", "", force=True)
        self.assertEqual(first["poToken"], "one")
        self.assertEqual(second["poToken"], "two")
        self.assertEqual(mint.call_count, 2)

    def test_cobalt_request_inherits_the_sidecar_proxy(self):
        # Cobalt sends no body, so it must mint on the sidecar's WARP egress.
        with patch.object(SERVER, "PROXY", "http://127.0.0.1:33211"):
            self.assertEqual(
                SERVER.request_proxy({}), "http://127.0.0.1:33211"
            )

    def test_yt_dlp_direct_request_mints_a_direct_token(self):
        # The bgutil plugin always sends the proxy it will use; null means the
        # request goes out directly, so the token must be minted directly too.
        with patch.object(SERVER, "PROXY", "http://127.0.0.1:33211"):
            self.assertEqual(
                SERVER.request_proxy({"content_binding": "video", "proxy": None}),
                "",
            )

    def test_yt_dlp_proxied_request_mints_on_the_same_proxy(self):
        proxy = "http://127.0.0.1:33211"
        self.assertEqual(
            SERVER.request_proxy({"content_binding": "video", "proxy": proxy}),
            proxy,
        )

    def test_server_mode_forwards_only_the_provider_schema(self):
        with patch.object(SERVER, "_server_ready", True), \
             patch.object(
                 SERVER, "_provider_post",
                 return_value={"poToken": "token", "contentBinding": "video"},
             ) as post, patch.object(SERVER, "_generate_cli") as fallback:
            result = SERVER._generate(
                "video",
                "http://127.0.0.1:33211",
                {"content_binding": "video", "proxy": None, "future_field": 1},
            )
        payload = post.call_args.args[0]
        self.assertNotIn("future_field", payload)
        self.assertEqual(payload["content_binding"], "video")
        self.assertEqual(payload["proxy"], "http://127.0.0.1:33211")
        self.assertEqual(result["poToken"], "token")
        fallback.assert_not_called()

    def test_server_mode_lets_the_provider_pick_visitor_data_for_cobalt(self):
        # Cobalt sends no binding, so the provider must mint its own visitor
        # data instead of a token bound to an empty string.
        with patch.object(SERVER, "_server_ready", True), \
             patch.object(
                 SERVER, "_provider_post",
                 return_value={"poToken": "token", "contentBinding": "visitor"},
             ) as post:
            result = SERVER._generate("", "http://127.0.0.1:33211", {})
        payload = post.call_args.args[0]
        self.assertNotIn("content_binding", payload)
        self.assertEqual(result["contentBinding"], "visitor")

    def test_server_failure_falls_back_to_a_one_shot_mint(self):
        with patch.object(SERVER, "_server_ready", True), \
             patch.object(SERVER, "_provider_post", side_effect=OSError("down")), \
             patch.object(
                 SERVER, "_generate_cli", return_value={"poToken": "cli"},
             ) as fallback:
            result = SERVER._generate("video", "", {})
        self.assertEqual(result["poToken"], "cli")
        fallback.assert_called_once_with("video", "")
        self.assertFalse(SERVER._server_ready)

    def test_serve_from_request_passes_the_egress_to_the_minter(self):
        handler = object.__new__(SERVER.Handler)
        body = {"content_binding": "video", "proxy": None}
        with patch.object(
            handler, "_body", return_value=body,
        ), patch.object(handler, "_serve") as serve:
            handler._serve_from_request(False)
        serve.assert_called_once_with(False, "video", "", body)


if __name__ == "__main__":
    unittest.main()
